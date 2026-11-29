use super::super::http;
use super::super::rules;
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::application::resources::emit_daemon_event;
use crate::config::AppConfig;
use glob::Pattern;
use serde_json::{json, Value};
use tiny_http::Request;
use url::Url;

pub(super) fn get_rules(request: Request, cfg: &AppConfig) {
    http::json(
        request,
        200,
        json!({
            "rules": cfg.settings.web,
            "protected_domains": rules::BUILTIN_EXCLUDED_DOMAINS,
            "protected_patterns": rules::BUILTIN_EXCLUDED_PATTERNS
        }),
    );
}

pub(super) fn test_rule(mut request: Request, cfg: &AppConfig) {
    let body = match http::read_body(&mut request) {
        Ok(v) => v,
        Err(e) => {
            http::json(request, 400, json!({"error": e.to_string()}));
            return;
        }
    };
    let input: Value = serde_json::from_str(&body).unwrap_or_else(|_| json!({}));
    let raw = input.get("url").and_then(Value::as_str).unwrap_or("");
    match rules::web_rule_decision(&cfg.settings.web, raw) {
        Ok(normalized) => http::json(
            request,
            200,
            json!({"allowed": true, "normalized_url": normalized}),
        ),
        Err(reason) => http::json(request, 200, json!({"allowed": false, "reason": reason})),
    }
}

pub(super) fn ignore_domain(mut request: Request, cfg: &AppConfig) {
    let body = match http::read_body(&mut request) {
        Ok(v) => v,
        Err(e) => {
            http::json(request, 400, json!({"error": e.to_string()}));
            return;
        }
    };
    let input: Value = serde_json::from_str(&body).unwrap_or_else(|_| json!({}));
    let raw = input.get("url").and_then(Value::as_str).unwrap_or("");
    let host = match Url::parse(raw)
        .ok()
        .filter(|v| matches!(v.scheme(), "http" | "https"))
        .and_then(|v| v.host_str().map(str::to_ascii_lowercase))
    {
        Some(v) => v,
        None => {
            http::json(
                request,
                400,
                json!({"error": "valid HTTP or HTTPS URL required"}),
            );
            return;
        }
    };
    let mut settings = cfg.settings.clone();
    if !settings
        .web
        .exclude_domains
        .iter()
        .any(|v| rules::normalized_domain(v).as_deref() == Some(host.as_str()))
    {
        settings.web.exclude_domains.push(host.clone());
    }
    match cfg.write_settings(&settings) {
        Ok(()) => http::json(request, 200, json!({"status": "ignored", "domain": host})),
        Err(e) => http::json(request, 500, json!({"error": e})),
    }
}

pub(super) fn put_rules(mut request: Request, cfg: &AppConfig) {
    let body = match http::read_body(&mut request) {
        Ok(v) => v,
        Err(e) => {
            http::json(request, 400, json!({"error": e.to_string()}));
            return;
        }
    };
    let input: Value = match serde_json::from_str(&body) {
        Ok(v) => v,
        Err(e) => {
            http::json(request, 400, json!({"error": e.to_string()}));
            return;
        }
    };
    let mut settings = cfg.settings.clone();
    let web = &mut settings.web;
    if let Some(values) = input.get("allow_domains").and_then(Value::as_array) {
        let mut out = Vec::new();
        for item in values {
            let raw = item.as_str().unwrap_or("");
            let Some(value) = rules::normalized_domain(raw) else {
                http::json(
                    request,
                    400,
                    json!({"error": format!("invalid allowed domain: {raw}")}),
                );
                return;
            };
            if !out.contains(&value) {
                out.push(value);
            }
        }
        web.allow_domains = out;
    }
    if let Some(values) = input.get("exclude_domains").and_then(Value::as_array) {
        let mut out = Vec::new();
        for item in values {
            let raw = item.as_str().unwrap_or("");
            let Some(value) = rules::normalized_domain(raw) else {
                http::json(
                    request,
                    400,
                    json!({"error": format!("invalid excluded domain: {raw}")}),
                );
                return;
            };
            if !out.contains(&value) {
                out.push(value);
            }
        }
        web.exclude_domains = out;
    }
    if let Some(values) = input.get("exclude_patterns").and_then(Value::as_array) {
        let mut out = Vec::new();
        for item in values {
            let raw = item.as_str().unwrap_or("").trim();
            if raw.is_empty() {
                continue;
            }
            if Pattern::new(raw).is_err() {
                http::json(
                    request,
                    400,
                    json!({"error": format!("invalid glob pattern: {raw}")}),
                );
                return;
            }
            out.push(raw.to_string());
        }
        web.exclude_patterns = out;
    }
    if let Some(v) = input.get("minimum_text_length").and_then(Value::as_u64) {
        web.minimum_text_length = (v as usize).clamp(100, 100_000);
    }
    if let Some(v) = input.get("minimum_paragraphs").and_then(Value::as_u64) {
        web.minimum_paragraphs = (v as usize).clamp(1, 500);
    }
    if let Some(v) = input.get("max_page_size_mb").and_then(Value::as_u64) {
        web.max_page_size_mb = (v as usize).clamp(1, 100);
    }
    match cfg.write_settings(&settings) {
        Ok(()) => http::json(
            request,
            200,
            json!({"status": "updated", "rules": settings.web}),
        ),
        Err(e) => http::json(request, 500, json!({"error": e})),
    }
}

