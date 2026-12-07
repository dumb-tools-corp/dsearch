mod handlers;
mod http;

use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use crate::error::{DsearchError, Result};
use serde_json::json;
use std::sync::Arc;
use std::thread;
use tiny_http::{Method, Server};

pub fn ensure_api_token(cfg: &AppConfig) -> std::io::Result<String> {
    http::api_token(cfg)
}

pub fn run(cfg: &AppConfig) -> Result<()> {
    let token = http::api_token(cfg).map_err(|error| {
        DsearchError::Config(format!("could not initialise API token: {error}"))
    })?;
    let address = cfg.settings.frontend.bind_address.as_str();
    let server = Server::http(address).map_err(|error| {
        DsearchError::Config(format!("could not bind dsearch API at {address}: {error}"))
    })?;
    let store = Arc::new(KnowledgeStore::open(&cfg.db_path).map_err(|error| {
        DsearchError::Config(format!("could not open dsearch knowledge store: {error}"))
    })?);
    eprintln!("dsearch local API listening at http://{address}");
    for request in server.incoming_requests() {
        let url = request.url().to_string();
        if let Some((status, message)) = http::request_security_error(&request, address, &token) {
            http::json(request, status, json!({"error": message}));
            continue;
        }
        if request.method() == &Method::Options {
            http::respond(
                request,
                204,
                "application/json; charset=utf-8",
                String::new(),
            );
            continue;
        }
        if url.starts_with("/api/") {
            // Each request gets its own worker thread. Long-running RAG inference
            // must never block health checks, search, or launcher requests.
            let effective_cfg = AppConfig::load().unwrap_or_else(|_| cfg.clone());
            let request_store = Arc::clone(&store);
            thread::spawn(move || {
                handlers::handle_api(request, &effective_cfg, &request_store);
            });
        } else {
            http::json(request, 404, json!({"error": "not found"}));
        }
    }
    Ok(())
}
