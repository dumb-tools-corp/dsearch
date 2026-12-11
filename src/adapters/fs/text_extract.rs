use crate::adapters::fs::image_header::get_image_dimensions;
use crate::config::{
    resolve_executable, DocumentIndexingConfig, ImageIndexingConfig, NotesIndexingConfig,
};
use crate::domain::document::is_image_extension;
use crate::ports::extractor::TextExtractor;
use quick_xml::events::Event;
use quick_xml::Reader;
use std::collections::HashMap;
use std::fs::File;
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use zip::ZipArchive;

const MAX_EXTRACT_BYTES: u64 = 50 * 1024 * 1024;
const MAX_TEXT_CHARS: usize = 160_000;
const MAX_ARCHIVE_XML_BYTES: u64 = 12 * 1024 * 1024;
const MAX_ARCHIVE_TOTAL_XML_BYTES: u64 = 32 * 1024 * 1024;
const MAX_THUMBNAIL_BYTES: u64 = 8 * 1024 * 1024;

static TEMP_OCR_COUNTER: AtomicU64 = AtomicU64::new(0);

const TEXT_EXTS: &[&str] = &[
    "txt", "md", "markdown", "rst", "org", "tex", "typ", "py", "c", "cpp", "cc", "h", "hpp", "go",
    "rs", "ts", "tsx", "js", "jsx", "v", "odin", "java", "kt", "sh", "fish", "zsh", "bash", "qml",
    "json", "toml", "yaml", "yml", "csv", "tsv", "html", "htm", "xml", "css", "scss", "sql", "ini",
    "conf", "cfg", "log",
];

const OFFICE_ARCHIVE_EXTS: &[&str] = &[
    "epub", "docx", "pptx", "xlsx", "odt", "ods", "odp", "odg", "odf",
];

const NOTE_EXTS: &[&str] = &["scrvn", "xopp", "rnote", "svgz"];

/// True for files whose indexed body is the raw file text, so a body line number
/// is also the line number in the file (not PDFs, Office/EPUB archives, or note files).
pub fn is_plain_text_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| TEXT_EXTS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

/// True for handwritten/vector note formats handled by `scrvn2write` (`.scrvn`, `.xopp`, `.rnote`, `.svgz`).
pub fn is_note_document_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| NOTE_EXTS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

/// True for ZIP-based eBook/Office document formats (`.epub`, `.docx`, `.pptx`, `.xlsx`, `.odt`, `.ods`, `.odp`, `.odg`, `.odf`).
pub fn is_office_document_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| OFFICE_ARCHIVE_EXTS.contains(&e.to_ascii_lowercase().as_str()))
        .unwrap_or(false)
}

pub struct CompositeTextExtractor {
    pub images: ImageIndexingConfig,
    pub notes: NotesIndexingConfig,
    pub documents: DocumentIndexingConfig,
}

impl TextExtractor for CompositeTextExtractor {
    fn extract_text(&self, path: &Path, size: u64) -> String {
        if size == 0 || size > MAX_EXTRACT_BYTES {
            return String::new();
        }
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            return String::new();
        };
        let low = ext.to_ascii_lowercase();

        if low == "pdf" {
            return extract_pdf_text(path);
        }
        if self.notes.enabled && self.notes.matches_extension(&low) {
            return extract_note_text_with_bin(path, &self.notes.binary);
        }
        if self.documents.matches_extension(&low) {
            return extract_archive_document_text(path, &low);
        }
        if TEXT_EXTS.contains(&low.as_str()) {
            if let Ok(bytes) = std::fs::read(path) {
                return String::from_utf8_lossy(&bytes)
                    .chars()
                    .take(MAX_TEXT_CHARS)
                    .collect();
            }
        }
        String::new()
    }

    fn is_indexable_image(&self, path: &Path, size: u64) -> bool {
        if !self.images.enabled || !is_image_extension(path) {
            return false;
        }
        if !(self.images.min_file_bytes..=self.images.max_file_bytes).contains(&size) {
            return false;
        }
        if let Some(parent) = path.parent() {
            for comp in parent.components() {
                if let Some(name) = comp.as_os_str().to_str() {
                    if self
                        .images
                        .excluded_directories
                        .iter()
                        .any(|excluded| excluded.eq_ignore_ascii_case(name))
                    {
                        return false;
                    }
                }
            }
        }
        if let Some((w, h)) = get_image_dimensions(path) {
            if w < self.images.min_dimension || h < self.images.min_dimension {
                return false;
            }
        }
        true
    }

    fn is_extractable_text(&self, path: &Path, size: u64) -> bool {
        if size == 0 || size > MAX_EXTRACT_BYTES {
            return false;
        }
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else {
            return false;
        };
        let low = ext.to_ascii_lowercase();
        low == "pdf"
            || (self.notes.enabled && self.notes.matches_extension(&low))
            || self.documents.matches_extension(&low)
            || TEXT_EXTS.contains(&low.as_str())
    }
}

fn note_command(binary: &str) -> Command {
    if let Some(resolved) = resolve_executable(binary) {
        Command::new(resolved)
    } else {
        Command::new(binary)
    }
}

fn extract_pdf_text(path: &Path) -> String {
    let Ok(out) = Command::new("pdftotext")
        .args(["-q", "-enc", "UTF-8"])
        .arg(path)
        .arg("-")
        .stderr(Stdio::null())
        .output()
    else {
        return String::new();
    };
    if out.status.success() {
        String::from_utf8_lossy(&out.stdout)
            .chars()
            .take(MAX_TEXT_CHARS)
            .collect()
    } else {
        String::new()
    }
}

fn extract_note_text_with_bin(path: &Path, binary: &str) -> String {
    let Ok(out) = note_command(binary)
        .arg("text")
        .arg(path)
        .stderr(Stdio::null())
        .output()
    else {
        return String::new();
    };
    if out.status.success() {
        String::from_utf8_lossy(&out.stdout)
            .replace('\u{000c}', "\n\n")
            .chars()
            .take(MAX_TEXT_CHARS)
            .collect()
    } else {
        String::new()
    }
}

// ---------------------------------------------------------------------------
// Resilient ZIP container access (central directory + streaming LFH fallback)
// ---------------------------------------------------------------------------

enum ResilientZip {
    Archive(ZipArchive<File>),
    Streamed(Vec<(String, Vec<u8>)>),
}

