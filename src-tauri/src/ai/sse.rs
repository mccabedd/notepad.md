//! An incremental, bounded reader for Server-Sent Events (the streams every provider replies with).
//!
//! Bytes arrive in pieces of any size: a piece can end inside a line, inside a CR LF pair or inside
//! a multi-byte UTF-8 character. Lines are split on the bytes (LF, CR LF or a lone CR), so a
//! character is only decoded once its whole line is here.
//!
//! - `data:` lines of one event are joined with LF; `event:` names it; `id:` and `retry:` are
//!   ignored (requests are never replayed). Lines starting with `:` are comments.
//! - A blank line ends an event. An event with no data is skipped.
//! - `finish()` at the end of the stream: a last line without its line break is still read, and a
//!   last event without its blank line is still returned (the adapter decides whether the stream
//!   was complete).
//! - A line that isn't UTF-8, or a line or event past `MAX_EVENT_BYTES`, is an error.

pub const MAX_EVENT_BYTES: usize = 1024 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Event {
    /// The `event:` name ("" when there was none, which SSE calls "message").
    pub name: String,
    pub data: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SseError {
    /// A line or an event was larger than allowed.
    TooLarge,
    /// A line wasn't valid UTF-8.
    Encoding,
}

#[derive(Default)]
pub struct Parser {
    /// The bytes of the line being read.
    line: Vec<u8>,
    /// The last piece ended with a CR: a LF at the start of the next one belongs to it.
    after_cr: bool,
    name: String,
    data: String,
    has_data: bool,
    failed: Option<SseError>,
}

impl Parser {
    pub fn new() -> Self {
        Parser::default()
    }

    /// Reads a piece of the stream; returns the events it completed.
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<Event>, SseError> {
        if let Some(e) = self.failed {
            return Err(e);
        }
        let mut out = Vec::new();
        if bytes.is_empty() {
            return Ok(out);
        }
        let mut i = 0;
        if self.after_cr && bytes.first() == Some(&b'\n') {
            i = 1;
        }
        self.after_cr = false;
        while i < bytes.len() {
            let b = bytes[i];
            i += 1;
            match b {
                b'\n' | b'\r' => {
                    if b == b'\r' {
                        if i < bytes.len() {
                            if bytes[i] == b'\n' {
                                i += 1;
                            }
                        } else {
                            self.after_cr = true;
                        }
                    }
                    let line = std::mem::take(&mut self.line);
                    if let Err(e) = self.take_line(&line, &mut out) {
                        self.failed = Some(e);
                        return Err(e);
                    }
                }
                _ => {
                    if self.line.len() >= MAX_EVENT_BYTES {
                        self.failed = Some(SseError::TooLarge);
                        return Err(SseError::TooLarge);
                    }
                    self.line.push(b);
                }
            }
        }
        Ok(out)
    }

    /// The end of the stream: reads what is left. Returns the last event, if any.
    pub fn finish(&mut self) -> Result<Vec<Event>, SseError> {
        if let Some(e) = self.failed {
            return Err(e);
        }
        let mut out = Vec::new();
        if !self.line.is_empty() {
            let line = std::mem::take(&mut self.line);
            self.take_line(&line, &mut out)?;
        }
        self.dispatch(&mut out);
        Ok(out)
    }

    fn take_line(&mut self, line: &[u8], out: &mut Vec<Event>) -> Result<(), SseError> {
        if line.is_empty() {
            self.dispatch(out);
            return Ok(());
        }
        let line = std::str::from_utf8(line).map_err(|_| SseError::Encoding)?;
        if line.starts_with(':') {
            return Ok(());
        }
        let (field, value) = match line.split_once(':') {
            Some((f, v)) => (f, v.strip_prefix(' ').unwrap_or(v)),
            None => (line, ""),
        };
        match field {
            "data" => {
                if self.data.len() + value.len() + 1 > MAX_EVENT_BYTES {
                    return Err(SseError::TooLarge);
                }
                if self.has_data {
                    self.data.push('\n');
                }
                self.data.push_str(value);
                self.has_data = true;
            }
            "event" => {
                self.name = value.chars().take(200).collect();
            }
            _ => {} // id, retry and unknown fields
        }
        Ok(())
    }

    fn dispatch(&mut self, out: &mut Vec<Event>) {
        let name = std::mem::take(&mut self.name);
        if self.has_data {
            out.push(Event { name, data: std::mem::take(&mut self.data) });
        }
        self.data.clear();
        self.has_data = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn all(input: &[u8]) -> Vec<Event> {
        let mut p = Parser::new();
        let mut v = p.feed(input).unwrap();
        v.extend(p.finish().unwrap());
        v
    }

    fn ev(name: &str, data: &str) -> Event {
        Event { name: name.into(), data: data.into() }
    }

    #[test]
    fn basic_frames_comments_and_fields() {
        let s = b": a comment\nevent: one\ndata: {\"a\":1}\nid: 7\nretry: 10\n\ndata:no-space\n\n";
        assert_eq!(all(s), vec![ev("one", "{\"a\":1}"), ev("", "no-space")]);
    }

    #[test]
    fn multiline_data_is_joined() {
        assert_eq!(all(b"data: a\ndata: b\ndata:\n\n"), vec![ev("", "a\nb\n")]);
    }

    #[test]
    fn crlf_and_lone_cr() {
        assert_eq!(all(b"event: x\r\ndata: 1\r\n\r\ndata: 2\r\rdata: 3\n\n"), vec![ev("x", "1"), ev("", "2"), ev("", "3")]);
    }

    #[test]
    fn events_without_data_are_skipped() {
        assert_eq!(all(b"event: ping\n\nevent: x\ndata: y\n\n"), vec![ev("x", "y")]);
    }

    #[test]
    fn trailing_frame_without_blank_line() {
        assert_eq!(all(b"data: a\n\ndata: last"), vec![ev("", "a"), ev("", "last")]);
        assert_eq!(all(b"data: a\n\ndata: last\n"), vec![ev("", "a"), ev("", "last")]);
    }

    #[test]
    fn every_split_point_gives_the_same_events() {
        // Multi-byte characters (2, 3 and 4 bytes), CR LF pairs, comments and an unterminated end.
        let s = "event: delta\r\ndata: {\"t\":\"héllo — 世界 🎉\"}\r\n\r\n: keep-alive\n\ndata: x\ndata: ÿ\n\nevent: end\ndata: [DONE]".as_bytes();
        let expected = all(s);
        assert_eq!(expected.len(), 3);
        assert_eq!(expected[0].data, "{\"t\":\"héllo — 世界 🎉\"}");
        for a in 0..=s.len() {
            for b in a..=s.len() {
                let mut p = Parser::new();
                let mut got = p.feed(&s[..a]).unwrap();
                got.extend(p.feed(&s[a..b]).unwrap());
                got.extend(p.feed(&s[b..]).unwrap());
                got.extend(p.finish().unwrap());
                assert_eq!(got, expected, "split at {a},{b}");
            }
        }
    }

    #[test]
    fn byte_at_a_time() {
        let s = "data: 世界\r\n\r\ndata: b\r\n\r\n".as_bytes();
        let mut p = Parser::new();
        let mut got = Vec::new();
        for b in s {
            got.extend(p.feed(std::slice::from_ref(b)).unwrap());
        }
        got.extend(p.finish().unwrap());
        assert_eq!(got, vec![ev("", "世界"), ev("", "b")]);
    }

    #[test]
    fn invalid_utf8_is_an_error_and_stays_one() {
        let mut p = Parser::new();
        assert_eq!(p.feed(b"data: \xff\xfe\n\n"), Err(SseError::Encoding));
        assert_eq!(p.feed(b"data: ok\n\n"), Err(SseError::Encoding));
        assert_eq!(p.finish(), Err(SseError::Encoding));
    }

    #[test]
    fn bounds() {
        let mut p = Parser::new();
        let big = vec![b'a'; MAX_EVENT_BYTES + 10];
        assert_eq!(p.feed(&big), Err(SseError::TooLarge));
        // Many data lines that are each small but together too large.
        let mut p = Parser::new();
        let line = format!("data: {}\n", "b".repeat(1000));
        let mut res = Ok(vec![]);
        for _ in 0..(MAX_EVENT_BYTES / 1000 + 2) {
            res = p.feed(line.as_bytes());
            if res.is_err() {
                break;
            }
        }
        assert_eq!(res, Err(SseError::TooLarge));
    }
}
