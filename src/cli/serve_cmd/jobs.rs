use crate::adapters::sqlite::knowledge::KnowledgeStore;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;

pub(super) type JobStore = Arc<Mutex<HashMap<String, Value>>>;

pub(super) const JOB_MAX_CHUNKS: usize = 512;
pub(super) const JOB_MAX_RETAINED: usize = 64;
pub(super) const JOB_TTL_SECONDS: u64 = 30 * 60;

pub(super) fn unix_seconds() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn terminal_job(value: &Value) -> bool {
    matches!(
        value.get("status").and_then(Value::as_str),
        Some("ready" | "unavailable" | "failed" | "cancelled")
    )
}

pub(super) fn prune_jobs(jobs: &mut HashMap<String, Value>) {
    let now = unix_seconds();
    jobs.retain(|_, job| {
        !terminal_job(job)
            || now.saturating_sub(job.get("created_at").and_then(Value::as_u64).unwrap_or(now))
                < JOB_TTL_SECONDS
    });

    if jobs.len() > JOB_MAX_RETAINED {
        let mut completed: Vec<(String, u64)> = jobs
            .iter()
            .filter(|(_, job)| terminal_job(job))
            .map(|(id, job)| {
                (
                    id.clone(),
                    job.get("created_at").and_then(Value::as_u64).unwrap_or(0),
                )
            })
            .collect();
        completed.sort_by_key(|(_, created_at)| *created_at);
        let remove_count = completed.len().saturating_sub(JOB_MAX_RETAINED);
        for (id, _) in completed.into_iter().take(remove_count) {
            jobs.remove(&id);
        }
    }
}

pub(super) fn set_job(jobs: &JobStore, id: &str, mut value: Value) {
    if let Ok(mut jobs) = jobs.lock() {
        if let Some(previous) = jobs.get(id) {
            for key in [
                "answer",
                "chunks",
                "seq",
                "created_at",
                "thinking_chars",
                "sources",
            ] {
                if value.get(key).is_none() {
                    if let Some(previous_value) = previous.get(key) {
                        value[key] = previous_value.clone();
                    }
                }
            }
        }
        value["updated_at"] = json!(unix_seconds());
        jobs.insert(id.to_string(), value);
    }
}

pub(super) fn append_job_delta(jobs: &JobStore, id: &str, delta: &str) {
    if delta.is_empty() {
        return;
    }
    if let Ok(mut jobs) = jobs.lock() {
        if let Some(job) = jobs.get_mut(id) {
            let sequence = job.get("seq").and_then(Value::as_u64).unwrap_or(0) + 1;
            let mut answer = job
                .get("answer")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            answer.push_str(delta);
            job["answer"] = Value::String(answer);
            job["seq"] = json!(sequence);
            job["status"] = Value::String("streaming".to_string());
            job["updated_at"] = json!(unix_seconds());
            if let Some(chunks) = job["chunks"].as_array_mut() {
                chunks.push(json!({"seq": sequence, "text": delta}));
                if chunks.len() > JOB_MAX_CHUNKS {
                    let excess = chunks.len() - JOB_MAX_CHUNKS;
                    chunks.drain(0..excess);
                }
            }
        }
    }
}

pub(super) fn append_job_thinking(jobs: &JobStore, id: &str, chars: usize) {
    if let Ok(mut jobs) = jobs.lock() {
        if let Some(job) = jobs.get_mut(id) {
            let previous = job
                .get("thinking_chars")
                .and_then(Value::as_u64)
                .unwrap_or(0) as usize;
            job["thinking_chars"] = json!(previous.max(chars));
            if job.get("status").and_then(Value::as_str) == Some("generating") {
                job["status"] = Value::String("thinking".into());
            }
            job["updated_at"] = json!(unix_seconds());
        }
    }
}

pub(super) fn job_snapshot(jobs: &JobStore, id: &str, after: u64) -> Option<Value> {
    let jobs = jobs.lock().ok()?;
    let stored = jobs.get(id)?;
    let mut snapshot = stored.clone();
    let chunks = stored
        .get("chunks")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let sequence = stored.get("seq").and_then(Value::as_u64).unwrap_or(0);
    let earliest = chunks
        .first()
        .and_then(|chunk| chunk.get("seq"))
        .and_then(Value::as_u64)
        .unwrap_or(sequence.saturating_add(1));
    let reset = after.saturating_add(1) < earliest && after < sequence;
    let delta = if reset {
        String::new()
    } else {
        chunks
            .iter()
            .filter(|chunk| chunk.get("seq").and_then(Value::as_u64).unwrap_or(0) > after)
            .filter_map(|chunk| chunk.get("text").and_then(Value::as_str))
            .collect::<String>()
    };
    if let Some(object) = snapshot.as_object_mut() {
        object.remove("chunks");
        object.insert("seq".into(), json!(sequence));
        object.insert("reset".into(), json!(reset));
        object.insert("delta".into(), json!(delta));
        if !reset && !terminal_job(stored) {
            object.remove("answer");
        }
    }
    Some(snapshot)
}

