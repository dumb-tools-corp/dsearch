use super::super::http;
use super::super::jobs::{self, JobStore};
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use serde_json::{json, Value};
use tiny_http::Request;

pub(super) fn get_job(request: Request, jobs: &JobStore, id: &str, url: &str) {
    let after = http::query_parameter(url, "after")
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);
    match jobs::job_snapshot(jobs, id, after) {
        Some(value) => http::json(request, 200, value),
        None => http::json(request, 404, json!({"error": "generation job not found"})),
    }
}

pub(super) fn list_conversations(request: Request, store: &KnowledgeStore, url: &str) {
    let limit = http::query_parameter(url, "limit")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(100)
        .clamp(1, 500);
    match store.list_conversations(limit) {
        Ok(items) => http::json(request, 200, json!({"conversations": items})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn create_conversation(mut request: Request, store: &KnowledgeStore) {
    let body = match http::read_body(&mut request) {
        Ok(body) => body,
        Err(error) => {
            http::json(request, 400, json!({"error": error.to_string()}));
            return;
        }
    };
    let input: Value = serde_json::from_str(&body).unwrap_or_else(|_| json!({}));
    let title = input
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("New conversation");
    match store.create_conversation(title) {
        Ok(id) => http::json(request, 201, json!({"id": id, "title": title})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn delete_conversation(request: Request, store: &KnowledgeStore, id: &str) {
    match store.delete_conversation(id) {
        Ok(true) => http::json(request, 200, json!({"status": "deleted", "id": id})),
        Ok(false) => http::json(request, 404, json!({"error": "conversation not found"})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn update_conversation(mut request: Request, store: &KnowledgeStore, id: &str) {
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
    let title = input.get("title").and_then(Value::as_str);
    let pinned = input.get("pinned").and_then(Value::as_bool);
    if title.is_none() && pinned.is_none() {
        http::json(
            request,
            400,
            json!({"error": "provide a title or pinned value"}),
        );
        return;
    }
    if title
        .map(|value| value.trim().is_empty() || value.chars().count() > 160)
        .unwrap_or(false)
    {
        http::json(
            request,
            400,
            json!({"error": "title must contain 1 to 160 characters"}),
        );
        return;
    }
    match store.update_conversation(id, title, pinned) {
        Ok(true) => http::json(request, 200, json!({"status": "updated", "id": id})),
        Ok(false) => http::json(request, 404, json!({"error": "conversation not found"})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn get_messages(request: Request, store: &KnowledgeStore, id: &str) {
    match store.get_messages(id) {
        Ok(messages) => http::json(request, 200, json!({"messages": messages})),
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn regenerate(
    mut request: Request,
    cfg: &AppConfig,
    store: &KnowledgeStore,
    jobs: &JobStore,
    conversation_id: &str,
) {
    let input: Value = http::read_body(&mut request)
        .ok()
        .and_then(|body| serde_json::from_str(&body).ok())
        .unwrap_or_else(|| json!({}));
    let selected_model = input
        .get("model")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(&cfg.settings.answer.model)
        .to_string();
    match store.get_messages(conversation_id) {
        Ok(messages) => {
            let latest_assistant = messages
                .last()
                .filter(|message| message.role == "assistant");
            let question = if let Some(answer) = latest_assistant {
                let question = messages
                    .iter()
                    .rev()
                    .skip(1)
                    .find(|message| message.role == "user")
                    .map(|message| message.content.clone());
                if store
                    .delete_message(conversation_id, &answer.id)
                    .unwrap_or(false)
                {
                    question
                } else {
                    None
                }
            } else if messages
                .last()
                .map(|message| message.role == "user")
                .unwrap_or(false)
            {
                messages
                    .iter()
                    .rev()
                    .find(|message| message.role == "user")
                    .map(|message| message.content.clone())
            } else {
                None
            };
            let Some(question) = question else {
                http::json(
                    request,
                    409,
                    json!({"error": "there is no latest answer or unanswered user message to regenerate"}),
                );
                return;
            };
            let grounding = input
                .get("grounding")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            let job_id = jobs::queue_answer_job(
                jobs,
                conversation_id,
                question,
                selected_model,
                grounding,
                cfg.db_path.clone(),
            );
            http::json(
                request,
                202,
                json!({"status": "queued", "job_id": job_id, "conversation_id": conversation_id}),
            );
        }
        Err(error) => http::json(request, 500, json!({"error": error.to_string()})),
    }
}

pub(super) fn post_message(
    mut request: Request,
    cfg: &AppConfig,
    store: &KnowledgeStore,
    jobs: &JobStore,
    conversation_id: &str,
) {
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
    let content = input
        .get("content")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    if content.is_empty() {
        http::json(
            request,
            400,
            json!({"error": "message content is required"}),
        );
        return;
    }
    if let Err(error) = store.append_message(conversation_id, "user", content, None) {
        http::json(request, 404, json!({"error": error.to_string()}));
        return;
    }
    let question = content.to_string();
    let selected_model = input
        .get("model")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(&cfg.settings.answer.model)
        .to_string();
    let grounding = input
        .get("grounding")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let job_id = jobs::queue_answer_job(
        jobs,
        conversation_id,
        question,
        selected_model,
        grounding,
        cfg.db_path.clone(),
    );
    http::json(
        request,
        202,
        json!({"status": "queued", "job_id": job_id, "conversation_id": conversation_id}),
    );
}
