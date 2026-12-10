//! The AI requests' transport: Windows' own curl.exe (as Translate and the updater use), run as a
//! supervised child process. No HTTP library is added to the app.
//!
//! - `-q` first, so the user's .curlrc is never read. No `-L`: redirects are never followed (a 3xx
//!   comes back as a status and is refused by the caller). `--proto` allows only https, or only
//!   http for a server on this PC (and then proxies are bypassed). TLS checks stay on.
//! - The URL, headers (with the key) and body go to curl on stdin as a config file. Nothing secret is
//!   ever on curl's command line or in the environment.
//! - The response headers (`-D -`) and body are read incrementally from stdout, in a thread, and are
//!   bounded: past `max_bytes` the child is killed. The caller's cancel flag and the deadline are
//!   checked every 50 ms; either kills the child. The child is always reaped.
//! - Errors are classified; they never carry curl's or the server's text (which could echo a key).
//! - curl starts suspended and is put in a Windows Job Object (the one GitHub Sync uses) before it
//!   runs, so it and anything it starts end with the request or with the app.
//! - Before the first request, `curl --version` must show 7.67.0 or later with HTTPS and SSL;
//!   otherwise nothing is sent and the error says which curl was found.

use std::io::{Read, Write};
use std::os::windows::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use crate::job::{Job, CREATE_SUSPENDED};

const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const MAX_HEADER_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Get,
    Post,
}

pub struct Request {
    pub method: Method,
    pub url: String,
    /// (name, value). Values are checked by the caller; they are quoted for the config here.
    pub headers: Vec<(String, String)>,
    pub body: Option<String>,
    /// Plain http to this PC (see endpoint.rs); otherwise https only.
    pub loopback_http: bool,
    pub timeout: Duration,
    pub connect_timeout: Duration,
    /// The most response bytes (headers and body) read before the request is abandoned.
    pub max_bytes: usize,
}

#[derive(Debug)]
pub struct Response {
    pub status: u16,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransportError {
    /// curl.exe couldn't be started (it ships with Windows 10 1803 and later).
    NoCurl,
    Cancelled,
    Timeout,
    TooLarge,
    /// Name lookup or connection failed: nothing was sent.
    Connect,
    /// The connection broke after it was made (the request may have been sent).
    ConnectionLost,
    /// The TLS handshake or certificate check failed.
    Tls,
    /// The reply wasn't HTTP as expected.
    Protocol,
    /// Some other curl failure (its exit code).
    Other(i32),
    /// curl.exe is older than the oldest supported version, or can't do HTTPS (what it reported).
    Unsupported(String),
    /// curl.exe started but couldn't be put under supervision (a Job Object), so it was stopped.
    Supervise,
}

impl TransportError {
    pub fn code(&self) -> &'static str {
        match self {
            TransportError::NoCurl => "no_curl",
            TransportError::Cancelled => "cancelled",
            TransportError::Timeout => "timeout",
            TransportError::TooLarge => "too_large",
            TransportError::Connect | TransportError::ConnectionLost => "connection",
            TransportError::Tls => "tls",
            TransportError::Protocol => "protocol",
            TransportError::Other(_) => "transport",
            TransportError::Unsupported(_) => "curl_unsupported",
            TransportError::Supervise => "curl_supervise",
        }
    }

    /// True only when there is positive evidence that no request reached the server: curl couldn't
    /// be started or supervised, the name didn't resolve, the connection was refused, or the TLS
    /// handshake failed (before any HTTP was sent). Everything else may have reached it.
    pub fn before_send(&self) -> bool {
        matches!(self, TransportError::NoCurl | TransportError::Supervise | TransportError::Unsupported(_) | TransportError::Connect | TransportError::Tls)
    }

