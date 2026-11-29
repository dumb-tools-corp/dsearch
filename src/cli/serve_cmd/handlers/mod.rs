mod conversations;
mod system;
mod web;

use super::http;
use super::jobs::JobStore;
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use serde_json::json;
use tiny_http::{Method, Request};

pub(super) fn handle_api(
    request: Request,
    cfg: &AppConfig,
    store: &KnowledgeStore,
    jobs: &JobStore,
) {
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
        // System, settings, models, unified search, compact launcher, calendar, events & SSE RAG
        (Method::Get, ["api", "health"]) => system::health(request, cfg),
        (Method::Get, ["api", "status"]) => system::status(request, cfg),
        (Method::Post, ["api", "pause"]) => system::pause(request, cfg),
        (Method::Get, ["api", "calendar"]) => system::calendar(request, cfg, &url),
        (Method::Get, ["api", "events"]) => system::events(request, cfg, &url),
        (Method::Get, ["api", "models"]) => system::models(request, cfg),
        (Method::Get, ["api", "settings"]) => system::get_settings(request),
        (Method::Post, ["api", "settings"]) => system::set_setting(request),
        (Method::Get, ["api", "search"]) => system::search(request, cfg, &url),
        (Method::Get, ["api", "launcher"]) => system::launcher(request, cfg, &url),
        (Method::Get, ["api", "preview"]) => system::preview(request, cfg, store, &url),
        (Method::Get, ["api", "answer", "stream"]) => system::answer_stream(request, cfg, &url),

        // Web capture rules, browsing history, saved web pages & AI chat capture
        (Method::Get, ["api", "rules"]) => web::get_rules(request, cfg),
        (Method::Put, ["api", "rules"]) => web::put_rules(request, cfg),
        (Method::Post, ["api", "rules", "test"]) => web::test_rule(request, cfg),
        (Method::Post, ["api", "rules", "ignore"]) => web::ignore_domain(request, cfg),
        (Method::Get, ["api", "history"]) => web::list_history(request, store, &url),
        (Method::Get, ["api", "web-pages", id]) => web::get_web_page(request, cfg, store, id),
        (Method::Post, ["api", "web-pages"]) => web::save_web_page(request, cfg, store),
        (Method::Post, ["api", "capture", "conversation"]) => {
            web::capture_conversation(request, cfg, store)
        }

        // Conversations, messages, regeneration & async job polling
        (Method::Get, ["api", "jobs", id]) => conversations::get_job(request, jobs, id, &url),
        (Method::Get, ["api", "conversations"]) => {
            conversations::list_conversations(request, store, &url)
        }
        (Method::Post, ["api", "conversations"]) => {
            conversations::create_conversation(request, store)
        }
        (Method::Get, ["api", "conversations", id]) => {
            conversations::get_messages(request, store, id)
        }
        (Method::Patch, ["api", "conversations", id]) => {
            conversations::update_conversation(request, store, id)
        }
        (Method::Delete, ["api", "conversations", id]) => {
            conversations::delete_conversation(request, store, id)
        }
        (Method::Post, ["api", "conversations", id, "messages"]) => {
            conversations::post_message(request, cfg, store, jobs, id)
        }
        (Method::Post, ["api", "conversations", id, "regenerate"]) => {
            conversations::regenerate(request, cfg, store, jobs, id)
        }

        _ => http::json(request, 404, json!({"error": "not found"})),
    }
}