pub(super) fn queue_answer_job(
    jobs: &JobStore,
    conversation_id: &str,
    question: String,
    model: String,
    grounding: bool,
    db_path: PathBuf,
) -> String {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let material = format!("{}:{}:{}", std::process::id(), stamp, conversation_id);
    let job_id = format!("job_{}", &blake3::hash(material.as_bytes()).to_hex()[..24]);
    if let Ok(mut jobs) = jobs.lock() {
        prune_jobs(&mut jobs);
        jobs.insert(
            job_id.clone(),
            json!({
                "id": job_id,
                "status": "queued",
                "answer": "",
                "chunks": [],
                "seq": 0,
                "thinking_chars": 0,
                "created_at": unix_seconds(),
                "updated_at": unix_seconds(),
                "model": model
            }),
        );
    }
    let worker_jobs = Arc::clone(jobs);
    let worker_conversation = conversation_id.to_string();
    let worker_id = job_id.clone();
    thread::spawn(move || {
        set_job(
            &worker_jobs,
            &worker_id,
            json!({"id": worker_id, "status": "generating", "answer": "", "model": model}),
        );
        let executable = match std::env::current_exe() {
            Ok(path) => path,
            Err(error) => {
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({"id": worker_id, "status": "failed", "error": format!("could not locate dsearch executable: {error}")}),
                );
                return;
            }
        };
        let mut worker = Command::new(executable);
        worker.args([
            "answer",
            "--no-save",
            "--stream",
            "--conversation",
            &worker_conversation,
            "--model",
            &model,
        ]);
        if !grounding {
            worker.arg("--no-grounding");
        }
        let mut child = match worker
            .arg(&question)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
        {
            Ok(child) => child,
            Err(error) => {
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({"id": worker_id, "status": "failed", "error": format!("could not start dsearch answer worker: {error}")}),
                );
                return;
            }
        };
        let stdout = match child.stdout.take() {
            Some(stdout) => stdout,
            None => {
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({"id": worker_id, "status": "failed", "error": "answer worker stdout was unavailable"}),
                );
                return;
            }
        };
        let reader = BufReader::new(stdout);
        let mut result: Option<Value> = None;
        let mut parse_error: Option<String> = None;
        for line in reader.lines() {
            let line = match line {
                Ok(line) => line,
                Err(error) => {
                    parse_error = Some(format!("could not read answer stream: {error}"));
                    break;
                }
            };
            if line.trim().is_empty() {
                continue;
            }
            let event: Value = match serde_json::from_str(&line) {
                Ok(event) => event,
                Err(error) => {
                    parse_error = Some(format!(
                        "answer worker emitted invalid stream JSON: {error}"
                    ));
                    break;
                }
            };
            match event.get("event").and_then(Value::as_str) {
                Some("sources") => {
                    if let Some(sources) = event.get("sources").cloned() {
                        set_job(
                            &worker_jobs,
                            &worker_id,
                            json!({"id": worker_id, "status": "generating", "sources": sources, "model": model}),
                        );
                    }
                }
                Some("delta") => {
                    if let Some(delta) = event.get("text").and_then(Value::as_str) {
                        append_job_delta(&worker_jobs, &worker_id, delta);
                    }
                }
                Some("thinking") => {
                    if let Some(chars) = event.get("chars").and_then(Value::as_u64) {
                        append_job_thinking(&worker_jobs, &worker_id, chars as usize);
                    }
                }
                Some("result") => {
                    result = event.get("result").cloned();
                }
                _ => {}
            }
        }
        let output = match child.wait_with_output() {
            Ok(output) => output,
            Err(error) => {
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({"id": worker_id, "status": "failed", "error": format!("could not finish answer worker: {error}")}),
                );
                return;
            }
        };
        if let Some(error) = parse_error {
            set_job(
                &worker_jobs,
                &worker_id,
                json!({"id": worker_id, "status": "failed", "error": error, "stderr": String::from_utf8_lossy(&output.stderr).trim()}),
            );
            return;
        }
        let result = match result {
            Some(result) => result,
            None => {
                let detail = String::from_utf8_lossy(&output.stderr).trim().to_string();
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({
                        "id": worker_id,
                        "status": "failed",
                        "error": if detail.is_empty() {
                            format!("answer worker exited without a final result ({})", output.status)
                        } else {
                            detail
                        }
                    }),
                );
                return;
            }
        };
        if result.get("status").and_then(Value::as_str) == Some("ready") {
            let answer = result.get("answer").and_then(Value::as_str).unwrap_or("");
            let answer_model = result.get("model").and_then(Value::as_str);
            let sources = result.get("sources");
            let saved = KnowledgeStore::open(&db_path).and_then(|knowledge| {
                knowledge.append_message_with_sources(
                    &worker_conversation,
                    "assistant",
                    answer,
                    answer_model,
                    sources,
                )
            });
            if let Err(error) = saved {
                set_job(
                    &worker_jobs,
                    &worker_id,
                    json!({"id": worker_id, "status": "failed", "error": format!("answer generated but could not be saved: {error}"), "generation": result}),
                );
                return;
            }
            set_job(
                &worker_jobs,
                &worker_id,
                json!({"id": worker_id, "status": "ready", "result": result}),
            );
        } else {
            let status = result
                .get("status")
                .and_then(Value::as_str)
                .unwrap_or("unavailable");
            set_job(
                &worker_jobs,
                &worker_id,
                json!({"id": worker_id, "status": if status == "unavailable" { "unavailable" } else { "failed" }, "result": result}),
            );
        }
    });
    job_id
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn job_thinking_progress_is_visible_without_storing_reasoning_text() {
        let jobs: JobStore = Arc::new(Mutex::new(HashMap::new()));
        set_job(
            &jobs,
            "job_think",
            json!({
                "id": "job_think", "status": "generating", "answer": "", "chunks": [], "seq": 0,
                "thinking_chars": 0, "created_at": unix_seconds()
            }),
        );
        append_job_thinking(&jobs, "job_think", 128);
        let snapshot = job_snapshot(&jobs, "job_think", 0).unwrap();
        assert_eq!(snapshot["status"], "thinking");
        assert_eq!(snapshot["thinking_chars"], 128);
        assert!(snapshot.get("thinking").is_none());
    }

    #[test]
    fn job_polling_returns_only_new_deltas() {
        let jobs: JobStore = Arc::new(Mutex::new(HashMap::new()));
        set_job(
            &jobs,
            "job_test",
            json!({
                "id": "job_test", "status": "generating", "answer": "", "chunks": [], "seq": 0,
                "created_at": unix_seconds()
            }),
        );
        append_job_delta(&jobs, "job_test", "hello ");
        append_job_delta(&jobs, "job_test", "world");
        let first = job_snapshot(&jobs, "job_test", 0).unwrap();
        assert_eq!(first["delta"], "hello world");
        assert_eq!(first["seq"], 2);
        assert!(first.get("answer").is_none());
        let next = job_snapshot(&jobs, "job_test", 2).unwrap();
        assert_eq!(next["delta"], "");
        assert_eq!(next["seq"], 2);
    }

    #[test]
    fn job_polling_resets_when_the_client_cursor_is_too_old() {
        let jobs: JobStore = Arc::new(Mutex::new(HashMap::new()));
        set_job(
            &jobs,
            "job_test",
            json!({
                "id": "job_test", "status": "generating", "answer": "", "chunks": [], "seq": 0,
                "created_at": unix_seconds()
            }),
        );
        for index in 0..=JOB_MAX_CHUNKS {
            append_job_delta(&jobs, "job_test", &format!("{index},"));
        }
        let snapshot = job_snapshot(&jobs, "job_test", 0).unwrap();
        assert_eq!(snapshot["reset"], true);
        assert_eq!(
            snapshot["answer"].as_str().unwrap().split(',').count(),
            JOB_MAX_CHUNKS + 2
        );
        assert_eq!(snapshot["seq"], (JOB_MAX_CHUNKS + 1) as u64);
    }

    #[test]
    fn failed_jobs_keep_partial_answers_and_expired_jobs_are_pruned() {
        let jobs: JobStore = Arc::new(Mutex::new(HashMap::new()));
        set_job(
            &jobs,
            "job_test",
            json!({
                "id": "job_test", "status": "streaming", "answer": "", "chunks": [], "seq": 0,
                "created_at": unix_seconds()
            }),
        );
        append_job_delta(&jobs, "job_test", "partial output");
        set_job(
            &jobs,
            "job_test",
            json!({
                "id": "job_test", "status": "failed", "error": "worker stopped"
            }),
        );
        let snapshot = job_snapshot(&jobs, "job_test", 1).unwrap();
        assert_eq!(snapshot["answer"], "partial output");
        assert_eq!(snapshot["status"], "failed");

        let mut stored = HashMap::new();
        stored.insert(
            "expired".to_string(),
            json!({
                "status": "failed",
                "created_at": unix_seconds().saturating_sub(JOB_TTL_SECONDS + 1)
            }),
        );
        stored.insert(
            "active".to_string(),
            json!({
                "status": "streaming",
                "created_at": unix_seconds().saturating_sub(JOB_TTL_SECONDS + 1)
            }),
        );
        prune_jobs(&mut stored);
        assert!(!stored.contains_key("expired"));
        assert!(stored.contains_key("active"));
    }
}