    pub fn message(&self) -> String {
        match self {
            TransportError::NoCurl => "Windows' curl.exe couldn't be started, so no request was sent.".into(),
            TransportError::Cancelled => "Cancelled.".into(),
            TransportError::Timeout => "The server didn't answer in time.".into(),
            TransportError::TooLarge => "The server's reply was larger than allowed, so it was not read.".into(),
            TransportError::Connect => "The server couldn't be reached. Check the address and your connection.".into(),
            TransportError::ConnectionLost => "The connection broke before the reply was finished.".into(),
            TransportError::Tls => "A secure connection couldn't be made (the certificate or TLS check failed).".into(),
            TransportError::Protocol => "The server's reply wasn't understood.".into(),
            TransportError::Other(c) => format!("The request failed (curl exit {}).", c),
            TransportError::Unsupported(v) => format!(
                "Windows' curl.exe ({v}) is too old or can't make HTTPS connections. The AI Assistant needs curl {}.{}.{} or later with HTTPS (Windows 10 1803 and later include it). No request was sent.",
                CURL_MIN.0, CURL_MIN.1, CURL_MIN.2
            ),
            TransportError::Supervise => "Windows' curl.exe couldn't be started under supervision, so it was stopped and no request was sent.".into(),
        }
    }
}

/// A value for a curl config file: quoted, with \ and " escaped and control characters written out.
pub fn config_quote(s: &str) -> String {
    let mut q = String::with_capacity(s.len() + 2);
    q.push('"');
    for c in s.chars() {
        match c {
            '\\' => q.push_str("\\\\"),
            '"' => q.push_str("\\\""),
            '\n' => q.push_str("\\n"),
            '\r' => q.push_str("\\r"),
            '\t' => q.push_str("\\t"),
            c if c.is_control() => {}
            _ => q.push(c),
        }
    }
    q.push('"');
    q
}

/// curl's command line. Nothing from the request is on it except fixed numbers.
pub fn curl_args(req: &Request) -> Vec<String> {
    let mut a: Vec<String> = vec![
        "-q".into(), // must be first: never read a .curlrc
        "-sS".into(),
        "--no-progress-meter".into(),
        "--proto".into(),
        if req.loopback_http { "=http".into() } else { "=https".into() },
        "--max-redirs".into(),
        "0".into(),
        "--max-time".into(),
        req.timeout.as_secs().max(1).to_string(),
        "--connect-timeout".into(),
        req.connect_timeout.as_secs().max(1).to_string(),
        "--max-filesize".into(),
        req.max_bytes.to_string(),
        "-N".into(), // no output buffering: stream bodies arrive as they come
        "-D".into(),
        "-".into(), // response headers on stdout, ahead of the body
    ];
    if req.loopback_http {
        a.push("--noproxy".into());
        a.push("*".into());
    }
    a.push("-K".into());
    a.push("-".into());
    a
}

/// The config curl reads on stdin: the URL, method, headers and body.
pub fn curl_config(req: &Request) -> String {
    let mut c = format!("url = {}\n", config_quote(&req.url));
    if req.method == Method::Post {
        c.push_str("request = \"POST\"\n");
    }
    for (k, v) in &req.headers {
        // A header can never carry a line break (callers refuse them too): control characters go.
        let line: String = format!("{}: {}", k, v).chars().filter(|c| !c.is_control()).collect();
        c.push_str(&format!("header = {}\n", config_quote(&line)));
    }
    if let Some(b) = &req.body {
        c.push_str(&format!("data-binary = {}\n", config_quote(b)));
    }
    c
}