pub(super) fn list_history(request: Request, store: &KnowledgeStore, url: &str) {
    let limit = http::query_parameter(url, "limit")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(100)
        .clamp(1, 500);
    match store.list_visits(limit) {
        Ok(visits) => http::json(request, 200, json!({"visits": visits})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn get_web_page(request: Request, cfg: &AppConfig, store: &KnowledgeStore, id: &str) {
    match id.parse::<i64>() {
        Ok(id) => match store.get_web_page(id) {
            Ok(Some(page)) => {
                if cfg.settings.web.track_visits {
                    let _ = store.record_visit(&page.canonical_url);
                }
                http::json(request, 200, json!({"page": page}));
            }
            Ok(None) => http::json(request, 404, json!({"error": "saved page not found"})),
            Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
        },
        Err(_) => http::json(request, 400, json!({"error": "invalid saved page id"})),
    }
}

pub(super) fn save_web_page(mut request: Request, cfg: &AppConfig, store: &KnowledgeStore) {
    let body = match http::read_body(&mut request) {
        Ok(body) => body,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let input: Value = match serde_json::from_str(&body) {
        Ok(input) => input,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let url = input.get("url").and_then(Value::as_str).unwrap_or("");
    let title = input.get("title").and_then(Value::as_str).unwrap_or("");
    let content = input.get("content").and_then(Value::as_str).unwrap_or("");
    let canonical_raw = input
        .get("canonical_url")
        .and_then(Value::as_str)
        .filter(|v| !v.trim().is_empty())
        .unwrap_or(url);
    let manual = input
        .get("manual")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !cfg.settings.web.enabled || (!cfg.settings.web.auto_index && !manual) {
        http::json(
            request,
            403,
            json!({"error": "web indexing is disabled in dsearch configuration"}),
        );
        return;
    }
    if url.is_empty() || title.trim().is_empty() || content.trim().is_empty() {
        http::json(
            request,
            400,
            json!({"error": "url, title and readable content are required"}),
        );
        return;
    }
    let normalized_url = match rules::normalize_http_url(url) {
        Ok(v) => v,
        Err(e) => {
            http::json(request, 400, json!({"error": e}));
            return;
        }
    };
    let canonical = match rules::normalize_http_url(canonical_raw) {
        Ok(v) => v,
        Err(e) => {
            http::json(
                request,
                400,
                json!({"error": format!("invalid canonical URL: {e}")}),
            );
            return;
        }
    };
    if let Err(reason) = rules::web_rule_decision(&cfg.settings.web, &normalized_url)
        .and_then(|_| rules::web_rule_decision(&cfg.settings.web, &canonical))
    {
        http::json(
            request,
            403,
            json!({"error": format!("page blocked by web capture rules: {reason}")}),
        );
        return;
    }
    let max_bytes = cfg
        .settings
        .web
        .max_page_size_mb
        .saturating_mul(1024 * 1024);
    let text_length = content.chars().count();
    let paragraphs = input
        .get("paragraph_count")
        .and_then(Value::as_u64)
        .unwrap_or(0) as usize;
    if content.len() > max_bytes
        || (!manual
            && (text_length < cfg.settings.web.minimum_text_length
                || paragraphs < cfg.settings.web.minimum_paragraphs))
    {
        http::json(
            request,
            422,
            json!({
                "error": "page did not meet dsearch's readable-content qualification limits",
                "text_length": text_length,
                "paragraphs": paragraphs
            }),
        );
        return;
    }
    let hash = blake3::hash(content.as_bytes()).to_hex().to_string();
    match store.save_web_page(
        &normalized_url,
        &canonical,
        title,
        content,
        input.get("author").and_then(Value::as_str),
        input.get("published_at").and_then(Value::as_str),
        input.get("site_name").and_then(Value::as_str),
        &hash,
        cfg.settings.web.version_pages,
    ) {
        Ok(id) => {
            if cfg.settings.web.track_visits {
                let _ = store.record_visit(&canonical);
            }
            emit_daemon_event(
                &cfg.state_dir,
                "browser_capture",
                "Browser page indexed",
                title,
                "low",
            );
            http::json(
                request,
                201,
                json!({"status": "saved", "id": id, "canonical_url": canonical, "content_hash": hash}),
            );
        }
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn capture_conversation(mut request: Request, cfg: &AppConfig, store: &KnowledgeStore) {
    let body = match http::read_body(&mut request) {
        Ok(body) => body,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let input: Value = match serde_json::from_str(&body) {
        Ok(input) => input,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let source_key = input
        .get("source_key")
        .and_then(Value::as_str)
        .unwrap_or("");
    let title = input
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("Captured conversation");
    let messages: Vec<(String, String, Option<String>)> = input
        .get("messages")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|message| {
            let role = message.get("role")?.as_str()?.to_string();
            let content = message.get("content")?.as_str()?.to_string();
            let model = message
                .get("model")
                .and_then(Value::as_str)
                .map(str::to_owned);
            Some((role, content, model))
        })
        .collect();
    if !cfg.settings.conversations.enabled || !cfg.settings.conversations.capture_ai_chats {
        http::json(
            request,
            403,
            json!({"error": "AI conversation capture is disabled in dsearch configuration"}),
        );
        return;
    }
    let host = source_key
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(source_key)
        .split('/')
        .next()
        .unwrap_or("")
        .split(':')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase();
    if cfg.settings.web.exclude_domains.iter().any(|domain| {
        host == domain.to_ascii_lowercase()
            || host.ends_with(&format!(".{}", domain.to_ascii_lowercase()))
    }) {
        http::json(
            request,
            403,
            json!({"error": "this domain is excluded by dsearch configuration"}),
        );
        return;
    }
    match store.capture_conversation(source_key, title, &messages) {
        Ok(id) => {
            emit_daemon_event(
                &cfg.state_dir,
                "browser_capture",
                "AI conversation captured",
                title,
                "low",
            );
            http::json(
                request,
                200,
                json!({"status": "captured", "conversation_id": id, "message_count": messages.len()}),
            )
        }
        Err(error) => http::json(request, 400, json!({"error": error.to_string()})),
    }
}
