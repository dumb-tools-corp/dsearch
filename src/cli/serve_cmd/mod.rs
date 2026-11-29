mod assets;
mod handlers;
mod http;
mod jobs;
mod rules;

use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use crate::error::{DsearchError, Result};
use jobs::JobStore;
use serde_json::json;
use std::collections::HashMap;
use std::net::TcpStream;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use tiny_http::{Method, Server};

pub fn ensure_api_token(cfg: &AppConfig) -> std::io::Result<String> {
    http::api_token(cfg)
}

pub fn print_api_token(cfg: &AppConfig) -> Result<()> {
    let token = http::api_token(cfg).map_err(|error| {
        DsearchError::Config(format!("could not initialise API token: {error}"))
    })?;
    println!("{token}");
    Ok(())
}

pub fn run(cfg: &AppConfig) -> Result<()> {
    let token = http::api_token(cfg).map_err(|error| {
        DsearchError::Config(format!("could not initialise API token: {error}"))
    })?;
    let address = cfg.settings.frontend.bind_address.as_str();
    let server = Server::http(address).map_err(|error| {
        DsearchError::Config(format!(
            "could not bind dsearch frontend at {address}: {error}"
        ))
    })?;
    let store = Arc::new(KnowledgeStore::open(&cfg.db_path).map_err(|error| {
        DsearchError::Config(format!("could not open dsearch knowledge store: {error}"))
    })?);
    let jobs: JobStore = Arc::new(Mutex::new(HashMap::new()));
    eprintln!("dsearch frontend API listening at http://{address}");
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
        let path = url.split('?').next().unwrap_or("/");
        if request.method() == &Method::Get && path == "/" {
            assets::serve_index(request, &token);
        } else if request.method() == &Method::Get && assets::is_public_asset_path(path) {
            assets::serve_asset(request, path);
        } else if url.starts_with("/api/") {
            // Each request gets its own worker thread. Long-running RAG inference
            // must never block health checks, history, search, or job polling.
            let effective_cfg = AppConfig::load().unwrap_or_else(|_| cfg.clone());
            let request_store = Arc::clone(&store);
            let request_jobs = Arc::clone(&jobs);
            thread::spawn(move || {
                handlers::handle_api(request, &effective_cfg, &request_store, &request_jobs);
            });
        } else {
            http::respond(
                request,
                404,
                "text/plain; charset=utf-8",
                "Not found".into(),
            );
        }
    }
    Ok(())
}

pub fn open_frontend(
    cfg: &AppConfig,
    ask: Option<&str>,
    conversation: Option<&str>,
    page: Option<&str>,
) -> Result<()> {
    let _token = http::api_token(cfg).map_err(|error| {
        DsearchError::Config(format!("could not initialise API token: {error}"))
    })?;
    let address = cfg.settings.frontend.bind_address.as_str();
    if TcpStream::connect(address).is_err() {
        if !cfg.settings.frontend.auto_start {
            return Err(DsearchError::Config(format!(
                "dsearch frontend is not running at {address} and frontend.auto_start is disabled"
            )));
        }
        let executable = std::env::current_exe()?;
        Command::new(executable)
            .arg("serve")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| {
                DsearchError::Config(format!("could not start dsearch frontend service: {error}"))
            })?;
        let mut ready = false;
        for _ in 0..40 {
            thread::sleep(Duration::from_millis(100));
            if TcpStream::connect(address).is_ok() {
                ready = true;
                break;
            }
        }
        if !ready {
            return Err(DsearchError::Config(format!(
                "dsearch frontend service did not become ready at {address}"
            )));
        }
    }
    let base = format!("http://{address}/");
    let url = if let Some(question) = ask {
        format!("{base}?ask={}", http::encode_query(question))
    } else if let Some(id) = conversation {
        format!("{base}?conversation={}", http::encode_query(id))
    } else if let Some(id) = page {
        format!("{base}?page={}", http::encode_query(id))
    } else {
        base
    };
    Command::new("xdg-open").arg(url).spawn().map_err(|error| {
        DsearchError::Config(format!("could not open dsearch in the browser: {error}"))
    })?;
    Ok(())
}