/// Reads the response's header blocks from the start of `buf`. Returns the final status and where
/// the body starts, or None if the headers aren't complete yet. 1xx blocks are skipped.
pub fn parse_head(buf: &[u8]) -> Option<Result<(u16, usize), TransportError>> {
    let mut pos = 0;
    loop {
        let rest = &buf[pos..];
        let end = find(rest, b"\r\n\r\n").map(|i| (i, 4)).or_else(|| find(rest, b"\n\n").map(|i| (i, 2)))?;
        let block = &rest[..end.0];
        let line_end = find(block, b"\n").unwrap_or(block.len());
        let line = String::from_utf8_lossy(&block[..line_end]);
        let mut parts = line.split_whitespace();
        let proto = parts.next().unwrap_or("");
        let status: u16 = match parts.next().and_then(|s| s.parse().ok()) {
            Some(s) if proto.starts_with("HTTP/") => s,
            _ => return Some(Err(TransportError::Protocol)),
        };
        pos += end.0 + end.1;
        if (100..200).contains(&status) {
            continue;
        }
        return Some(Ok((status, pos)));
    }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

fn map_exit(code: Option<i32>) -> TransportError {
    match code {
        Some(5) | Some(6) | Some(7) => TransportError::Connect,
        Some(28) => TransportError::Timeout,
        Some(35) | Some(51) | Some(53) | Some(54) | Some(58) | Some(59) | Some(60) | Some(66) | Some(77) | Some(82) | Some(83) | Some(90) | Some(91) => {
            TransportError::Tls
        }
        Some(63) => TransportError::TooLarge,
        // 56: the connection was reset or broke while reading; 80: the TLS shutdown at the end failed.
        Some(56) | Some(80) => TransportError::ConnectionLost,
        Some(1) | Some(8) | Some(16) | Some(52) => TransportError::Protocol,
        Some(c) => TransportError::Other(c),
        None => TransportError::Other(-1),
    }
}

fn kill(child: &mut Child, job: &Job) {
    job.kill_all();
    let _ = child.kill();
    let _ = child.wait();
}

/// The oldest curl the options used here work with (--no-progress-meter arrived in 7.67.0).
pub const CURL_MIN: (u32, u32, u32) = (7, 67, 0);

/// Checks `curl --version` output: new enough, with HTTPS and SSL. Err: what it reported, shortly.
pub fn check_curl_version(out: &str) -> Result<(), String> {
    let first = out.lines().next().unwrap_or("").trim();
    let mut words = first.split_whitespace();
    let ver = match (words.next(), words.next()) {
        (Some("curl"), Some(v)) => v,
        _ => return Err("version not recognised".into()),
    };
    let nums: Vec<u32> = ver.split(|c: char| !c.is_ascii_digit()).take(3).map(|n| n.parse().unwrap_or(0)).collect();
    let got = (nums.first().copied().unwrap_or(0), nums.get(1).copied().unwrap_or(0), nums.get(2).copied().unwrap_or(0));
    let shown = format!("curl {ver}");
    if got < CURL_MIN {
        return Err(shown);
    }
    let list = |prefix: &str| -> Vec<String> {
        out.lines().find_map(|l| l.trim().strip_prefix(prefix)).map(|r| r.split_whitespace().map(|w| w.to_ascii_lowercase()).collect()).unwrap_or_default()
    };
    if !list("Protocols:").iter().any(|p| p == "https") || !list("Features:").iter().any(|f| f == "ssl") {
        return Err(format!("{shown}, without HTTPS"));
    }
    Ok(())
}

/// Runs `curl.exe --version` once per run (supervised, bounded) and checks it. NoCurl when it can't
/// be run at all; that is not remembered, so a later request tries again.
fn curl_supported() -> Result<(), TransportError> {
    static CHECKED: std::sync::OnceLock<Result<(), TransportError>> = std::sync::OnceLock::new();
    if let Some(r) = CHECKED.get() {
        return r.clone();
    }
    let job = Job::new().ok_or(TransportError::Supervise)?;
    let mut child = Command::new(crate::system::system_tool("curl.exe"))
        .args(["-q", "--version"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW | CREATE_SUSPENDED)
        .spawn()
        .map_err(|_| TransportError::NoCurl)?;
    if !job.adopt(&child) {
        kill(&mut child, &job);
        return Err(TransportError::Supervise);
    }
    let Some(mut stdout) = child.stdout.take() else {
        kill(&mut child, &job);
        return Err(TransportError::NoCurl);
    };
    let reader = std::thread::spawn(move || {
        let mut out = Vec::new();
        let _ = (&mut stdout).take(64 * 1024).read_to_end(&mut out);
        out
    });
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(20)),
            _ => {
                kill(&mut child, &job);
                let _ = reader.join();
                return Err(TransportError::NoCurl);
            }
        }
    }
    let out = reader.join().unwrap_or_default();
    let r = check_curl_version(&String::from_utf8_lossy(&out)).map_err(TransportError::Unsupported);
    CHECKED.get_or_init(|| r).clone()
}

/// Called with the status and each piece of the body; returning false stops the request.
pub type BodySink<'a> = &'a mut dyn FnMut(u16, &[u8]) -> bool;

