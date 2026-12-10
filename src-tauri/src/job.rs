//! Windows Job Objects for child processes (Git for GitHub Sync, curl for the AI Assistant).
//!
//! A child starts suspended, is put in a job that kills everything in it when the job's handle is
//! closed, and only then resumes: nothing it starts can escape, and if notepad.md exits or crashes
//! Windows ends the whole tree.

use std::os::windows::io::AsRawHandle;
use std::process::Child;

use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Thread32First, Thread32Next, TH32CS_SNAPTHREAD, THREADENTRY32};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject, TerminateJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Threading::{OpenThread, ResumeThread, THREAD_SUSPEND_RESUME};

pub(crate) const CREATE_SUSPENDED: u32 = 0x0000_0004;

/// A Job Object that kills its processes when closed.
pub(crate) struct Job(HANDLE);

impl Job {
    pub(crate) fn new() -> Option<Job> {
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
    pub(crate) fn kill_all(&self) {
        unsafe {
            let _ = TerminateJobObject(self.0, 1);
        }
    }
}

impl Job {
    /// Puts a child started with CREATE_SUSPENDED into the job, then lets it run. False: it could
    /// not be supervised (the caller kills it and reports that).
    pub(crate) fn adopt(&self, child: &Child) -> bool {
        let assigned = unsafe { AssignProcessToJobObject(self.0, HANDLE(child.as_raw_handle())).is_ok() };
        assigned && resume_process(child.id())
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
