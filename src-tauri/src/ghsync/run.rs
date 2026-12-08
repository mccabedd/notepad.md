//! Runs the installed Git for GitHub Sync: one supervised child at a time, never through a shell.
//!
//! Every Git process starts suspended, is put in a Windows Job Object that kills everything in it
//! when the handle closes (Git, git-remote-https, credential helpers, ssh), and only then resumes.
//! Output is drained on separate threads with size caps, and every command has a deadline. Nothing
//! is finished (and no lock is released) until the whole process tree has exited.

use std::ffi::{OsStr, OsString};
use std::io::Read;
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject, TerminateJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Threading::{OpenThread, ResumeThread, THREAD_SUSPEND_RESUME};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const CREATE_SUSPENDED: u32 = 0x0000_0004;

/// Machine output larger than this is refused (the run fails closed rather than parse a cut-off list).
pub const STDOUT_CAP: usize = 16 * 1024 * 1024;
const STDERR_CAP: usize = 64 * 1024;

pub struct Output {
    pub code: Option<i32>,
    pub stdout: Vec<u8>,
    /// Only used to classify failures (never shown, logged or returned to the page).
    pub stderr: Vec<u8>,
}

#[derive(Debug, PartialEq)]
pub enum RunError {
    Spawn,
    Supervise,
    Timeout,
    Cancelled,
    TooMuchOutput,
}

/// A Job Object that kills its processes when closed.
struct Job(HANDLE);

impl Job {
    fn new() -> Option<Job> {
        unsafe {
            let h = CreateJobObjectW(None, windows::core::PCWSTR::null()).ok()?;
            let job = Job(h);
            let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(
                job.0,
                JobObjectExtendedLimitInformation,
                &info as *const _ as *const core::ffi::c_void,
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            )
            .ok()?;
            Some(job)
        }
    }
    fn kill_all(&self) {
        unsafe {
            let _ = TerminateJobObject(self.0, 1);
        }
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

/// Resumes the (single) suspended start-up thread of a process created with CREATE_SUSPENDED.
fn resume_process(pid: u32) -> bool {
    unsafe {
        let Ok(snap) = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) else {
            return false;
        };
        let mut entry = THREADENTRY32 { dwSize: std::mem::size_of::<THREADENTRY32>() as u32, ..Default::default() };
        let mut resumed = false;
        let mut ok = Thread32First(snap, &mut entry).is_ok();
        while ok {
            if entry.th32OwnerProcessID == pid {
                if let Ok(t) = OpenThread(THREAD_SUSPEND_RESUME, false, entry.th32ThreadID) {
                    if ResumeThread(t) != u32::MAX {
                        resumed = true;
                    }
                    let _ = CloseHandle(t);
                }
            }
            ok = Thread32Next(snap, &mut entry).is_ok();
        }
        let _ = CloseHandle(snap);
        resumed
    }
}

fn drain<R: Read + Send + 'static>(mut r: R, cap: usize, over: Arc<AtomicBool>) -> std::thread::JoinHandle<Vec<u8>> {
    std::thread::spawn(move || {
        let mut out = Vec::new();
        let mut buf = [0u8; 64 * 1024];
        loop {
            match r.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if out.len() + n <= cap {
                        out.extend_from_slice(&buf[..n]);
                    } else {
                        // Keep reading (so the child never blocks on a full pipe) but keep nothing more.
                        over.store(true, Ordering::SeqCst);
                    }
                }
            }
        }
        out
    })
}

/// How every GitHub Sync Git command is started.
pub struct Git {
    pub exe: PathBuf,
    /// An empty, app-owned folder used as core.hooksPath: no repository hook runs during a check.
    pub hooks_dir: PathBuf,
    /// Test fixtures only: allow the file:// transport for local bare remotes.
    pub allow_file_transport: bool,
}

/// Environment variables that could point Git at another repository, index, object store, config,
/// transport program or trace file. Everything starting with GIT_ is removed, then a fixed set added.
fn controlled_env(cmd: &mut Command) {
    for (k, _) in std::env::vars_os() {
        let up = k.to_string_lossy().to_ascii_uppercase();
        if up.starts_with("GIT_") || up.starts_with("GCM_TRACE") || up == "SSH_ASKPASS" || up == "SSH_ASKPASS_REQUIRE" {
            cmd.env_remove(&k);
        }
    }
    cmd.env("GIT_TERMINAL_PROMPT", "0")
        .env("GCM_INTERACTIVE", "never")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ASKPASS", "")
        .env("LC_ALL", "C")
        .env("LANGUAGE", "C");
}

