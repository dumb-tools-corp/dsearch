use crate::domain::document::IMAGE_EXTS;
use chrono::{NaiveDate, TimeZone, Utc};
use serde::{Deserialize, Serialize};
use std::path::Path;

const DOC_EXTS: &[&str] = &[
    "pdf", "md", "markdown", "txt", "docx", "pptx", "xlsx", "odt", "ods", "odp", "odg", "odf",
    "rtf", "org", "rst", "tex", "epub", "csv", "scrvn", "xopp", "rnote", "svgz",
];
const NOTE_EXTS: &[&str] = &["scrvn", "xopp", "rnote", "svgz"];
const OFFICE_EXTS: &[&str] = &["docx", "pptx", "xlsx", "odt", "ods", "odp", "odg", "odf"];
const SLIDE_EXTS: &[&str] = &["pptx", "odp"];
const CODE_EXTS: &[&str] = &[
    "rs", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "c", "h", "cc", "cpp", "hpp", "go", "java",
    "kt", "rb", "php", "sh", "bash", "zsh", "fish", "toml", "yaml", "yml", "json", "html", "css",
    "scss", "sql", "nix", "lua", "zig", "swift",
];

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ParsedQuery {
    pub raw: String,
    pub text: String,
    pub types: Vec<String>,
    pub sources: Vec<String>,
    pub in_calendar: bool,
    pub after_raw: Option<String>,
    pub after_timestamp: Option<i64>,
    pub after_date_prefix: Option<String>,
}

impl ParsedQuery {
    pub fn parse(raw: &str) -> Self {
        let mut parsed = Self {
            raw: raw.trim().to_string(),
            ..Self::default()
        };
        let mut free_tokens: Vec<String> = Vec::new();

        for token in raw.split_whitespace() {
            let lower = token.to_ascii_lowercase();
            if let Some(val) = lower.strip_prefix("type:") {
                for part in val.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                    let clean = part.trim_start_matches('.').to_string();
                    if clean == "calendar" || clean == "cal" || clean == "event" {
                        parsed.in_calendar = true;
                    }
                    if !parsed.types.contains(&clean) {
                        parsed.types.push(clean);
                    }
                }
            } else if let Some(val) = lower.strip_prefix("source:") {
                for part in val.split(',').map(str::trim).filter(|s| !s.is_empty()) {
                    let clean = part.to_string();
                    if clean == "calendar" || clean == "cal" {
                        parsed.in_calendar = true;
                    }
                    if !parsed.sources.contains(&clean) {
                        parsed.sources.push(clean);
                    }
                }
            } else if let Some(val) = lower.strip_prefix("in:") {
                match val.trim() {
                    "calendar" | "cal" | "events" => {
                        parsed.in_calendar = true;
                    }
                    "web" | "pages" => {
                        if !parsed.sources.contains(&"web".to_string()) {
                            parsed.sources.push("web".to_string());
                        }
                    }
                    "chat" | "chats" | "conversations" => {
                        if !parsed.sources.contains(&"conversation".to_string()) {
                            parsed.sources.push("conversation".to_string());
                        }
                    }
                    "files" | "file" => {
                        if !parsed.sources.contains(&"file".to_string()) {
                            parsed.sources.push("file".to_string());
                        }
                    }
                    other if !other.is_empty() => {
                        if !parsed.sources.contains(&other.to_string()) {
                            parsed.sources.push(other.to_string());
                        }
                    }
                    _ => {}
                }
            } else if let Some(val) = lower.strip_prefix("after:") {
                if let Some((ts, date_prefix)) = parse_after_value(val.trim()) {
                    parsed.after_raw = Some(val.trim().to_string());
                    parsed.after_timestamp = Some(ts);
                    parsed.after_date_prefix = Some(date_prefix);
                }
            } else {
                free_tokens.push(token.to_string());
            }
        }