/// Sends `req` and reads the whole reply (bounded). `on_body` (if given) is called with each piece
/// of the body as it arrives, after the status is known; returning false stops the request.
pub fn send(req: &Request, cancel: &AtomicBool, mut on_body: Option<BodySink>) -> Result<Response, TransportError> {
    if cancel.load(Ordering::SeqCst) {
        return Err(TransportError::Cancelled);
    }
    curl_supported()?;
    // In a Job Object (as Git is for GitHub Sync): if notepad.md exits or crashes, Windows ends curl.
    let job = Job::new().ok_or(TransportError::Supervise)?;
    let mut child = Command::new(crate::system::system_tool("curl.exe"))
        .args(curl_args(req))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW | CREATE_SUSPENDED)
        .spawn()
        .map_err(|_| TransportError::NoCurl)?;
    if !job.adopt(&child) {
        kill(&mut child, &job);
        return Err(TransportError::Supervise);
    }
    {
        let Some(mut stdin) = child.stdin.take() else {
            kill(&mut child, &job);
            return Err(TransportError::NoCurl);
        };
        if stdin.write_all(curl_config(req).as_bytes()).is_err() {
            drop(stdin);
            kill(&mut child, &job);
            return Err(TransportError::NoCurl);
        }
        // Dropping stdin closes it, so curl starts.
    }
    let Some(mut stdout) = child.stdout.take() else {
        kill(&mut child, &job);
        return Err(TransportError::NoCurl);
    };
    let (tx, rx) = mpsc::channel::<Option<Vec<u8>>>();
    let reader = std::thread::spawn(move || {
        let mut buf = vec![0u8; 16 * 1024];
        loop {
            match stdout.read(&mut buf) {
                Ok(0) | Err(_) => {
                    let _ = tx.send(None);
                    return;
                }
                Ok(n) => {
                    if tx.send(Some(buf[..n].to_vec())).is_err() {
                        return;
                    }
                }
            }
        }
    });
    let deadline = Instant::now() + req.timeout + Duration::from_secs(2);
    let mut raw: Vec<u8> = Vec::new();
    let mut head: Option<(u16, usize)> = None;
    let mut delivered = 0usize;
    let outcome: Result<(), TransportError> = loop {
        if cancel.load(Ordering::SeqCst) {
            break Err(TransportError::Cancelled);
        }
        if Instant::now() >= deadline {
            break Err(TransportError::Timeout);
        }
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(Some(chunk)) => {
                if raw.len() + chunk.len() > req.max_bytes + MAX_HEADER_BYTES {
                    break Err(TransportError::TooLarge);
                }
                raw.extend_from_slice(&chunk);
                if head.is_none() {
                    match parse_head(&raw) {
                        Some(Ok(h)) => {
                            head = Some(h);
                            delivered = h.1;
                        }
                        Some(Err(e)) => break Err(e),
                        None if raw.len() > MAX_HEADER_BYTES => break Err(TransportError::Protocol),
                        None => continue,
                    }
                }
                if let (Some((status, _)), Some(cb)) = (head, on_body.as_mut()) {
                    if raw.len() > delivered {
                        let keep_going = cb(status, &raw[delivered..]);
                        delivered = raw.len();
                        if !keep_going {
                            break Err(TransportError::Cancelled);
                        }
                    }
                }
            }
            Ok(None) => break Ok(()),
            Err(mpsc::RecvTimeoutError::Timeout) => continue,
            Err(mpsc::RecvTimeoutError::Disconnected) => break Ok(()),
        }
    };
    match outcome {
        Err(e) => {
            kill(&mut child, &job);
            let _ = reader.join();
            Err(e)
        }
        Ok(()) => {
            let status = child.wait().map_err(|_| TransportError::Other(-1))?;
            let _ = reader.join();
            // A non-zero exit means the reply is incomplete (curl doesn't fail on HTTP errors here).
            if !status.success() {
                return Err(map_exit(status.code()));
            }
            match head {
                Some((code, start)) => Ok(Response { status: code, body: raw.split_off(start) }),
                None => Err(TransportError::Protocol),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_pre_send_failures_count_as_never_sent() {
        // Name lookup, connection refused and TLS handshake: nothing was sent.
        for c in [5, 6, 7, 35, 60] {
            assert!(map_exit(Some(c)).before_send(), "{c}");
        }
        // A broken connection, timeout, protocol error, oversize or unknown exit: it may have been.
        for c in [56, 80, 28, 52, 63, 1, 99] {
            assert!(!map_exit(Some(c)).before_send(), "{c}");
        }
        assert!(!map_exit(None).before_send());
        assert!(!TransportError::Cancelled.before_send());
        assert_eq!(map_exit(Some(56)).code(), "connection");
    }

    #[test]
    fn curl_version_check() {
        let good = "curl 8.4.0 (Windows) libcurl/8.4.0 Schannel WinIDN\nRelease-Date: 2023-10-11\nProtocols: dict file ftp ftps http https imap\nFeatures: AsynchDNS HSTS IPv6 Kerberos Largefile NTLM SPNEGO SSL SSPI threadsafe Unicode UnixSockets\n";
        assert_eq!(check_curl_version(good), Ok(()));
        assert_eq!(check_curl_version(&good.replace("8.4.0", "7.67.0")), Ok(()));
        assert_eq!(check_curl_version(&good.replace("8.4.0", "7.55.1")), Err("curl 7.55.1".into()));
        assert_eq!(check_curl_version(&good.replace("8.4.0", "7.66.9")), Err("curl 7.66.9".into()));
        assert_eq!(check_curl_version(&good.replace(" https", "")), Err("curl 8.4.0, without HTTPS".into()));
        assert_eq!(check_curl_version(&good.replace(" SSL ", " ")), Err("curl 8.4.0, without HTTPS".into()));
        assert!(check_curl_version("").is_err());
        assert!(check_curl_version("not curl at all").is_err());
        let e = TransportError::Unsupported("curl 7.55.1".into());
        assert_eq!(e.code(), "curl_unsupported");
        assert!(e.message().contains("7.67.0") && e.message().contains("No request was sent"));
    }

    #[test]
    fn the_system_curl_is_supported() {
        assert_eq!(curl_supported(), Ok(()));
    }

    fn req(url: &str) -> Request {
        Request {
            method: Method::Get,
            url: url.into(),
            headers: vec![("Authorization".into(), "Bearer SENTINEL-KEY-0123456789".into())],
            body: None,
            loopback_http: false,
            timeout: Duration::from_secs(30),
            connect_timeout: Duration::from_secs(10),
            max_bytes: 1000,
        }
    }

    #[test]
    fn curl_is_run_from_system32_by_full_path() {
        // A bare "curl.exe" would be looked for in the app's own folder first.
        let p = crate::system::system_tool("curl.exe");
        assert!(p.is_absolute(), "{p:?}");
        let s = p.to_string_lossy().to_lowercase();
        assert!(s.ends_with(r"\system32\curl.exe"), "{s}");
        assert!(p.is_file(), "{p:?}");
        let c = crate::system::system_tool("certutil.exe");
        assert!(c.is_absolute() && c.is_file(), "{c:?}");
    }

    #[test]
    fn nothing_secret_is_on_the_command_line() {
        let r = req("https://api.example.com/v1/models");
        let args = curl_args(&r).join(" ");
        assert!(!args.contains("SENTINEL"));
        assert!(!args.contains("api.example.com"));
        assert_eq!(curl_args(&r)[0], "-q");
        assert!(args.contains("--proto =https"));
        assert!(args.contains("--max-redirs 0"));
        assert!(!args.contains("-L") && !args.contains("--location") && !args.contains("--insecure") && !args.contains(" -k"));
        let cfg = curl_config(&r);
        assert!(cfg.contains("SENTINEL"));
    }

    #[test]
    fn loopback_allows_only_http_and_skips_proxies() {
        let mut r = req("http://localhost:1234/v1/models");
        r.loopback_http = true;
        let args = curl_args(&r).join(" ");
        assert!(args.contains("--proto =http") && args.contains("--noproxy *"));
    }

    #[test]
    fn config_values_cannot_break_out() {
        let mut r = req("https://x.example/v1");
        r.headers = vec![("X".into(), "a\"\nurl = \"https://evil".into())];
        let cfg = curl_config(&r);
        assert_eq!(cfg.lines().count(), 2, "{cfg}");
        assert_eq!(cfg.lines().nth(1).unwrap(), r#"header = "X: a\"url = \"https://evil""#);
    }

    #[test]
    fn heads_are_parsed() {
        let r = b"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nbody";
        let (s, at) = parse_head(r).unwrap().unwrap();
        assert_eq!((s, &r[at..]), (200, &b"body"[..]));
        assert_eq!(parse_head(b"HTTP/2 404\r\nx: y\r\n\r\n").unwrap().unwrap().0, 404);
        assert!(parse_head(b"HTTP/1.1 200 OK\r\nx: y").is_none());
        assert!(parse_head(b"garbage\r\n\r\n").unwrap().is_err());
    }
}
