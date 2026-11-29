use crate::config::AppConfig;
use serde_json::Value;

fn escape_html(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

fn source_file_url(path: &str, page: Option<u64>) -> String {
    let mut url = String::from("file://");
    for byte in path.bytes() {
        if byte.is_ascii_alphanumeric() || b"/-._~".contains(&byte) {
            url.push(byte as char);
        } else {
            url.push_str(&format!("%{byte:02X}"));
        }
    }
    if let Some(page) = page {
        url.push_str(&format!("#page={page}"));
    }
    url
}

fn render_inline_markdown(value: &str) -> String {
    let parts: Vec<&str> = value.split("**").collect();
    let mut rendered = String::new();
    let mut bold = false;
    for (index, part) in parts.iter().enumerate() {
        rendered.push_str(&escape_html(part));
        if index + 1 < parts.len() {
            rendered.push_str(if bold { "</strong>" } else { "<strong>" });
            bold = !bold;
        }
    }
    rendered
}

fn render_markdown(value: &str) -> String {
    let mut html = String::new();
    let mut paragraph = Vec::new();
    let mut in_list = false;
    let mut in_code = false;
    let close_paragraph = |html: &mut String, paragraph: &mut Vec<String>| {
        if !paragraph.is_empty() {
            html.push_str("<p>");
            html.push_str(&paragraph.join(" "));
            html.push_str("</p>");
            paragraph.clear();
        }
    };
    for line in value.lines() {
        let trimmed = line.trim();
        if line.as_bytes().starts_with(&[96, 96, 96]) {
            close_paragraph(&mut html, &mut paragraph);
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
            if in_code {
                html.push_str("</code></pre>");
            } else {
                html.push_str("<pre><code>");
            }
            in_code = !in_code;
            continue;
        }
        if in_code {
            html.push_str(&escape_html(line));
            html.push('\n');
            continue;
        }
        if trimmed.is_empty() {
            close_paragraph(&mut html, &mut paragraph);
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
        } else if let Some(heading) = trimmed.strip_prefix("### ") {
            close_paragraph(&mut html, &mut paragraph);
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
            html.push_str(&format!("<h3>{}</h3>", render_inline_markdown(heading)));
        } else if let Some(heading) = trimmed.strip_prefix("## ") {
            close_paragraph(&mut html, &mut paragraph);
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
            html.push_str(&format!("<h2>{}</h2>", render_inline_markdown(heading)));
        } else if let Some(heading) = trimmed.strip_prefix("# ") {
            close_paragraph(&mut html, &mut paragraph);
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
            html.push_str(&format!("<h2>{}</h2>", render_inline_markdown(heading)));
        } else if let Some(item) = trimmed
            .strip_prefix("- ")
            .or_else(|| trimmed.strip_prefix("* "))
        {
            close_paragraph(&mut html, &mut paragraph);
            if !in_list {
                html.push_str("<ul>");
                in_list = true;
            }
            html.push_str(&format!("<li>{}</li>", render_inline_markdown(item)));
        } else {
            if in_list {
                html.push_str("</ul>");
                in_list = false;
            }
            paragraph.push(render_inline_markdown(trimmed));
        }
    }
    close_paragraph(&mut html, &mut paragraph);
    if in_list {
        html.push_str("</ul>");
    }
    if in_code {
        html.push_str("</code></pre>");
    }
    html
}

pub(super) fn write_answer_html(
    cfg: &AppConfig,
    query: &str,
    answer: &str,
    model: &str,
    sources: &[Value],
) -> std::io::Result<String> {
    let mut source_html = String::new();
    for source in sources {
        let id = source.get("id").and_then(Value::as_u64).unwrap_or(0);
        let path = source.get("path").and_then(Value::as_str).unwrap_or("");
        let name = source.get("name").and_then(Value::as_str).unwrap_or(path);
        let page = source.get("page").and_then(Value::as_u64);
        let line = source.get("line").and_then(Value::as_u64);
        let source_url = source
            .get("url")
            .and_then(Value::as_str)
            .filter(|url| !url.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| source_file_url(path, page));
        let snippet = source.get("snippet").and_then(Value::as_str).unwrap_or("");
        let location = page
            .map(|n| format!("Page {n}"))
            .or_else(|| line.map(|n| format!("Line {n}")))
            .unwrap_or_else(|| "Indexed passage".to_string());
        source_html.push_str(&format!(
            "<article class=\"source\" id=\"source-{id}\"><div class=\"source-head\"><a href=\"{}\">{}</a><span>{}</span></div><p>{}</p><pre>{}</pre></article>",
            escape_html(&source_url),
            escape_html(name),
            escape_html(&location),
            escape_html(path),
            escape_html(snippet)
        ));
    }
    let html = format!(
        r#"<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>{} · dsearch Answer</title>
<style>
:root {{ color-scheme:dark; --bg:#101113; --panel:#191b1f; --text:#e8e8e8; --muted:#a0a5ad; --accent:#a8c7fa; --line:#30343b; }}
* {{ box-sizing:border-box; }} body {{ margin:0; background:var(--bg); color:var(--text); font:16px/1.72 Inter,system-ui,sans-serif; }}
main {{ width:min(900px,calc(100% - 36px)); margin:48px auto 80px; }} header {{ border-bottom:1px solid var(--line); padding-bottom:22px; margin-bottom:28px; }}
.eyebrow {{ color:var(--accent); text-transform:uppercase; letter-spacing:.12em; font-size:12px; font-weight:700; }}
h1 {{ font-size:clamp(25px,4vw,38px); line-height:1.2; margin:10px 0; }} .meta {{ color:var(--muted); font-size:13px; }}
.answer {{ background:var(--panel); border:1px solid var(--line); border-radius:14px; padding:clamp(20px,4vw,36px); overflow-wrap:anywhere; }}
.answer p {{ margin:0 0 16px; }} .answer p:last-child {{ margin-bottom:0; }} .answer h2,.answer h3 {{ line-height:1.3; margin:26px 0 12px; }}
.answer ul {{ padding-left:24px; }} .answer li {{ margin:6px 0; }} .answer pre {{ overflow:auto; padding:16px; background:#0b0c0e; border-radius:8px; white-space:pre-wrap; }}
.sources {{ margin-top:38px; }} .source {{ background:var(--panel); border:1px solid var(--line); border-radius:10px; padding:16px 18px; margin:12px 0; }}
.source-head {{ display:flex; flex-wrap:wrap; gap:12px; justify-content:space-between; }} a {{ color:var(--accent); text-decoration:none; }} a:hover {{ text-decoration:underline; }}
.source-head span {{ color:var(--muted); font-size:13px; }} .source p {{ color:var(--muted); font-size:12px; overflow-wrap:anywhere; }}
.source pre {{ white-space:pre-wrap; overflow-wrap:anywhere; font:13px/1.6 ui-monospace,monospace; }}
footer {{ color:var(--muted); font-size:12px; margin-top:32px; }}
</style></head><body><main>
<header><div class="eyebrow">dsearch · Local RAG</div><h1>{}</h1><div class="meta">Generated locally with {} · Based on {} retrieved source passages</div></header>
<section class="answer">{}</section><section class="sources"><h2>Sources</h2>{}</section>
<footer>This answer was generated from the indexed local passages listed above. Verify important details against the original documents.</footer>
</main></body></html>"#,
        escape_html(query),
        escape_html(query),
        escape_html(model),
        sources.len(),
        render_markdown(answer),
        source_html
    );
    let directory = cfg.state_dir.join("answers");
    std::fs::create_dir_all(&directory)?;
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let digest = blake3::hash(query.as_bytes()).to_hex();
    let path = directory.join(format!("answer-{stamp}-{}.html", &digest[..10]));
    std::fs::write(&path, html)?;
    Ok(path.to_string_lossy().into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn html_escaping_prevents_markup_injection() {
        assert_eq!(
            escape_html("<script a=\"x\">"),
            "&lt;script a=&quot;x&quot;&gt;"
        );
    }

    #[test]
    fn source_links_preserve_pdf_page_and_escape_spaces() {
        assert_eq!(
            source_file_url("/home/test/My Notes/lecture.pdf", Some(14)),
            "file:///home/test/My%20Notes/lecture.pdf#page=14"
        );
    }
}