impl ResilientZip {
    fn open(path: &Path, max_total_bytes: u64, filter: impl Fn(&str) -> bool) -> Option<Self> {
        let file = File::open(path).ok()?;
        if let Ok(archive) = ZipArchive::new(file) {
            return Some(Self::Archive(archive));
        }
        // Fallback for truncated / missing-EOCD ZIPs (e.g. partial EPUB downloads):
        // sequentially scan intact local file headers (`PK\x03\x04`).
        let file = File::open(path).ok()?;
        let mut reader = BufReader::new(file);
        let mut entries = Vec::new();
        let mut total_bytes = 0u64;
        loop {
            match zip::read::read_zipfile_from_stream(&mut reader) {
                Ok(Some(entry)) => {
                    let name = entry.name().to_string();
                    if entry.is_dir() || !filter(&name) {
                        // Drain remaining bytes of skipped entry so stream advances cleanly.
                        let mut sink = std::io::sink();
                        let _ = std::io::copy(&mut entry.take(MAX_ARCHIVE_XML_BYTES), &mut sink);
                        continue;
                    }
                    let remaining = max_total_bytes.saturating_sub(total_bytes);
                    let cap = remaining.min(MAX_ARCHIVE_XML_BYTES);
                    if cap == 0 {
                        break;
                    }
                    let mut buf = Vec::new();
                    if entry.take(cap + 1).read_to_end(&mut buf).is_ok()
                        && (buf.len() as u64) <= cap
                    {
                        total_bytes = total_bytes.saturating_add(buf.len() as u64);
                        entries.push((name, buf));
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
        if entries.is_empty() {
            None
        } else {
            Some(Self::Streamed(entries))
        }
    }

    fn list_names(&mut self) -> Vec<String> {
        match self {
            Self::Archive(archive) => {
                let mut names = Vec::with_capacity(archive.len());
                for i in 0..archive.len() {
                    if let Ok(entry) = archive.by_index(i) {
                        if !entry.is_dir() {
                            names.push(entry.name().to_string());
                        }
                    }
                }
                names
            }
            Self::Streamed(entries) => entries.iter().map(|(n, _)| n.clone()).collect(),
        }
    }

    fn read_member(
        &mut self,
        target: &str,
        max_member_bytes: u64,
        max_total_bytes: u64,
        total_bytes: &mut u64,
    ) -> Option<Vec<u8>> {
        let normalized_target = normalize_zip_path(target);
        match self {
            Self::Archive(archive) => {
                let exact_name = if archive.by_name(target).is_ok() {
                    Some(target.to_string())
                } else if archive.by_name(&normalized_target).is_ok() {
                    Some(normalized_target.clone())
                } else {
                    let low_target = normalized_target.to_ascii_lowercase();
                    (0..archive.len()).find_map(|i| {
                        let e = archive.by_index(i).ok()?;
                        if normalize_zip_path(e.name()).eq_ignore_ascii_case(&low_target) {
                            Some(e.name().to_string())
                        } else {
                            None
                        }
                    })
                }?;

                let entry = archive.by_name(&exact_name).ok()?;
                let remaining = max_total_bytes.saturating_sub(*total_bytes);
                let cap = remaining.min(max_member_bytes);
                if cap == 0 || (entry.size() > 0 && entry.size() > cap) {
                    return None;
                }
                let mut bytes = Vec::with_capacity(entry.size().min(cap) as usize);
                if entry.take(cap + 1).read_to_end(&mut bytes).is_err()
                    || (bytes.len() as u64) > cap
                {
                    return None;
                }
                *total_bytes = total_bytes.saturating_add(bytes.len() as u64);
                Some(bytes)
            }
            Self::Streamed(entries) => {
                let found = entries
                    .iter()
                    .find(|(n, _)| n == target || normalize_zip_path(n) == normalized_target)
                    .or_else(|| {
                        entries.iter().find(|(n, _)| {
                            normalize_zip_path(n).eq_ignore_ascii_case(&normalized_target)
                        })
                    })?;
                if (found.1.len() as u64) > max_member_bytes
                    || total_bytes.saturating_add(found.1.len() as u64) > max_total_bytes
                {
                    return None;
                }
                *total_bytes = total_bytes.saturating_add(found.1.len() as u64);
                Some(found.1.clone())
            }
        }
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn normalize_zip_path(raw: &str) -> String {
    let replaced = raw.replace('\\', "/");
    let mut parts: Vec<&str> = Vec::new();
    for seg in replaced.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            other => parts.push(other),
        }
    }
    parts.join("/")
}

fn resolve_zip_rel_path(base_dir: &str, href: &str) -> String {
    let clean_href = percent_decode(href.split('#').next().unwrap_or(href).trim());
    if base_dir.is_empty() || clean_href.starts_with('/') {
        return normalize_zip_path(&clean_href);
    }
    normalize_zip_path(&format!("{base_dir}/{clean_href}"))
}

fn extract_numeric_suffix(name: &str) -> u32 {
    let stem = name
        .rsplit('/')
        .next()
        .unwrap_or(name)
        .split('.')
        .next()
        .unwrap_or("");
    let digits: String = stem.chars().filter(|c| c.is_ascii_digit()).collect();
    digits.parse::<u32>().unwrap_or(u32::MAX)
}

fn local_xml_name(raw: &[u8]) -> &[u8] {
    match raw.iter().rposition(|&b| b == b':') {
        Some(pos) => &raw[pos + 1..],
        None => raw,
    }
}

fn push_break(out: &mut String, newline: bool) {
    if out.is_empty() {
        return;
    }
    if newline {
        while out.ends_with(' ') {
            out.pop();
        }
        if !out.ends_with('\n') {
            out.push('\n');
        }
    } else if !out.ends_with(char::is_whitespace) {
        out.push(' ');
    }
}

fn append_collapsed_text(
    src: &str,
    out: &mut String,
    chars: &mut usize,
    ensure_leading_space: bool,
) {
    let mut pending_space =
        ensure_leading_space && !out.is_empty() && !out.ends_with(char::is_whitespace);
    for ch in src.chars() {
        if *chars >= MAX_TEXT_CHARS {
            break;
        }
        if ch.is_whitespace() {
            if !out.is_empty() && !out.ends_with(char::is_whitespace) {
                pending_space = true;
            }
            continue;
        }
        if pending_space {
            out.push(' ');
            *chars += 1;
            if *chars >= MAX_TEXT_CHARS {
                break;
            }
            pending_space = false;
        }
        out.push(ch);
        *chars += 1;
    }
    // Preserve trailing space inside inline runs (e.g. `<w:t xml:space="preserve">Hello </w:t>`)
    // so adjacent runs don't glue separate words together, while non-space runs stay contiguous.
    if pending_space
        && *chars < MAX_TEXT_CHARS
        && !out.is_empty()
        && !out.ends_with(char::is_whitespace)
    {
        out.push(' ');
        *chars += 1;
    }
}

/// Strip inline HTML tags that sometimes appear escaped inside EPUB `<dc:description>` metadata.
fn strip_inline_html(raw: &str) -> String {
    if !raw.contains('<') {
        return raw.trim().to_string();
    }
    let mut out = String::with_capacity(raw.len());
    let mut in_tag = false;
    for ch in raw.chars() {
        if ch == '<' {
            in_tag = true;
            if !out.is_empty() && !out.ends_with(char::is_whitespace) {
                out.push(' ');
            }
        } else if ch == '>' {
            in_tag = false;
        } else if !in_tag {
            out.push(ch);
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Parse XML/XHTML bytes and append human-readable text with accurate block/paragraph
/// spacing while preserving intra-word XML runs (e.g. split `<w:t>` / `<a:t>` / `<span>`)
/// and skipping `<script>`, `<style>`, `<head>`, and Office non-body noise.
fn append_structured_xml_text(
    xml_bytes: &[u8],
    is_xhtml: bool,
    out: &mut String,
    chars: &mut usize,
) {
    let xml_str = String::from_utf8_lossy(xml_bytes);
    let mut reader = Reader::from_str(&xml_str);
    reader.config_mut().trim_text(false);
    let mut skip_depth: usize = 0;

    loop {
        if *chars >= MAX_TEXT_CHARS {
            break;
        }
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let name = e.name();
                let local = local_xml_name(name.as_ref());
                if skip_depth > 0 {
                    skip_depth += 1;
                } else if is_xhtml
                    && (local.eq_ignore_ascii_case(b"script")
                        || local.eq_ignore_ascii_case(b"style")
                        || local.eq_ignore_ascii_case(b"head"))
                {
                    skip_depth += 1;
                } else if !is_xhtml
                    && matches!(
                        local,
                        b"instrText"
                            | b"delText"
                            | b"fldChar"
                            | b"binary-data"
                            | b"automatic-styles"
                            | b"font-face-decls"
                            | b"styles"
                            | b"master-styles"
                    )
                {
                    skip_depth += 1;
                } else if matches!(
                    local,
                    b"p" | b"h"
                        | b"div"
                        | b"li"
                        | b"tr"
                        | b"table-row"
                        | b"si"
                        | b"h1"
                        | b"h2"
                        | b"h3"
                        | b"h4"
                        | b"h5"
                        | b"h6"
                        | b"section"
                        | b"article"
                        | b"blockquote"
                        | b"page"
                ) {
                    push_break(out, true);
                } else if matches!(local, b"td" | b"th" | b"tc" | b"table-cell") {
                    push_break(out, false);
                }
            }
            Ok(Event::Empty(e)) => {
                if skip_depth == 0 {
                    let name = e.name();
                    let local = local_xml_name(name.as_ref());
                    if matches!(local, b"br" | b"cr" | b"line-break") {
                        push_break(out, true);
                    } else if matches!(local, b"tab" | b"s") {
                        push_break(out, false);
                    }
                }
            }
            Ok(Event::End(e)) => {
                if skip_depth > 0 {
                    skip_depth -= 1;
                } else {
                    let name = e.name();
                    let local = local_xml_name(name.as_ref());
                    if matches!(
                        local,
                        b"p" | b"h"
                            | b"div"
                            | b"li"
                            | b"tr"
                            | b"table-row"
                            | b"si"
                            | b"h1"
                            | b"h2"
                            | b"h3"
                            | b"h4"
                            | b"h5"
                            | b"h6"
                            | b"page"
                    ) {
                        push_break(out, true);
                    } else if matches!(local, b"td" | b"th" | b"tc" | b"table-cell") {
                        push_break(out, false);
                    }
                }
            }
            Ok(Event::Text(e)) if skip_depth == 0 => {
                if let Ok(txt) = e.unescape() {
                    if !txt.trim().is_empty() || (txt.contains(' ') && !out.is_empty()) {
                        append_collapsed_text(&txt, out, chars, false);
                    }
                }
            }
            Ok(Event::CData(e)) if skip_depth == 0 => {
                let txt = String::from_utf8_lossy(e.as_ref());
                if !txt.trim().is_empty() {
                    append_collapsed_text(&txt, out, chars, false);
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
}

/// Extract only human-meaningful metadata tags from ODF `meta.xml`
/// (skipping generator strings, timestamps, and editing statistics).
fn append_odf_meta_text(xml_bytes: &[u8], out: &mut String, chars: &mut usize) {
    let xml_str = String::from_utf8_lossy(xml_bytes);
    let mut reader = Reader::from_str(&xml_str);
    let mut in_meta = false;
    loop {
        if *chars >= MAX_TEXT_CHARS {
            break;
        }
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let name = e.name();
                let local = local_xml_name(name.as_ref());
                if matches!(
                    local,
                    b"title"
                        | b"subject"
                        | b"description"
                        | b"keyword"
                        | b"creator"
                        | b"initial-creator"
                ) {
                    in_meta = true;
                }
            }
            Ok(Event::End(_)) => in_meta = false,
            Ok(Event::Text(e)) if in_meta => {
                if let Ok(txt) = e.unescape() {
                    let t = txt.trim();
                    if !t.is_empty() {
                        push_break(out, true);
                        append_collapsed_text(t, out, chars, false);
                    }
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
}

/// Extract text cells from XLSX `xl/worksheets/sheet*.xml` while skipping
/// `<c t="s"><v>123</v></c>` shared-string integer index noise.
fn append_xlsx_sheet_text(xml_bytes: &[u8], out: &mut String, chars: &mut usize) {
    let xml_str = String::from_utf8_lossy(xml_bytes);
    let mut reader = Reader::from_str(&xml_str);
    let mut cell_is_shared_str = false;
    let mut cell_is_text = false;
    let mut in_inline_text = false;
    let mut in_value = false;

    loop {
        if *chars >= MAX_TEXT_CHARS {
            break;
        }
        match reader.read_event() {
            Ok(Event::Start(e)) => {
                let name = e.name();
                let local = local_xml_name(name.as_ref());
                match local {
                    b"row" => push_break(out, true),
                    b"c" => {
                        cell_is_shared_str = false;
                        cell_is_text = false;
                        for attr in e.attributes().flatten() {
                            if attr.key.as_ref() == b"t" {
                                if let Ok(v) = attr.unescape_value() {
                                    if v.as_ref() == "s" {
                                        cell_is_shared_str = true;
                                    } else if matches!(v.as_ref(), "inlineStr" | "str") {
                                        cell_is_text = true;
                                    }
                                }
                            }
                        }
                    }
                    b"t" if !cell_is_shared_str => in_inline_text = true,
                    b"v" if !cell_is_shared_str && cell_is_text => in_value = true,
                    _ => {}
                }
            }
            Ok(Event::End(e)) => {
                let name = e.name();
                let local = local_xml_name(name.as_ref());
                match local {
                    b"row" => push_break(out, true),
                    b"c" => {
                        cell_is_shared_str = false;
                        cell_is_text = false;
                    }
                    b"t" => in_inline_text = false,
                    b"v" => in_value = false,
                    _ => {}
                }
            }
            Ok(Event::Text(e)) if in_inline_text || in_value => {
                if let Ok(txt) = e.unescape() {
                    let t = txt.trim();
                    if !t.is_empty() {
                        push_break(out, false);
                        append_collapsed_text(t, out, chars, false);
                    }
                }
            }
            Ok(Event::Eof) | Err(_) => break,
            _ => {}
        }
    }
}

struct EpubPackageInfo {
    metadata_lines: Vec<String>,
    spine_files: Vec<String>,
    cover_path: Option<String>,
}

fn parse_epub_package(zip: &mut ResilientZip, total_bytes: &mut u64) -> EpubPackageInfo {
    let mut info = EpubPackageInfo {
        metadata_lines: Vec::new(),
        spine_files: Vec::new(),
        cover_path: None,
    };

    // 1. Locate OPF package path from META-INF/container.xml
    let mut opf_path: Option<String> = None;
    if let Some(container_xml) = zip.read_member(
        "META-INF/container.xml",
        MAX_ARCHIVE_XML_BYTES,
        MAX_ARCHIVE_TOTAL_XML_BYTES,
        total_bytes,
    ) {
        let s = String::from_utf8_lossy(&container_xml);
        let mut reader = Reader::from_str(&s);
        loop {
            match reader.read_event() {
                Ok(Event::Empty(e)) | Ok(Event::Start(e))
                    if local_xml_name(e.name().as_ref()).eq_ignore_ascii_case(b"rootfile") =>
                {
                    for attr in e.attributes().flatten() {
                        if attr.key.as_ref().eq_ignore_ascii_case(b"full-path") {
                            if let Ok(v) = attr.unescape_value() {
                                opf_path = Some(percent_decode(v.trim()));
                                break;
                            }
                        }
                    }
                    if opf_path.is_some() {
                        break;
                    }
                }
                Ok(Event::Eof) | Err(_) => break,
                _ => {}
            }
        }
    }

    // Fallback: locate any .opf file in the archive
    if opf_path.is_none() {
        for name in zip.list_names() {
            if name.to_ascii_lowercase().ends_with(".opf") {
                opf_path = Some(name);
                break;
            }
        }
    }

    // 2. Parse OPF metadata + manifest + spine order + cover image
    if let Some(opf) = opf_path {
        let base_dir = opf
            .rsplit_once('/')
            .map(|(d, _)| d.to_string())
            .unwrap_or_default();
        if let Some(opf_bytes) = zip.read_member(
            &opf,
            MAX_ARCHIVE_XML_BYTES,
            MAX_ARCHIVE_TOTAL_XML_BYTES,
            total_bytes,
        ) {
            let s = String::from_utf8_lossy(&opf_bytes);
            let mut reader = Reader::from_str(&s);
            let mut manifest: HashMap<String, (String, String)> = HashMap::new();
            let mut spine_ids: Vec<String> = Vec::new();
            let mut cover_id: Option<String> = None;
            let mut cover_href_direct: Option<String> = None;
            let mut in_meta_tag = false;
            let mut is_desc_tag = false;

            let mut handle_item = |e: &quick_xml::events::BytesStart<'_>| {
                let (mut id, mut href, mut mt, mut props) =
                    (String::new(), String::new(), String::new(), String::new());
                for attr in e.attributes().flatten() {
                    if let Ok(v) = attr.unescape_value() {
                        match attr.key.as_ref() {
                            b"id" => id = v.into_owned(),
                            b"href" => href = v.into_owned(),
                            b"media-type" => mt = v.into_owned(),
                            b"properties" => props = v.into_owned(),
                            _ => {}
                        }
                    }
                }
                if props.split_whitespace().any(|p| p == "cover-image") && !href.is_empty() {
                    cover_href_direct = Some(href.clone());
                }
                if !id.is_empty() && !href.is_empty() {
                    manifest.insert(id, (href, mt));
                }
            };

            loop {
                match reader.read_event() {
                    Ok(Event::Start(e)) => {
                        let name = e.name();
                        let local = local_xml_name(name.as_ref());
                        if matches!(local, b"title" | b"creator" | b"subject" | b"description") {
                            in_meta_tag = true;
                            is_desc_tag = local == b"description";
                        } else if local.eq_ignore_ascii_case(b"item") {
                            handle_item(&e);
                        } else if local.eq_ignore_ascii_case(b"itemref") {
                            for attr in e.attributes().flatten() {
                                if attr.key.as_ref() == b"idref" {
                                    if let Ok(v) = attr.unescape_value() {
                                        spine_ids.push(v.into_owned());
                                    }
                                }
                            }
                        } else if local.eq_ignore_ascii_case(b"meta") {
                            let (mut mname, mut mcontent) = (String::new(), String::new());
                            for attr in e.attributes().flatten() {
                                if let Ok(v) = attr.unescape_value() {
                                    match attr.key.as_ref() {
                                        b"name" => mname = v.into_owned(),
                                        b"content" => mcontent = v.into_owned(),
                                        _ => {}
                                    }
                                }
                            }
                            if mname.eq_ignore_ascii_case("cover") && !mcontent.is_empty() {
                                cover_id = Some(mcontent);
                            }
                        }
                    }
                    Ok(Event::Empty(e)) => {
                        let name = e.name();
                        let local = local_xml_name(name.as_ref());
                        if local.eq_ignore_ascii_case(b"item") {
                            handle_item(&e);
                        } else if local.eq_ignore_ascii_case(b"itemref") {
                            for attr in e.attributes().flatten() {
                                if attr.key.as_ref() == b"idref" {
                                    if let Ok(v) = attr.unescape_value() {
                                        spine_ids.push(v.into_owned());
                                    }
                                }
                            }
                        } else if local.eq_ignore_ascii_case(b"meta") {
                            let (mut mname, mut mcontent) = (String::new(), String::new());
                            for attr in e.attributes().flatten() {
                                if let Ok(v) = attr.unescape_value() {
                                    match attr.key.as_ref() {
                                        b"name" => mname = v.into_owned(),
                                        b"content" => mcontent = v.into_owned(),
                                        _ => {}
                                    }
                                }
                            }
                            if mname.eq_ignore_ascii_case("cover") && !mcontent.is_empty() {
                                cover_id = Some(mcontent);
                            }
                        }
                    }
                    Ok(Event::End(_)) => {
                        in_meta_tag = false;
                        is_desc_tag = false;
                    }
                    Ok(Event::Text(e)) if in_meta_tag => {
                        if let Ok(txt) = e.unescape() {
                            let cleaned = if is_desc_tag {
                                strip_inline_html(&txt)
                            } else {
                                txt.trim().to_string()
                            };
                            if !cleaned.is_empty() {
                                info.metadata_lines.push(cleaned);
                            }
                        }
                    }
                    Ok(Event::Eof) | Err(_) => break,
                    _ => {}
                }
            }

            if let Some(href) = cover_href_direct {
                info.cover_path = Some(resolve_zip_rel_path(&base_dir, &href));
            } else if let Some(cid) = cover_id {
                if let Some((href, mt)) = manifest.get(&cid) {
                    if mt.starts_with("image/")
                        || matches!(
                            Path::new(href)
                                .extension()
                                .and_then(|e| e.to_str())
                                .map(str::to_ascii_lowercase)
                                .as_deref(),
                            Some("jpg" | "jpeg" | "png" | "webp" | "gif")
                        )
                    {
                        info.cover_path = Some(resolve_zip_rel_path(&base_dir, href));
                    }
                }
            }

            for idref in spine_ids {
                if let Some((href, mt)) = manifest.get(&idref) {
                    let low_href = href.to_ascii_lowercase();
                    if mt.contains("html")
                        || low_href.ends_with(".xhtml")
                        || low_href.ends_with(".html")
                        || low_href.ends_with(".htm")
                        || low_href.ends_with(".xml")
                    {
                        info.spine_files.push(resolve_zip_rel_path(&base_dir, href));
                    }
                }
            }
        }
    }

    // Fallback: if OPF spine was empty or chapters weren't listed, gather XHTML/HTML sorted by path
    if info.spine_files.is_empty() {
        let mut fallback: Vec<String> = zip
            .list_names()
            .into_iter()
            .filter(|n| {
                let low = n.to_ascii_lowercase();
                low.ends_with(".xhtml") || low.ends_with(".html") || low.ends_with(".htm")
            })
            .collect();
        fallback.sort();
        info.spine_files = fallback;
    }

    // Fallback cover search if OPF lacked explicit cover metadata
    if info.cover_path.is_none() {
        info.cover_path = zip.list_names().into_iter().find(|n| {
            let low = n.to_ascii_lowercase();
            let fname = low.rsplit('/').next().unwrap_or(&low);
            fname.contains("cover")
                && (low.ends_with(".jpg")
                    || low.ends_with(".jpeg")
                    || low.ends_with(".png")
                    || low.ends_with(".webp"))
        });
    }

    info
}

fn extract_epub_text(path: &Path) -> String {
    let Some(mut zip) = ResilientZip::open(path, MAX_ARCHIVE_TOTAL_XML_BYTES, |name| {
        let low = name.to_ascii_lowercase();
        low == "meta-inf/container.xml"
            || low.ends_with(".opf")
            || low.ends_with(".xhtml")
            || low.ends_with(".html")
            || low.ends_with(".htm")
            || low.ends_with(".xml")
    }) else {
        return String::new();
    };

    let mut out = String::new();
    let mut chars = 0usize;
    let mut total_bytes = 0u64;

    let pkg = parse_epub_package(&mut zip, &mut total_bytes);
    for meta in pkg.metadata_lines {
        if chars >= MAX_TEXT_CHARS {
            break;
        }
        push_break(&mut out, true);
        append_collapsed_text(&meta, &mut out, &mut chars, false);
    }

    let mut extracted_any_chapter = false;
    for chapter in &pkg.spine_files {
        if chars >= MAX_TEXT_CHARS {
            break;
        }
        if let Some(bytes) = zip.read_member(
            chapter,
            MAX_ARCHIVE_XML_BYTES,
            MAX_ARCHIVE_TOTAL_XML_BYTES,
            &mut total_bytes,
        ) {
            extracted_any_chapter = true;
            push_break(&mut out, true);
            append_structured_xml_text(&bytes, true, &mut out, &mut chars);
        }
    }

    // If spine entries were missing (e.g. truncated archive or broken href), sweep any readable HTML entries.
    if !extracted_any_chapter && chars < MAX_TEXT_CHARS {
        let mut htmls: Vec<String> = zip
            .list_names()
            .into_iter()
            .filter(|n| {
                let low = n.to_ascii_lowercase();
                low.ends_with(".xhtml") || low.ends_with(".html") || low.ends_with(".htm")
            })
            .collect();
        htmls.sort();
        for chapter in htmls {
            if chars >= MAX_TEXT_CHARS {
                break;
            }
            if let Some(bytes) = zip.read_member(
                &chapter,
                MAX_ARCHIVE_XML_BYTES,
                MAX_ARCHIVE_TOTAL_XML_BYTES,
                &mut total_bytes,
            ) {
                push_break(&mut out, true);
                append_structured_xml_text(&bytes, true, &mut out, &mut chars);
            }
        }
    }

    out.trim().to_string()
}

fn is_office_member_included(ext: &str, low: &str) -> bool {
    match ext {
        "docx" => {
            low == "word/document.xml"
                || (low.starts_with("word/header") && low.ends_with(".xml"))
                || (low.starts_with("word/footer") && low.ends_with(".xml"))
                || low == "word/footnotes.xml"
                || low == "word/endnotes.xml"
        }
        "pptx" => {
            (low.starts_with("ppt/slides/slide") && low.ends_with(".xml"))
                || (low.starts_with("ppt/notesslides/notesslide") && low.ends_with(".xml"))
        }
        "odt" | "ods" | "odp" | "odg" | "odf" => low == "meta.xml" || low == "content.xml",
        "xlsx" => {
            low == "xl/sharedstrings.xml"
                || (low.starts_with("xl/worksheets/sheet") && low.ends_with(".xml"))
        }
        _ => low.ends_with(".xml"),
    }
}

fn extract_archive_document_text(path: &Path, ext: &str) -> String {
    if ext == "epub" {
        return extract_epub_text(path);
    }

    let ext_owned = ext.to_string();
    let Some(mut zip) = ResilientZip::open(path, MAX_ARCHIVE_TOTAL_XML_BYTES, move |name| {
        is_office_member_included(&ext_owned, &name.to_ascii_lowercase())
    }) else {
        return String::new();
    };

    let mut member_names: Vec<String> = zip
        .list_names()
        .into_iter()
        .filter(|name| is_office_member_included(ext, &name.to_ascii_lowercase()))
        .collect();

    // Order slides/headers/sheets naturally (slide1, slide2, ..., slide10; meta.xml before content.xml)
    member_names.sort_by(|a, b| {
        let a_low = a.to_ascii_lowercase();
        let b_low = b.to_ascii_lowercase();
        let a_prio = if a_low == "word/document.xml"
            || a_low == "meta.xml"
            || a_low == "xl/sharedstrings.xml"
        {
            0
        } else if a_low.starts_with("ppt/slides/") {
            1
        } else {
            2
        };
        let b_prio = if b_low == "word/document.xml"
            || b_low == "meta.xml"
            || b_low == "xl/sharedstrings.xml"
        {
            0
        } else if b_low.starts_with("ppt/slides/") {
            1
        } else {
            2
        };
        a_prio
            .cmp(&b_prio)
            .then_with(|| extract_numeric_suffix(a).cmp(&extract_numeric_suffix(b)))
            .then_with(|| a.cmp(b))
    });

    let mut out = String::new();
    let mut chars = 0usize;
    let mut total_bytes = 0u64;
    for name in member_names {
        if chars >= MAX_TEXT_CHARS {
            break;
        }
        if let Some(bytes) = zip.read_member(
            &name,
            MAX_ARCHIVE_XML_BYTES,
            MAX_ARCHIVE_TOTAL_XML_BYTES,
            &mut total_bytes,
        ) {
            let low = name.to_ascii_lowercase();
            push_break(&mut out, true);
            if matches!(ext, "odt" | "ods" | "odp" | "odg" | "odf") && low == "meta.xml" {
                append_odf_meta_text(&bytes, &mut out, &mut chars);
            } else if ext == "xlsx" && low.starts_with("xl/worksheets/sheet") {
                append_xlsx_sheet_text(&bytes, &mut out, &mut chars);
            } else {
                append_structured_xml_text(&bytes, false, &mut out, &mut chars);
            }
        }
    }
    out.trim().to_string()
}

/// Extract PDF text in one Poppler pass. Page previews are rendered only
/// for image-only pages that need OCR or for pages returned by search.
pub fn extract_pdf_pages(
    path: &Path,
    _preview_root: &Path,
    max_pages: usize,
) -> Vec<(i64, String, String)> {
    let info = Command::new("pdfinfo")
        .arg(path)
        .stderr(Stdio::null())
        .output();
    let Ok(info) = info else {
        return Vec::new();
    };
    if !info.status.success() {
        return Vec::new();
    }
    let info_text = String::from_utf8_lossy(&info.stdout);
    let Some(page_count) = info_text.lines().find_map(|line| {
        line.strip_prefix("Pages:")
            .and_then(|v| v.trim().parse::<u32>().ok())
    }) else {
        return Vec::new();
    };
    if page_count == 0 {
        return Vec::new();
    }
    let page_limit = max_pages.clamp(1, 500) as u32;
    let pages_to_index = page_count.min(page_limit);
    let text_out = Command::new("pdftotext")
        .args(["-q", "-enc", "UTF-8", "-layout", "-f", "1", "-l"])
        .arg(pages_to_index.to_string())
        .arg(path)
        .arg("-")
        .stderr(Stdio::null())
        .output();
    let Ok(text_out) = text_out else {
        return Vec::new();
    };
    if !text_out.status.success() {
        return Vec::new();
    }
    let extracted = String::from_utf8_lossy(&text_out.stdout);
    let page_texts: Vec<&str> = extracted.split('\u{000c}').collect();
    let mut pages = Vec::with_capacity(pages_to_index as usize);
    for page in 1..=pages_to_index {
        let text = page_texts
            .get((page - 1) as usize)
            .copied()
            .unwrap_or("")
            .chars()
            .take(40_000)
            .collect::<String>();
        pages.push((i64::from(page), text, String::new()));
    }
    pages
}

/// Extract per-page native text & page count for `.scrvn`, `.xopp`, `.rnote`, and `.svgz`
/// notebooks via the native Odin `scrvn2write` binary.
pub fn extract_note_pages_with_bin(
    path: &Path,
    binary: &str,
    max_pages: usize,
) -> Vec<(i64, String, String)> {
    let info = note_command(binary)
        .arg("info")
        .arg(path)
        .stderr(Stdio::null())
        .output();
    let Ok(info) = info else {
        return Vec::new();
    };
    if !info.status.success() {
        return Vec::new();
    }
    let Ok(meta) = serde_json::from_slice::<serde_json::Value>(&info.stdout) else {
        return Vec::new();
    };
    let page_count = meta
        .get("pages")
        .and_then(serde_json::Value::as_u64)
        .unwrap_or(0) as u32;
    if page_count == 0 {
        return Vec::new();
    }

    let page_limit = max_pages.clamp(1, 500) as u32;
    let pages_to_index = page_count.min(page_limit);

    let extracted = note_command(binary)
        .arg("text")
        .arg(path)
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        .unwrap_or_default();

    let page_texts: Vec<&str> = extracted.split('\u{000c}').collect();
    let mut pages = Vec::with_capacity(pages_to_index as usize);
    for page in 1..=pages_to_index {
        let text = page_texts
            .get((page - 1) as usize)
            .copied()
            .unwrap_or("")
            .trim()
            .chars()
            .take(40_000)
            .collect::<String>();
        pages.push((i64::from(page), text, String::new()));
    }
    pages
}

#[allow(dead_code)]
pub fn extract_note_pages(
    path: &Path,
    _preview_root: &Path,
    max_pages: usize,
) -> Vec<(i64, String, String)> {
    extract_note_pages_with_bin(path, "scrvn2write", max_pages)
}

fn hash_file_prefix(path: &Path) -> Option<String> {
    let mut file = File::open(path).ok()?;
    let mut hasher = blake3::Hasher::new();
    let mut buffer = [0u8; 64 * 1024];
    loop {
        let count = file.read(&mut buffer).ok()?;
        if count == 0 {
            break;
        }
        hasher.update(&buffer[..count]);
    }
    Some(hasher.finalize().to_hex().to_string())
}

/// Render and cache one PDF page. The content digest is part of the cache key,
/// so replacing a PDF at the same path cannot return a stale preview.
pub fn render_pdf_page(path: &Path, page_no: i64, preview_root: &Path) -> Option<String> {
    if page_no < 1 || !path.is_file() {
        return None;
    }
    let digest = hash_file_prefix(path)?;
    let key = blake3::hash(path.to_string_lossy().as_bytes())
        .to_hex()
        .to_string();
    let dir = preview_root
        .join("pdf-pages")
        .join(format!("{key}-{}", &digest[..12]));
    std::fs::create_dir_all(&dir).ok()?;
    let output = dir.join(format!("page-{page_no}.png"));
    if output.is_file() {
        return Some(output.to_string_lossy().to_string());
    }
    let prefix = dir.join(format!("page-{page_no}"));
    let status = Command::new("pdftoppm")
        .args(["-f"])
        .arg(page_no.to_string())
        .args(["-l"])
        .arg(page_no.to_string())
        .args(["-singlefile", "-scale-to", "900", "-png"])
        .arg(path)
        .arg(&prefix)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()?;
    if status.success() && output.is_file() {
        Some(output.to_string_lossy().to_string())
    } else {
        None
    }
}

/// Render one page of a handwritten/canvas notebook to a temporary high-contrast
/// light-mode PNG (`--ocr`) for OCR extraction. Caller removes the file once OCR finishes.
pub fn render_note_page_for_ocr_temp(path: &Path, page_no: i64, binary: &str) -> Option<PathBuf> {
    if page_no < 1 || !path.is_file() {
        return None;
    }
    let seq = TEMP_OCR_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = std::env::temp_dir().join(format!(
        "dsearch-note-ocr-{}-{seq}-p{page_no}.png",
        std::process::id()
    ));
    let status = note_command(binary)
        .arg("render")
        .arg(path)
        .args(["-p", &page_no.to_string(), "-o"])
        .arg(&tmp)
        .args(["--scale-to", "1600", "--ocr"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()?;
    if status.success() && tmp.is_file() {
        Some(tmp)
    } else {
        let _ = std::fs::remove_file(&tmp);
        None
    }
}

/// Fast-path: `.scrvn` files are ZIP archives with `thumbnail.png` and `thumbnail_dark.png`
/// embedded at the archive root. Extract the matching theme thumbnail directly in <1ms.
fn extract_scrvn_embedded_thumbnail(
    path: &Path,
    preview_root: &Path,
    digest: &str,
) -> Option<String> {
    let ext = path.extension().and_then(|e| e.to_str())?;
    if !ext.eq_ignore_ascii_case("scrvn") {
        return None;
    }
    let prefer_dark = std::env::var_os("HOME")
        .map(PathBuf::from)
        .and_then(|h| std::fs::read_to_string(h.join(".config/theme/state/mode")).ok())
        .map(|m| m.trim().eq_ignore_ascii_case("dark"))
        .unwrap_or(true);
    let order: [&str; 2] = if prefer_dark {
        ["thumbnail_dark.png", "thumbnail.png"]
    } else {
        ["thumbnail.png", "thumbnail_dark.png"]
    };
    let key = blake3::hash(path.to_string_lossy().as_bytes())
        .to_hex()
        .to_string();
    let dir = preview_root
        .join("note-pages")
        .join(format!("{key}-{}", &digest[..12]));
    std::fs::create_dir_all(&dir).ok()?;
    let suffix = if prefer_dark {
        "thumb-dark.png"
    } else {
        "thumb-light.png"
    };
    let output = dir.join(suffix);
    if output.is_file() {
        return Some(output.to_string_lossy().to_string());
    }
    if let Some(mut zip) = ResilientZip::open(path, MAX_THUMBNAIL_BYTES, |name| {
        name.eq_ignore_ascii_case("thumbnail.png")
            || name.eq_ignore_ascii_case("thumbnail_dark.png")
    }) {
        let mut total = 0u64;
        for cand in order {
            if let Some(bytes) =
                zip.read_member(cand, MAX_THUMBNAIL_BYTES, MAX_THUMBNAIL_BYTES, &mut total)
            {
                if bytes.len() > 64 && std::fs::write(&output, &bytes).is_ok() {
                    return Some(output.to_string_lossy().to_string());
                }
            }
        }
    }
    // Scrivano .scrvn archives commonly compress root thumbnails with Zstd (ZIP method 93).
    // Use `bsdtar` (libarchive) when the deflate-only zip reader cannot decompress method 93.
    for cand in order {
        if let Ok(out) = Command::new("bsdtar")
            .args(["-xOf"])
            .arg(path)
            .arg(cand)
            .stderr(Stdio::null())
            .output()
        {
            if out.status.success()
                && out.stdout.len() > 64
                && (out.stdout.len() as u64) <= MAX_THUMBNAIL_BYTES
                && std::fs::write(&output, &out.stdout).is_ok()
            {
                return Some(output.to_string_lossy().to_string());
            }
        }
    }
    None
}

/// Render and cache a visual thumbnail PNG for one page of a `.scrvn`, `.xopp`, `.rnote`,
/// or `.svgz` notebook. Uses the embedded root thumbnail for `.scrvn` page 1, and falls
/// back to `scrvn2write render` for other pages and formats.
pub fn render_note_page_with_bin(
    path: &Path,
    page_no: i64,
    preview_root: &Path,
    binary: &str,
) -> Option<String> {
    if page_no < 1 || !path.is_file() {
        return None;
    }
    let digest = hash_file_prefix(path)?;
    if page_no == 1 {
        if let Some(embedded) = extract_scrvn_embedded_thumbnail(path, preview_root, &digest) {
            return Some(embedded);
        }
    }
    let key = blake3::hash(path.to_string_lossy().as_bytes())
        .to_hex()
        .to_string();
    let dir = preview_root
        .join("note-pages")
        .join(format!("{key}-{}", &digest[..12]));
    std::fs::create_dir_all(&dir).ok()?;
    let output = dir.join(format!("page-{page_no}.png"));
    if output.is_file() {
        return Some(output.to_string_lossy().to_string());
    }
    let status = note_command(binary)
        .arg("render")
        .arg(path)
        .args(["-p", &page_no.to_string(), "-o"])
        .arg(&output)
        .args(["--scale-to", "900"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .ok()?;
    if status.success() && output.is_file() {
        Some(output.to_string_lossy().to_string())
    } else {
        None
    }
}

#[allow(dead_code)]
pub fn render_note_page(path: &Path, page_no: i64, preview_root: &Path) -> Option<String> {
    render_note_page_with_bin(path, page_no, preview_root, "scrvn2write")
}

/// Extract and cache the cover image of an `.epub` book as a thumbnail preview.
pub fn render_epub_cover(path: &Path, preview_root: &Path) -> Option<String> {
    if !path.is_file() {
        return None;
    }
    let digest = hash_file_prefix(path)?;
    let key = blake3::hash(path.to_string_lossy().as_bytes())
        .to_hex()
        .to_string();
    let dir = preview_root.join("doc-previews");
    std::fs::create_dir_all(&dir).ok()?;
    let prefix = format!("{key}-{}", &digest[..12]);
    for ext in ["jpg", "jpeg", "png", "webp", "gif"] {
        let cached = dir.join(format!("{prefix}.{ext}"));
        if cached.is_file() {
            return Some(cached.to_string_lossy().to_string());
        }
    }

    let mut zip = ResilientZip::open(path, MAX_ARCHIVE_TOTAL_XML_BYTES, |name| {
        let low = name.to_ascii_lowercase();
        low == "meta-inf/container.xml"
            || low.ends_with(".opf")
            || low.ends_with(".jpg")
            || low.ends_with(".jpeg")
            || low.ends_with(".png")
            || low.ends_with(".webp")
            || low.ends_with(".gif")
    })?;

    let mut total = 0u64;
    let pkg = parse_epub_package(&mut zip, &mut total);
    let cover_rel = pkg.cover_path?;
    let mut img_total = 0u64;
    let bytes = zip.read_member(
        &cover_rel,
        MAX_THUMBNAIL_BYTES,
        MAX_THUMBNAIL_BYTES,
        &mut img_total,
    )?;
    if bytes.len() < 64 {
        return None;
    }
    let ext = Path::new(&cover_rel)
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .filter(|e| matches!(e.as_str(), "jpg" | "jpeg" | "png" | "webp" | "gif"))
        .unwrap_or_else(|| "jpg".into());
    let output = dir.join(format!("{prefix}.{ext}"));
    std::fs::write(&output, &bytes).ok()?;
    Some(output.to_string_lossy().to_string())
}

/// Extract and cache an embedded thumbnail from ODF/OOXML documents (`.odt`, `.odp`, `.ods`, `.docx`, `.pptx`, `.xlsx`).
pub fn render_office_thumbnail(path: &Path, preview_root: &Path) -> Option<String> {
    if !path.is_file() {
        return None;
    }
    let digest = hash_file_prefix(path)?;
    let key = blake3::hash(path.to_string_lossy().as_bytes())
        .to_hex()
        .to_string();
    let dir = preview_root.join("doc-previews");
    std::fs::create_dir_all(&dir).ok()?;
    let prefix = format!("{key}-{}", &digest[..12]);
    for ext in ["png", "jpeg", "jpg"] {
        let cached = dir.join(format!("{prefix}.{ext}"));
        if cached.is_file() {
            return Some(cached.to_string_lossy().to_string());
        }
    }

    const CANDIDATES: &[&str] = &[
        "Thumbnails/thumbnail.png",
        "docProps/thumbnail.png",
        "docProps/thumbnail.jpeg",
        "docProps/thumbnail.jpg",
        "thumbnail.png",
    ];
    let mut zip = ResilientZip::open(path, MAX_THUMBNAIL_BYTES, |name| {
        CANDIDATES.iter().any(|c| c.eq_ignore_ascii_case(name))
    })?;
    let mut total = 0u64;
    for cand in CANDIDATES {
        if let Some(bytes) =
            zip.read_member(cand, MAX_THUMBNAIL_BYTES, MAX_THUMBNAIL_BYTES, &mut total)
        {
            if bytes.len() > 64 {
                let ext = Path::new(cand)
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("png");
                let output = dir.join(format!("{prefix}.{ext}"));
                if std::fs::write(&output, &bytes).is_ok() {
                    return Some(output.to_string_lossy().to_string());
                }
            }
        }
    }
    None
}

/// Unified thumbnail dispatcher for search hits across PDFs, handwritten notes, EPUBs, and Office docs.
pub fn render_document_preview(
    path: &Path,
    page_no: Option<i64>,
    preview_root: &Path,
    note_binary: &str,
) -> Option<String> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    match ext.as_str() {
        "pdf" => render_pdf_page(path, page_no.unwrap_or(1), preview_root),
        "scrvn" | "xopp" | "rnote" | "svgz" => {
            render_note_page_with_bin(path, page_no.unwrap_or(1), preview_root, note_binary)
        }
        "epub" => render_epub_cover(path, preview_root),
        "docx" | "pptx" | "xlsx" | "odt" | "ods" | "odp" | "odg" | "odf" => {
            render_office_thumbnail(path, preview_root)
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    fn make_zip(path: &Path, entries: &[(&str, &[u8])]) {
        let file = File::create(path).unwrap();
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default();
        for (name, body) in entries {
            zip.start_file(*name, opts).unwrap();
            zip.write_all(body).unwrap();
        }
        zip.finish().unwrap();
    }

    #[test]
    fn extracts_epub_spine_xhtml_percent_encoded_and_strips_desc_html() {
        let tmp = std::env::temp_dir().join("dsearch_test_book.epub");
        let fake_png: Vec<u8> = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]
            .into_iter()
            .chain(std::iter::repeat_n(0u8, 128))
            .collect();
        make_zip(
            &tmp,
            &[
                (
                    "META-INF/container.xml",
                    br#"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#,
                ),
                (
                    "OEBPS/content.opf",
                    br#"<package><metadata><dc:title>Fluid Mechanics</dc:title><dc:creator>White</dc:creator>
                       <dc:description>&lt;p&gt;&lt;b&gt;Classic textbook&lt;/b&gt; on flows.&lt;/p&gt;</dc:description>
                       <meta name="cover" content="cov"/></metadata>
                       <manifest>
                         <item id="cov" href="Images/my%20cover.png" media-type="image/png" properties="cover-image"/>
                         <item id="c1" href="Text/Chapter%201.xhtml" media-type="application/xhtml+xml"/>
                       </manifest>
                       <spine><itemref idref="c1"/></spine></package>"#,
                ),
                (
                    "OEBPS/Text/Chapter 1.xhtml",
                    br#"<html><head><style>.hide{display:none}</style></head><body><h1>Bernoulli</h1><p>Conservation of energy along a streamline.</p></body></html>"#,
                ),
                ("OEBPS/Images/my cover.png", &fake_png),
            ],
        );
        let text = extract_archive_document_text(&tmp, "epub");
        assert!(text.contains("Fluid Mechanics"));
        assert!(text.contains("Classic textbook on flows."));
        assert!(!text.contains("<p>"));
        assert!(text.contains("Bernoulli"));
        assert!(text.contains("Conservation of energy along a streamline."));
        assert!(!text.contains("display:none"));

        let prev_dir = std::env::temp_dir().join("dsearch_epub_cov_test");
        let _ = std::fs::remove_dir_all(&prev_dir);
        let cover = render_epub_cover(&tmp, &prev_dir);
        assert!(cover.as_deref().is_some_and(|p| Path::new(p).is_file()));
        let _ = std::fs::remove_dir_all(&prev_dir);
        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn extracts_truncated_epub_without_eocd() {
        let tmp = std::env::temp_dir().join("dsearch_test_truncated.epub");
        let file = File::create(&tmp).unwrap();
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default();
        for (name, body) in [
            (
                "META-INF/container.xml",
                &br#"<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>"#[..],
            ),
            (
                "OEBPS/content.opf",
                &br#"<package><metadata><dc:title>Partial Book</dc:title></metadata>
                   <manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
                   <spine><itemref idref="c1"/></spine></package>"#[..],
            ),
            (
                "OEBPS/ch1.xhtml",
                &br#"<html><body><p>Recovered chapter from truncated zip archive.</p></body></html>"#[..],
            ),
        ] {
            zip.start_file(name, opts).unwrap();
            zip.write_all(body).unwrap();
        }
        let stored =
            SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
        zip.start_file("OEBPS/trailing.bin", stored).unwrap();
        zip.write_all(&[0xAAu8; 2048]).unwrap();
        zip.finish().unwrap();

        // Truncate off the end-of-central-directory and the tail of trailing.bin
        let raw = std::fs::read(&tmp).unwrap();
        std::fs::write(&tmp, &raw[..raw.len() - 512]).unwrap();

        let text = extract_archive_document_text(&tmp, "epub");
        let _ = std::fs::remove_file(&tmp);
        assert!(text.contains("Partial Book"), "got: {text}");
        assert!(
            text.contains("Recovered chapter from truncated zip archive."),
            "got: {text}"
        );
    }

    #[test]
    fn extracts_docx_odf_pptx_and_xlsx_without_splitting_words_or_index_noise() {
        let tmp_docx = std::env::temp_dir().join("dsearch_test.docx");
        make_zip(
            &tmp_docx,
            &[
                ("word/styles.xml", b"<w:styles><w:name>NOISE_STYLE</w:name></w:styles>"),
                (
                    "word/document.xml",
                    b"<w:document><w:body><w:p><w:r><w:t xml:space=\"preserve\">Hello </w:t></w:r><w:r><w:t>Thermo</w:t></w:r><w:r><w:t>dynamics</w:t></w:r></w:p></w:body></w:document>",
                ),
            ],
        );
        let docx_txt = extract_archive_document_text(&tmp_docx, "docx");
        let _ = std::fs::remove_file(&tmp_docx);
        assert!(docx_txt.contains("Hello Thermodynamics"), "got: {docx_txt}");
        assert!(!docx_txt.contains("NOISE_STYLE"));

        let tmp_odp = std::env::temp_dir().join("dsearch_test.odp");
        make_zip(
            &tmp_odp,
            &[
                (
                    "meta.xml",
                    b"<office:meta><meta:generator>LibreOffice/24</meta:generator><dc:title>Lecture 4</dc:title></office:meta>",
                ),
                ("content.xml", b"<office:body><text:p>Control volumes</text:p></office:body>"),
            ],
        );
        let odp_txt = extract_archive_document_text(&tmp_odp, "odp");
        let _ = std::fs::remove_file(&tmp_odp);
        assert!(odp_txt.contains("Lecture 4") && odp_txt.contains("Control volumes"));
        assert!(!odp_txt.contains("LibreOffice/24"), "got: {odp_txt}");

        let tmp_pptx = std::env::temp_dir().join("dsearch_test.pptx");
        make_zip(
            &tmp_pptx,
            &[
                (
                    "ppt/slides/slide2.xml",
                    b"<p:sld><a:p><a:t>Second Slide</a:t></a:p></p:sld>",
                ),
                (
                    "ppt/slides/slide1.xml",
                    b"<p:sld><a:p><a:t>First Slide</a:t></a:p></p:sld>",
                ),
            ],
        );
        let pptx_txt = extract_archive_document_text(&tmp_pptx, "pptx");
        let _ = std::fs::remove_file(&tmp_pptx);
        let p1 = pptx_txt.find("First Slide").unwrap();
        let p2 = pptx_txt.find("Second Slide").unwrap();
        assert!(p1 < p2);

        let tmp_xlsx = std::env::temp_dir().join("dsearch_test.xlsx");
        make_zip(
            &tmp_xlsx,
            &[
                ("xl/sharedStrings.xml", b"<sst><si><t>Entropy</t></si><si><t>Enthalpy</t></si></sst>"),
                (
                    "xl/worksheets/sheet1.xml",
                    b"<worksheet><sheetData><row><c t=\"s\"><v>998877</v></c><c t=\"inlineStr\"><is><t>Carnot</t></is></c></row></sheetData></worksheet>",
                ),
            ],
        );
        let xlsx_txt = extract_archive_document_text(&tmp_xlsx, "xlsx");
        let _ = std::fs::remove_file(&tmp_xlsx);
        assert!(
            xlsx_txt.contains("Entropy") && xlsx_txt.contains("Carnot"),
            "got: {xlsx_txt}"
        );
        assert!(
            !xlsx_txt.contains("998877"),
            "shared-string index leaked: {xlsx_txt}"
        );
    }

    #[test]
    fn extracts_scrvn_embedded_root_thumbnail_without_spawning_renderer() {
        let tmp_scrvn = std::env::temp_dir().join("dsearch_test_note.scrvn");
        let fake_png: Vec<u8> = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]
            .into_iter()
            .chain(std::iter::repeat_n(0x42u8, 128))
            .collect();
        make_zip(
            &tmp_scrvn,
            &[
                ("documentinfo", b"dummy"),
                ("thumbnail.png", &fake_png),
                ("thumbnail_dark.png", &fake_png),
            ],
        );
        let prev_dir = std::env::temp_dir().join("dsearch_scrvn_thumb_test");
        let _ = std::fs::remove_dir_all(&prev_dir);
        let thumb = render_note_page_with_bin(&tmp_scrvn, 1, &prev_dir, "/nonexistent/scrvn2write");
        assert!(
            thumb.as_deref().is_some_and(|p| Path::new(p).is_file()),
            "expected embedded scrvn thumbnail even without renderer binary"
        );
        let _ = std::fs::remove_dir_all(&prev_dir);
        let _ = std::fs::remove_file(&tmp_scrvn);
    }
}
