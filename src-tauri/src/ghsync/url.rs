//! The Remote URL setting: a GitHub repository over HTTPS or SSH, nothing else.

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Transport {
    Https,
    Ssh,
    /// Test fixtures only (never accepted from the settings page).
    File,
}

/// A validated GitHub repository address. `owner` and `repo` keep their case; `same_repo` compares
/// them the way GitHub does (case-insensitively, with or without .git).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RepoUrl {
    pub transport: Transport,
    pub owner: String,
    pub repo: String,
    /// The text to give Git, exactly as entered.
    pub raw: String,
}

impl RepoUrl {
    pub fn same_repo(&self, other: &RepoUrl) -> bool {
        if self.transport == Transport::File || other.transport == Transport::File {
            return self.transport == other.transport && self.raw.eq_ignore_ascii_case(&other.raw);
        }
        self.owner.eq_ignore_ascii_case(&other.owner) && strip_git(&self.repo).eq_ignore_ascii_case(strip_git(&other.repo))
    }
}

fn strip_git(s: &str) -> &str {
    s.strip_suffix(".git").unwrap_or(s)
}

fn valid_owner(s: &str) -> bool {
    !s.is_empty() && s.len() <= 39 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') && !s.starts_with('-') && !s.ends_with('-')
}

fn valid_repo(s: &str) -> bool {
    let base = strip_git(s);
    !base.is_empty() && base.len() <= 100 && base != "." && base != ".." && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.')
}

fn owner_repo(path: &str) -> Option<(String, String)> {
    let mut parts = path.split('/');
    let owner = parts.next()?;
    let repo = parts.next()?;
    if parts.next().is_some() || !valid_owner(owner) || !valid_repo(repo) {
        return None;
    }
    Some((owner.to_string(), repo.to_string()))
}

/// Accepts https://github.com/OWNER/REPO[.git], git@github.com:OWNER/REPO[.git] and
/// ssh://git@github.com[:22]/OWNER/REPO[.git]. Anything else (credentials in the URL, another host,
/// a query, percent-encoding, extra path segments, other protocols) is refused.
pub fn parse(input: &str) -> Option<RepoUrl> {
    let s = input;
    if s.is_empty() || s.len() > 300 || !s.is_ascii() || s.bytes().any(|b| b <= b' ' || b == 0x7f || b == b'%' || b == b'\\') {
        return None;
    }
    const PREFIXES: [(&str, Transport); 4] = [
        ("https://github.com/", Transport::Https),
        ("git@github.com:", Transport::Ssh),
        ("ssh://git@github.com/", Transport::Ssh),
        ("ssh://git@github.com:22/", Transport::Ssh),
    ];
    let (transport, rest) = PREFIXES.into_iter().find_map(|(p, t)| s.strip_prefix(p).map(|r| (t, r)))?;
    if rest.contains('?') || rest.contains('#') || rest.contains('@') || rest.contains(':') {
        return None;
    }
    let (owner, repo) = owner_repo(rest)?;
    Some(RepoUrl { transport, owner, repo, raw: s.to_string() })
}

/// How a remote's configured URL is read. Same rules as the setting, plus local bare repositories
/// when (and only when) a test fixture allows them.
pub fn parse_configured(s: &str, allow_file: bool) -> Option<RepoUrl> {
    if let Some(u) = parse(s) {
        return Some(u);
    }
    if allow_file && s.starts_with("file:///") {
        return Some(RepoUrl { transport: Transport::File, owner: String::new(), repo: String::new(), raw: s.to_string() });
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_the_three_github_forms() {
        for ok in [
            "https://github.com/mccabedd/mccabedd.git",
            "https://github.com/octo-org/my.repo_name",
            "git@github.com:mccabedd/mccabedd.git",
            "ssh://git@github.com/owner/repo.git",
            "ssh://git@github.com:22/owner/repo",
        ] {
            assert!(parse(ok).is_some(), "{ok}");
        }
    }

    #[test]
    fn refuses_everything_else() {
        for bad in [
            "",
            "http://github.com/o/r.git",
            "https://user:token@github.com/o/r.git",
            "https://token@github.com/o/r.git",
            "https://github.com/o/r.git?x=1",
            "https://github.com/o/r.git#frag",
            "https://github.com/o/r/extra",
            "https://github.com/o/../r",
            "https://github.com/o/..",
            "https://github.com/o/.",
            "https://github.com/o/r%2e",
            "https://gitlab.com/o/r.git",
            "https://github.com.evil.example/o/r.git",
            "https://github.com:8443/o/r.git",
            "github.com/o/r",
            "file:///C:/repos/r.git",
            "ext::sh -c touch% /tmp/x",
            "git@github.com:o/r.git ",
            " https://github.com/o/r.git",
            "deploy@github.com:o/r.git",
            "ssh://root@github.com/o/r.git",
            "ssh://git@github.com:2222/o/r.git",
            "https://github.com/-o/r",
            "https://github.com/o/r\n",
            "https://github.com/o/ŕ",
            "C:\\repos\\r",
        ] {
            assert!(parse(bad).is_none(), "{bad:?}");
        }
    }

    #[test]
    fn same_repo_ignores_case_dot_git_and_transport() {
        let a = parse("https://github.com/McCabedd/Notes.git").unwrap();
        let b = parse("git@github.com:mccabedd/notes").unwrap();
        let c = parse("https://github.com/mccabedd/notes2").unwrap();
        assert!(a.same_repo(&b));
        assert!(!a.same_repo(&c));
    }

    #[test]
    fn file_urls_only_for_fixtures() {
        assert!(parse_configured("file:///C:/x/remote.git", false).is_none());
        assert!(parse_configured("file:///C:/x/remote.git", true).is_some());
    }
}