        parsed.text = free_tokens.join(" ");
        parsed
    }

    pub fn has_filters(&self) -> bool {
        !self.types.is_empty()
            || !self.sources.is_empty()
            || self.in_calendar
            || self.after_timestamp.is_some()
    }

    pub fn wants_calendar(&self) -> bool {
        self.in_calendar
            || self
                .types
                .iter()
                .any(|t| matches!(t.as_str(), "calendar" | "cal" | "event"))
            || self
                .sources
                .iter()
                .any(|s| matches!(s.as_str(), "calendar" | "cal"))
    }

    pub fn calendar_only(&self) -> bool {
        if !self.wants_calendar() {
            return false;
        }
        let non_cal_types = self
            .types
            .iter()
            .any(|t| !matches!(t.as_str(), "calendar" | "cal" | "event"));
        let non_cal_sources = self
            .sources
            .iter()
            .any(|s| !matches!(s.as_str(), "calendar" | "cal"));
        !non_cal_types && !non_cal_sources
    }

    pub fn wants_files(&self) -> bool {
        if self.calendar_only() {
            return false;
        }
        let type_allows = self.types.is_empty()
            || self.types.iter().any(|t| {
                !matches!(
                    t.as_str(),
                    "web"
                        | "web_page"
                        | "article"
                        | "chat"
                        | "conversation"
                        | "answer"
                        | "calendar"
                        | "cal"
                        | "event"
                )
            });
        let source_allows = self.sources.is_empty()
            || self.sources.iter().any(|s| {
                !matches!(
                    s.as_str(),
                    "web" | "web_page" | "chat" | "conversation" | "answer" | "calendar" | "cal"
                )
            });
        type_allows && source_allows
    }

    pub fn wants_knowledge(&self) -> bool {
        if self.calendar_only() {
            return false;
        }
        let type_allows = self.types.is_empty()
            || self.types.iter().any(|t| {
                matches!(
                    t.as_str(),
                    "web" | "web_page" | "article" | "chat" | "conversation" | "answer"
                )
            });
        let source_allows = self.sources.is_empty()
            || self.sources.iter().any(|s| {
                matches!(
                    s.as_str(),
                    "web" | "web_page" | "chat" | "conversation" | "answer"
                ) || !matches!(
                    s.as_str(),
                    "file" | "files" | "doc" | "image" | "dir" | "calendar" | "cal"
                )
            });
        type_allows && source_allows
    }

    pub fn matches_file(&self, path: &str, source: &str, mtime: Option<i64>) -> bool {
        if let Some(after_ts) = self.after_timestamp {
            match mtime {
                Some(ts) if ts >= after_ts => {}
                _ => return false,
            }
        }
        if !self.types.is_empty() {
            let ext = Path::new(path)
                .extension()
                .and_then(|e| e.to_str())
                .map(|e| e.to_ascii_lowercase())
                .unwrap_or_default();
            let matched = self.types.iter().any(|t| match t.as_str() {
                "image" | "img" | "images" => {
                    source == "image" || IMAGE_EXTS.contains(&ext.as_str())
                }
                "doc" | "docs" | "document" => source == "doc" || DOC_EXTS.contains(&ext.as_str()),
                "note" | "notes" | "handwriting" => NOTE_EXTS.contains(&ext.as_str()),
                "ebook" | "book" | "books" => ext == "epub",
                "office" => OFFICE_EXTS.contains(&ext.as_str()),
                "slides" | "slide" | "presentation" => SLIDE_EXTS.contains(&ext.as_str()),
                "code" => CODE_EXTS.contains(&ext.as_str()),
                "dir" | "folder" => source == "dir",
                "file" => true,
                "web" | "web_page" | "article" | "chat" | "conversation" | "answer"
                | "calendar" | "cal" | "event" => false,
                other => ext == other,
            });
            if !matched {
                return false;
            }
        }
        if !self.sources.is_empty() {
            let path_low = path.to_ascii_lowercase();
            let src_low = source.to_ascii_lowercase();
            let matched = self.sources.iter().any(|s| match s.as_str() {
                "file" | "files" => matches!(src_low.as_str(), "file" | "doc" | "image" | "dir"),
                "doc" | "docs" => src_low == "doc",
                "image" | "images" => src_low == "image",
                "dir" | "dirs" => src_low == "dir",
                "web" | "web_page" | "chat" | "conversation" | "answer" | "calendar" | "cal" => {
                    false
                }
                other => src_low == other || path_low.contains(other),
            });
            if !matched {
                return false;
            }
        }
        true
    }

    pub fn matches_knowledge(&self, kind: &str, url: Option<&str>, updated_at: i64) -> bool {
        if let Some(after_ts) = self.after_timestamp {
            if updated_at < after_ts {
                return false;
            }
        }
        let kind_low = kind.to_ascii_lowercase();
        if !self.types.is_empty() {
            let matched = self.types.iter().any(|t| match t.as_str() {
                "web" | "web_page" | "article" => kind_low == "web_page",
                "chat" | "conversation" => matches!(kind_low.as_str(), "conversation" | "answer"),
                "answer" => kind_low == "answer",
                _ => false,
            });
            if !matched {
                return false;
            }
        }
        if !self.sources.is_empty() {
            let url_low = url.unwrap_or("").to_ascii_lowercase();
            let matched = self.sources.iter().any(|s| match s.as_str() {
                "web" | "web_page" => kind_low == "web_page",
                "chat" | "conversation" => matches!(kind_low.as_str(), "conversation" | "answer"),
                "answer" => kind_low == "answer",
                "file" | "files" | "doc" | "image" | "dir" | "calendar" | "cal" => false,
                other => kind_low == other || (!url_low.is_empty() && url_low.contains(other)),
            });
            if !matched {
                return false;
            }
        }
        true
    }

    pub fn matches_calendar_event(&self, title: &str, start_iso: &str) -> bool {
        if let Some(prefix) = self.after_date_prefix.as_deref() {
            let event_date = start_iso.get(..10).unwrap_or(start_iso);
            if event_date < prefix {
                return false;
            }
        }
        let query_text = self.text.trim().to_ascii_lowercase();
        if query_text.is_empty() {
            return true;
        }
        let hay = format!("{title} {start_iso}").to_ascii_lowercase();
        query_text
            .split_whitespace()
            .all(|token| hay.contains(token))
    }
}

