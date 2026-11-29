use super::super::http;
use crate::adapters::calendar::evolution_db::EvolutionDbStore;
use crate::adapters::calendar::ics_files::IcsFilesStore;
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::adapters::wayland::hyprland::HyprlandDesktop;
use crate::application::calendar_service::CalendarService;
use crate::application::query_service::{unified_search, UnifiedSearchHit};
use crate::application::resources::read_daemon_events;
use crate::cli::{answer_cmd, status_cmd};
use crate::config::AppConfig;
use crate::domain::search::filters::ParsedQuery;
use serde_json::{json, Value};
use std::fs;
use std::process::Command;
use std::thread;
use tiny_http::Request;

pub(super) fn health(request: Request, cfg: &AppConfig) {
    http::json(
        request,
        200,
        json!({"status": "ok", "model": cfg.settings.answer.model}),
    );
}

pub(super) fn status(request: Request, cfg: &AppConfig) {
    match status_cmd::collect_status(cfg) {
        Ok(report) => http::json(request, 200, report),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn pause(mut request: Request, cfg: &AppConfig) {
    let body = http::read_body(&mut request).unwrap_or_default();
    let input: Value = serde_json::from_str(&body).unwrap_or_else(|_| json!({}));
    let pause_file = cfg.state_dir.join("ml.paused");
    let currently_paused = pause_file.exists();
    let next_paused = input
        .get("paused")
        .and_then(Value::as_bool)
        .unwrap_or(!currently_paused);

    let _ = fs::create_dir_all(&cfg.state_dir);
    let io_result = if next_paused {
        fs::write(&pause_file, "1\n")
    } else if pause_file.exists() {
        fs::remove_file(&pause_file)
    } else {
        Ok(())
    };
    if let Err(error) = io_result {
        http::json(request, 500, json!({"error": error.to_string()}));
        return;
    }
    match status_cmd::collect_status(cfg) {
        Ok(report) => http::json(request, 200, report),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn calendar(request: Request, cfg: &AppConfig, url: &str) {
    let from = http::query_parameter(url, "from").filter(|v| !v.trim().is_empty());
    let days = http::query_parameter(url, "days")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(60)
        .clamp(1, 366);
    let ics_store = IcsFilesStore::new(cfg.ics_globs.clone());
    let evo_store = EvolutionDbStore::new(cfg.evolution_db_globs.clone());
    let desktop = HyprlandDesktop;
    let service = CalendarService::new(
        vec![&ics_store, &evo_store],
        &desktop,
        cfg.default_event_duration_mins,
    );
    match service.list_upcoming(from.as_deref(), days) {
        Ok(events) => http::json(request, 200, json!({"events": events})),
        Err(error) => http::json(request, 400, json!({"error": error.to_string()})),
    }
}

pub(super) fn events(request: Request, cfg: &AppConfig, url: &str) {
    let since = http::query_parameter(url, "since")
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let list = read_daemon_events(&cfg.state_dir, since);
    http::json(request, 200, json!({"events": list}));
}

pub(super) fn models(request: Request, cfg: &AppConfig) {
    let endpoint = cfg.settings.answer.endpoint.trim_end_matches('/');
    let output = Command::new("curl")
        .args([
            "--silent",
            "--show-error",
            "--fail",
            "--connect-timeout",
            "2",
            "--max-time",
            "5",
            &format!("{endpoint}/api/tags"),
        ])
        .output();
    match output {
        Ok(output) if output.status.success() => {
            match serde_json::from_slice::<Value>(&output.stdout) {
                Ok(value) => {
                    let models = value
                        .get("models")
                        .and_then(Value::as_array)
                        .cloned()
                        .unwrap_or_default();
                    http::json(
                        request,
                        200,
                        json!({"models": models, "selected": cfg.settings.answer.model}),
                    );
                }
                Err(error) => http::json(
                    request,
                    502,
                    json!({"error": format!("Ollama returned invalid model data: {error}")}),
                ),
            }
        }
        Ok(output) => http::json(
            request,
            502,
            json!({
                "error": String::from_utf8_lossy(&output.stderr).trim().to_string(),
                "selected": cfg.settings.answer.model
            }),
        ),
        Err(error) => http::json(
            request,
            502,
            json!({"error": format!("could not query Ollama models: {error}")}),
        ),
    }
}

pub(super) fn get_settings(request: Request) {
    match http::run_cli(&["config", "show"]) {
        Ok(output) if output.status.success() => {
            let value: Value = serde_json::from_slice(&output.stdout)
                .unwrap_or_else(|_| json!({"error": "invalid config response"}));
            http::json(request, 200, value);
        }
        Ok(output) => http::json(
            request,
            500,
            json!({"error": String::from_utf8_lossy(&output.stderr)}),
        ),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn set_setting(mut request: Request) {
    let body = match http::read_body(&mut request) {
        Ok(body) => body,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let input: Value = serde_json::from_str(&body).unwrap_or_else(|_| json!({}));
    let key = input.get("key").and_then(Value::as_str).unwrap_or("");
    let value = input
        .get("value")
        .map(|v| match v {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        })
        .unwrap_or_default();
    if key.is_empty() {
        http::json(request, 400, json!({"error": "setting key is required"}));
        return;
    }
    match http::run_cli(&["config", "set", key, &value]) {
        Ok(output) if output.status.success() => {
            let response: Value = serde_json::from_slice(&output.stdout)
                .unwrap_or_else(|_| json!({"status": "updated"}));
            http::json(request, 200, response);
        }
        Ok(output) => http::json(
            request,
            400,
            json!({"error": String::from_utf8_lossy(&output.stderr)}),
        ),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn search(request: Request, cfg: &AppConfig, url: &str) {
    let query = http::query_parameter(url, "q").unwrap_or_default();
    let limit = http::query_parameter(url, "limit")
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(30)
        .clamp(1, 100);
    let explain = http::query_parameter(url, "explain")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);
    let semantic = cfg.settings.indexing.embeddings_enabled;
    let parsed = ParsedQuery::parse(&query);

    match unified_search(cfg, &query, limit, semantic, explain) {
        Ok(results) => http::json(
            request,
            200,
            json!({
                "query": query,
                "filters": parsed,
                "results": results,
            }),
        ),
        Err(error) => http::json(request, 400, json!({"error": error.to_string()})),
    }
}

/// Compact launcher projection strictly returning only `title`, `path`, `kind`,
/// `snippet`, and `score`.
pub(super) fn compact_launcher_item(hit: &UnifiedSearchHit) -> Value {
    json!({
        "title": hit.title,
        "path": if !hit.path.is_empty() {
            hit.path.as_str()
        } else {
            hit.url.as_deref().unwrap_or(hit.id.as_str())
        },
        "kind": hit.kind,
        "snippet": hit.snippet,
        "score": hit.score,
    })
}

pub(super) fn launcher(request: Request, cfg: &AppConfig, url: &str) {
    let query = http::query_parameter(url, "q").unwrap_or_default();
    let limit = http::query_parameter(url, "limit")
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(8)
        .clamp(1, 50);
    let semantic = http::query_parameter(url, "semantic")
        .map(|v| !(v == "0" || v.eq_ignore_ascii_case("false")))
        .unwrap_or(cfg.settings.indexing.embeddings_enabled);

    match unified_search(cfg, &query, limit, semantic, false) {
        Ok(hits) => {
            let compact: Vec<Value> = hits.iter().map(compact_launcher_item).collect();
            http::json(request, 200, json!({"results": compact}));
        }
        Err(error) => http::json(request, 400, json!({"error": error.to_string()})),
    }
}

pub(super) fn preview(request: Request, cfg: &AppConfig, store: &KnowledgeStore, url: &str) {
    let kind = http::query_parameter(url, "kind").unwrap_or_else(|| "file".into());
    let id = http::query_parameter(url, "id").unwrap_or_default();
    let path = http::query_parameter(url, "path").unwrap_or_default();

    match kind.as_str() {
        "web_page" => match id.parse::<i64>() {
            Ok(page_id) => match store.get_web_page(page_id) {
                Ok(Some(page)) => {
                    let excerpt: String = page.content.chars().take(6000).collect();
                    http::json(
                        request,
                        200,
                        json!({
                            "kind": "web_page",
                            "id": page.id.to_string(),
                            "title": page.title,
                            "path": page.url,
                            "url": page.url,
                            "author": page.author,
                            "site_name": page.site_name,
                            "published_at": page.published_at,
                            "updated_at": page.updated_at,
                            "excerpt": excerpt,
                        }),
                    );
                }
                Ok(None) => http::json(request, 404, json!({"error": "saved page not found"})),
                Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
            },
            Err(_) => http::json(request, 400, json!({"error": "invalid saved page id"})),
        },
        "conversation" | "answer" => match store.get_messages(&id) {
            Ok(messages) => {
                let excerpt = messages
                    .iter()
                    .map(|m| format!("{}: {}", m.role.to_uppercase(), m.content))
                    .collect::<Vec<_>>()
                    .join("\n\n");
                let excerpt: String = excerpt.chars().take(6000).collect();
                http::json(
                    request,
                    200,
                    json!({
                        "kind": kind,
                        "id": id,
                        "title": id,
                        "path": id,
                        "message_count": messages.len(),
                        "excerpt": excerpt,
                    }),
                );
            }
            Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
        },
        _ => {
            let target = if !path.is_empty() { path } else { id };
            if target.is_empty() {
                http::json(request, 400, json!({"error": "path or id is required"}));
                return;
            }
            if !cfg.db_path.exists() {
                http::json(request, 404, json!({"error": "index not found"}));
                return;
            }
            match SqliteIndexRepository::open(&cfg.db_path)
                .and_then(|repo| repo.load_file_preview(&target))
            {
                Ok(Some(rec)) => http::json(
                    request,
                    200,
                    json!({
                        "kind": if !rec.ocr_text.is_empty() || !rec.caption_text.is_empty() { "image" } else { "file" },
                        "title": rec.title,
                        "path": rec.path,
                        "mtime": rec.mtime,
                        "size": rec.size,
                        "isDir": rec.is_dir,
                        "excerpt": rec.excerpt,
                        "ocr_text": rec.ocr_text,
                        "caption_text": rec.caption_text,
                    }),
                ),
                Ok(None) => http::json(request, 404, json!({"error": "indexed file not found"})),
                Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
            }
        }
    }
}

/// SSE endpoint streaming early retrieved citations (`event: sources`) immediately
/// before LLM token generation (`event: delta`) and final completion (`event: done`).
pub(super) fn answer_stream(request: Request, cfg: &AppConfig, url: &str) {
    let query = http::query_parameter(url, "q").unwrap_or_default();
    if query.trim().is_empty() {
        http::json(
            request,
            400,
            json!({"error": "query parameter q is required"}),
        );
        return;
    }
    let model = http::query_parameter(url, "model");
    let limit = http::query_parameter(url, "limit").and_then(|v| v.parse::<usize>().ok());
    let grounding = http::query_parameter(url, "grounding")
        .map(|v| !(v == "0" || v.eq_ignore_ascii_case("false")))
        .unwrap_or(true);
    let conversation = http::query_parameter(url, "conversation");

    let (writer, reader) = http::sse_channel();
    let worker_cfg = cfg.clone();
    thread::spawn(move || {
        let outcome = answer_cmd::stream_rag_in_process(
            &worker_cfg,
            &query,
            model.as_deref(),
            limit,
            grounding,
            conversation.as_deref(),
            |sources| {
                let _ = writer.send_event("sources", &json!({"sources": sources}));
            },
            |chars| {
                let _ = writer.send_event("thinking", &json!({"chars": chars}));
            },
            |delta| {
                let _ = writer.send_event("delta", &json!({"text": delta}));
            },
        );
        match outcome {
            Ok(final_payload) => {
                let _ = writer.send_event("done", &final_payload);
            }
            Err(error) => {
                let _ = writer.send_event(
                    "error",
                    &json!({"status": "error", "error": error.to_string()}),
                );
            }
        }
    });

    http::respond_sse(request, reader);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launcher_projection_contains_only_compact_five_fields() {
        let hit = UnifiedSearchHit {
            kind: "file".into(),
            id: "/home/u/doc.pdf".into(),
            title: "doc.pdf".into(),
            path: "/home/u/doc.pdf".into(),
            source: "doc".into(),
            snippet: "Heat transfer equation".into(),
            score: 812.5,
            url: None,
            page: Some(3),
            line: None,
            updated_at: Some(1700000000),
            size: Some(4096),
            is_dir: false,
            preview: "/tmp/preview.png".into(),
            explain: None,
        };
        let compact = compact_launcher_item(&hit);
        let obj = compact.as_object().unwrap();
        assert_eq!(obj.len(), 5);
        assert_eq!(obj["title"], "doc.pdf");
        assert_eq!(obj["path"], "/home/u/doc.pdf");
        assert_eq!(obj["kind"], "file");
        assert_eq!(obj["snippet"], "Heat transfer equation");
        assert_eq!(obj["score"], 812.5);
    }
}
