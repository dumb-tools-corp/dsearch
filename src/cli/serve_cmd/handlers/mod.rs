mod system;

use super::http;
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use serde_json::json;
use tiny_http::{Method, Request};

pub(super) fn handle_api(request: Request, cfg: &AppConfig, store: &KnowledgeStore) {
    let method = request.method().clone();
    let url = request.url().to_string();
    let parts: Vec<&str> = url
        .split('?')
        .next()
        .unwrap_or("/")
        .split('/')
        .filter(|s| !s.is_empty())
        .collect();

    match (method, parts.as_slice()) {
        // Headless system, settings, unified search, compact launcher, calendar & events
        (Method::Get, ["api", "health"]) => system::health(request, cfg),
        (Method::Get, ["api", "status"]) => system::status(request, cfg),
        (Method::Post, ["api", "pause"]) => system::pause(request, cfg),
        (Method::Get, ["api", "calendar"]) => system::calendar(request, cfg, &url),
        (Method::Get, ["api", "events"]) => system::events(request, cfg, &url),
        (Method::Get, ["api", "settings"]) => system::get_settings(request),
        (Method::Post, ["api", "settings"]) => system::set_setting(request),
        (Method::Get, ["api", "search"]) => system::search(request, cfg, &url),
        (Method::Get, ["api", "launcher"]) => system::launcher(request, cfg, &url),
        (Method::Get, ["api", "preview"]) => system::preview(request, cfg, store, &url),
        _ => http::json(request, 404, json!({"error": "not found"})),
    }
}