/// Parses `YYYY-MM`, `YYYY-MM-DD`, or `YYYY` into (unix_timestamp, "YYYY-MM-DD").
pub fn parse_after_value(raw: &str) -> Option<(i64, String)> {
    let parts: Vec<&str> = raw.split('-').collect();
    let date = match parts.as_slice() {
        [y] => {
            let year = y.parse::<i32>().ok()?;
            NaiveDate::from_ymd_opt(year, 1, 1)?
        }
        [y, m] => {
            let year = y.parse::<i32>().ok()?;
            let month = m.parse::<u32>().ok()?;
            NaiveDate::from_ymd_opt(year, month, 1)?
        }
        [y, m, d] => {
            let year = y.parse::<i32>().ok()?;
            let month = m.parse::<u32>().ok()?;
            let day = d.parse::<u32>().ok()?;
            NaiveDate::from_ymd_opt(year, month, day)?
        }
        _ => return None,
    };
    let dt = Utc.from_utc_datetime(&date.and_hms_opt(0, 0, 0)?);
    Some((dt.timestamp(), date.format("%Y-%m-%d").to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_inline_filters_and_preserves_free_text() {
        let q = ParsedQuery::parse("thermal resistance type:pdf source:Documents after:2026-03");
        assert_eq!(q.text, "thermal resistance");
        assert_eq!(q.types, vec!["pdf"]);
        assert_eq!(q.sources, vec!["documents"]);
        assert_eq!(q.after_raw.as_deref(), Some("2026-03"));
        assert_eq!(q.after_date_prefix.as_deref(), Some("2026-03-01"));
        assert!(q.after_timestamp.is_some());
        assert!(!q.in_calendar);
    }

    #[test]
    fn in_calendar_routes_to_calendar_only() {
        let q = ParsedQuery::parse("standup in:calendar after:2026-05");
        assert_eq!(q.text, "standup");
        assert!(q.in_calendar);
        assert!(q.wants_calendar());
        assert!(q.calendar_only());
        assert!(!q.wants_files());
        assert!(q.matches_calendar_event("Team Standup", "2026-05-12T09:30:00"));
        assert!(!q.matches_calendar_event("Team Standup", "2026-04-28T09:30:00"));
    }

    #[test]
    fn file_and_knowledge_filters_match_expected_items() {
        let q = ParsedQuery::parse("notes type:pdf after:2026-01");
        let jan_2026 = parse_after_value("2026-01").unwrap().0;
        assert!(q.matches_file("/home/u/lecture.pdf", "doc", Some(jan_2026 + 3600)));
        assert!(!q.matches_file("/home/u/lecture.pdf", "doc", Some(jan_2026 - 3600)));
        assert!(!q.matches_file("/home/u/lecture.md", "doc", Some(jan_2026 + 3600)));

        let web_q = ParsedQuery::parse("rust source:web");
        assert!(web_q.matches_knowledge("web_page", Some("https://doc.rust-lang.org"), jan_2026));
        assert!(!web_q.matches_knowledge("conversation", None, jan_2026));
        assert!(!web_q.wants_files());

        let notes_q = ParsedQuery::parse("type:notes entropy");
        assert!(notes_q.matches_file("/home/u/Entropy.rnote", "doc", None));
        assert!(notes_q.matches_file("/home/u/Integrals.scrvn", "doc", None));
        assert!(notes_q.matches_file("/home/u/Lab5.xopp", "doc", None));
        assert!(!notes_q.matches_file("/home/u/book.epub", "doc", None));

        let ebook_q = ParsedQuery::parse("type:ebook mistborn");
        assert!(ebook_q.matches_file("/home/u/Mistborn.epub", "doc", None));
        assert!(!ebook_q.matches_file("/home/u/Entropy.rnote", "doc", None));

        let office_q = ParsedQuery::parse("type:office lecture");
        assert!(office_q.matches_file("/home/u/slides.pptx", "doc", None));
        assert!(office_q.matches_file("/home/u/notes.odt", "doc", None));
        assert!(!office_q.matches_file("/home/u/photo.png", "image", None));
    }
}