impl Git {
    /// Options given to every command, ahead of the subcommand.
    fn fixed_options(&self) -> Vec<OsString> {
        let mut hooks = OsString::from("core.hooksPath=");
        hooks.push(self.hooks_dir.as_os_str());
        let mut v: Vec<OsString> = vec!["--no-pager".into(), "-c".into(), hooks];
        let file_allow = if self.allow_file_transport { "always" } else { "never" };
        for kv in [
            "core.fsmonitor=false",
            "core.untrackedCache=false",
            "maintenance.auto=false",
            "gc.auto=0",
            "fetch.recurseSubmodules=false",
            "submodule.recurse=false",
            "protocol.allow=never",
            "protocol.https.allow=always",
            "protocol.ssh.allow=always",
            "http.followRedirects=false",
            "credential.interactive=false",
            "core.sshCommand=ssh -o BatchMode=yes",
        ] {
            v.push("-c".into());
            v.push(kv.into());
        }
        v.push("-c".into());
        v.push(format!("protocol.file.allow={file_allow}").into());
        v
    }

    pub fn run(&self, cwd: &Path, args: &[&OsStr], extra_env: &[(&str, &OsStr)], timeout: Duration, cancel: &AtomicBool) -> Result<Output, RunError> {
        if cancel.load(Ordering::SeqCst) {
            return Err(RunError::Cancelled);
        }
        let job = Job::new().ok_or(RunError::Supervise)?;
        let mut cmd = Command::new(&self.exe);
        cmd.args(self.fixed_options())
            .args(args)
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .creation_flags(CREATE_NO_WINDOW | CREATE_SUSPENDED);
        controlled_env(&mut cmd);
        for (k, v) in extra_env {
            cmd.env(k, v);
        }
        let mut child = cmd.spawn().map_err(|_| RunError::Spawn)?;
        // Into the job before it runs a single instruction, so nothing it starts can escape the job.
        let assigned = unsafe { AssignProcessToJobObject(job.0, HANDLE(child.as_raw_handle())).is_ok() };
        if !assigned || !resume_process(child.id()) {
            let _ = child.kill();
            let _ = child.wait();
            return Err(RunError::Supervise);
        }
        let over = Arc::new(AtomicBool::new(false));
        let out_t = drain(child.stdout.take().expect("piped"), STDOUT_CAP, over.clone());
        let err_t = drain(child.stderr.take().expect("piped"), STDERR_CAP, Arc::new(AtomicBool::new(false)));
        let deadline = Instant::now() + timeout;
        let mut failure = None;
        let status = loop {
            match child.try_wait() {
                Ok(Some(s)) => break Some(s),
                Ok(None) => {}
                Err(_) => {
                    failure = Some(RunError::Supervise);
                    break None;
                }
            }
            if cancel.load(Ordering::SeqCst) {
                failure = Some(RunError::Cancelled);
                break None;
            }
            if Instant::now() >= deadline {
                failure = Some(RunError::Timeout);
                break None;
            }
            std::thread::sleep(Duration::from_millis(15));
        };
        // Git has exited (or is being stopped): end anything it left running (a helper still holding
        // the pipes open), then collect the output. The job is closed only after that.
        job.kill_all();
        let status = match status {
            Some(s) => Some(s),
            None => child.wait().ok(),
        };
        let stdout = out_t.join().unwrap_or_default();
        let stderr = err_t.join().unwrap_or_default();
        drop(job);
        if let Some(f) = failure {
            return Err(f);
        }
        if over.load(Ordering::SeqCst) {
            return Err(RunError::TooMuchOutput);
        }
        Ok(Output { code: status.and_then(|s| s.code()), stdout, stderr })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn git() -> Option<Git> {
        let exe = super::super::resolve_git("").ok()?;
        let hooks = std::env::temp_dir().join(format!("nmd-ghsync-hooks-{}", std::process::id()));
        let _ = std::fs::create_dir_all(&hooks);
        Some(Git { exe, hooks_dir: hooks, allow_file_transport: true })
    }

    #[test]
    fn runs_git_version_in_a_job() {
        let Some(g) = git() else { return };
        let cancel = AtomicBool::new(false);
        let out = g.run(&std::env::temp_dir(), &[OsStr::new("--version")], &[], Duration::from_secs(20), &cancel).unwrap();
        assert_eq!(out.code, Some(0));
        assert!(out.stdout.starts_with(b"git version "));
    }

    #[test]
    fn cancelled_before_start_runs_nothing() {
        let Some(g) = git() else { return };
        let cancel = AtomicBool::new(true);
        let r = g.run(&std::env::temp_dir(), &[OsStr::new("--version")], &[], Duration::from_secs(20), &cancel);
        assert_eq!(r.err(), Some(RunError::Cancelled));
    }

    #[test]
    fn environment_cannot_redirect_git() {
        // A hostile inherited GIT_DIR must not reach the child.
        let Some(g) = git() else { return };
        std::env::set_var("GIT_DIR", "C:\\definitely-not-a-repo");
        let cancel = AtomicBool::new(false);
        let out = g.run(&std::env::temp_dir(), &[OsStr::new("var"), OsStr::new("GIT_DIR")], &[], Duration::from_secs(20), &cancel);
        std::env::remove_var("GIT_DIR");
        let out = out.unwrap();
        assert!(!String::from_utf8_lossy(&out.stdout).contains("definitely-not-a-repo"));
    }
}
