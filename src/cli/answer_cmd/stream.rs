use crate::config::AnswerConfig;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

fn visible_stream_text(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    let mut output = String::new();
    let mut cursor = 0;
    let mut in_think = false;
    while cursor < raw.len() {
        if in_think {
            if let Some(relative) = lower[cursor..].find("</think>") {
                cursor += relative + "</think>".len();
                in_think = false;
            } else {
                break;
            }
        } else if let Some(relative) = lower[cursor..].find("<think>") {
            let start = cursor + relative;
            output.push_str(&raw[cursor..start]);
            cursor = start + "<think>".len();
            in_think = true;
        } else {
            let held = (1..=6)
                .rev()
                .find(|length| lower.as_bytes().ends_with(&b"<think>"[..*length]));
            let end = held.map(|length| raw.len() - length).unwrap_or(raw.len());
            output.push_str(&raw[cursor..end]);
            break;
        }
    }
    output
}

fn stream_ollama_chat(
    endpoint: &str,
    payload: &str,
    timeout_seconds: u64,
    mut on_delta: impl FnMut(&str),
    mut on_thinking: impl FnMut(usize),
) -> std::result::Result<String, String> {
    let mut child = Command::new("curl")
        .args([
            "--silent",
            "--show-error",
            "--fail-with-body",
            "--no-buffer",
            "--connect-timeout",
            "2",
            "--max-time",
            &timeout_seconds.to_string(),
            &format!("{}/api/chat", endpoint.trim_end_matches('/')),
            "-H",
            "Content-Type: application/json",
            "--data-binary",
            payload,
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| format!("Could not start curl for Ollama request: {error}"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| "could not read Ollama stream".to_string())?;
    let reader = BufReader::new(stdout);
    let mut raw = String::new();
    let mut emitted = 0usize;
    let mut thinking_chars = 0usize;
    let mut stream_error = None;
    for line in reader.lines() {
        let line = line.map_err(|error| format!("could not read Ollama stream: {error}"))?;
        if line.trim().is_empty() {
            continue;
        }
        let value: Value = serde_json::from_str(&line)
            .map_err(|error| format!("Ollama returned invalid streaming JSON: {error}"))?;
        if let Some(error) = value.get("error").and_then(Value::as_str) {
            stream_error = Some(error.to_string());
            break;
        }
        if let Some(thinking) = value.pointer("/message/thinking").and_then(Value::as_str) {
            thinking_chars = thinking_chars.saturating_add(thinking.chars().count());
            on_thinking(thinking_chars);
        }
        if let Some(token) = value.pointer("/message/content").and_then(Value::as_str) {
            raw.push_str(token);
            let visible = visible_stream_text(&raw);
            if visible.len() > emitted {
                on_delta(&visible[emitted..]);
                emitted = visible.len();
            }
        }
        if value.get("done").and_then(Value::as_bool) == Some(true) {
            break;
        }
    }
    let output = child
        .wait_with_output()
        .map_err(|error| format!("could not finish Ollama stream: {error}"))?;
    if let Some(error) = stream_error {
        return Err(format!("Ollama request failed: {error}"));
    }
    if !output.status.success() {
        let detail = String::from_utf8_lossy(&output.stderr).trim().to_string();
        return Err(format!(
            "Ollama streaming request failed ({}): {}",
            output.status,
            if detail.is_empty() {
                "no diagnostic returned"
            } else {
                &detail
            }
        ));
    }
    let answer = strip_think_blocks(&raw);
    if answer.is_empty() {
        let observed_thinking = if raw.is_empty() {
            thinking_chars
        } else {
            raw.chars().count()
        };
        return Err(format!(
            "Ollama completed without answer text (thinking_chars={observed_thinking}). The thinking channel is not treated as an answer."
        ));
    }
    Ok(answer)
}

fn ollama_show(endpoint: &str, model: &str, timeout_seconds: u64) -> Option<Value> {
    let payload = json!({"model": model}).to_string();
    let output = Command::new("curl")
        .args([
            "--silent",
            "--show-error",
            "--fail",
            "--connect-timeout",
            "2",
            "--max-time",
            &timeout_seconds.to_string(),
            &format!("{}/api/show", endpoint.trim_end_matches('/')),
            "-H",
            "Content-Type: application/json",
            "--data-binary",
            &payload,
        ])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    serde_json::from_slice(&output.stdout).ok()
}

fn model_thinking_mode(show: Option<&Value>) -> Option<Value> {
    let metadata = show?;
    if let Some(values) = metadata
        .pointer("/thinking/values")
        .and_then(Value::as_array)
    {
        if values.iter().any(|value| value.as_str() == Some("low")) {
            return Some(json!("low"));
        }
        if values.iter().any(|value| value.as_bool() == Some(true)) {
            return Some(json!(true));
        }
    }
    let supported = metadata
        .get("capabilities")
        .and_then(Value::as_array)
        .map(|values| {
            values
                .iter()
                .any(|value| value.as_str() == Some("thinking"))
        })
        .unwrap_or(false);
    supported.then_some(json!(true))
}

#[cfg(test)]
fn model_supports_thinking(show: Option<&Value>) -> bool {
    model_thinking_mode(show).is_some()
}

fn model_supports_no_thinking(show: Option<&Value>) -> bool {
    show.and_then(|value| value.pointer("/thinking/values"))
        .and_then(Value::as_array)
        .map(|values| values.iter().any(|value| value.as_bool() == Some(false)))
        .unwrap_or(false)
}

fn think_option_error(error: &str) -> bool {
    let lower = error.to_ascii_lowercase();
    (lower.contains("think") || lower.contains("thinking"))
        && (lower.contains("unsupported")
            || lower.contains("not support")
            || lower.contains("unknown field")
            || lower.contains("invalid")
            || lower.contains("400")
            || lower.contains("bad request"))
}

fn increase_output_tokens(payload: &mut Value, multiplier: u64) {
    let current = payload
        .pointer("/options/num_predict")
        .and_then(Value::as_u64)
        .unwrap_or(180);
    let increased = current
        .saturating_mul(multiplier)
        .max(512)
        .min(2048.max(current));
    payload["options"]["num_predict"] = json!(increased);
}

fn request_ollama_chat(
    endpoint: &str,
    payload: &str,
    timeout_seconds: u64,
) -> std::result::Result<Value, String> {
    let output = Command::new("curl")
        .args([
            "--silent",
            "--show-error",
            "--fail-with-body",
            "--connect-timeout",
            "2",
            "--max-time",
            &timeout_seconds.to_string(),
            &format!("{}/api/chat", endpoint.trim_end_matches('/')),
            "-H",
            "Content-Type: application/json",
            "--data-binary",
            payload,
        ])
        .output()
        .map_err(|error| format!("Could not start curl for Ollama request: {error}"))?;
    let body = String::from_utf8_lossy(&output.stdout).to_string();
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    let parsed = serde_json::from_str::<Value>(&body).ok();
    if output.status.success() {
        return parsed.ok_or_else(|| {
            format!(
                "Ollama returned a non-JSON response: {}",
                body.chars().take(240).collect::<String>()
            )
        });
    }
    let api_error = parsed
        .as_ref()
        .and_then(|value| value.get("error"))
        .and_then(Value::as_str);
    let detail = api_error
        .map(str::to_owned)
        .or_else(|| (!stderr.is_empty()).then_some(stderr))
        .or_else(|| (!body.trim().is_empty()).then(|| body.trim().to_string()))
        .unwrap_or_else(|| format!("curl exited with {}", output.status));
    Err(format!(
        "Ollama request failed ({}): {}",
        output.status, detail
    ))
}

/// Extract the user-facing answer from both Ollama chat and legacy generate
/// response shapes. Deliberately never substitute the model's thinking field.
fn strip_think_blocks(input: &str) -> String {
    let mut output = String::with_capacity(input.len());
    let mut rest = input;
    let mut in_think = false;
    loop {
        let lower = rest.to_ascii_lowercase();
        if in_think {
            if let Some(end) = lower.find("</think>") {
                rest = &rest[end + "</think>".len()..];
                in_think = false;
            } else {
                break;
            }
        } else if let Some(start) = lower.find("<think>") {
            output.push_str(&rest[..start]);
            rest = &rest[start + "<think>".len()..];
            in_think = true;
        } else {
            output.push_str(rest);
            break;
        }
    }
    output.trim().to_string()
}

/// Extract user-facing answer text from Ollama chat and legacy generate responses.
/// Thinking blocks are never exposed as answer text.
fn extract_ollama_answer(value: &Value) -> Option<String> {
    value
        .pointer("/message/content")
        .and_then(Value::as_str)
        .or_else(|| value.get("response").and_then(Value::as_str))
        .map(strip_think_blocks)
        .filter(|answer| !answer.is_empty())
}

fn has_thinking_output(value: &Value) -> bool {
    let separate = value
        .pointer("/message/thinking")
        .and_then(Value::as_str)
        .map(|text| !text.trim().is_empty())
        .unwrap_or(false);
    let content = value
        .pointer("/message/content")
        .and_then(Value::as_str)
        .unwrap_or("");
    separate
        || (!content.is_empty()
            && strip_think_blocks(content).is_empty()
            && content.to_ascii_lowercase().contains("<think>"))
}

fn ollama_empty_diagnostic(value: &Value) -> String {
    let done_reason = value
        .get("done_reason")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    let separate_thinking_chars = value
        .pointer("/message/thinking")
        .and_then(Value::as_str)
        .map(str::len)
        .unwrap_or(0);
    let content = value
        .pointer("/message/content")
        .and_then(Value::as_str)
        .unwrap_or("");
    let thinking_chars = if separate_thinking_chars > 0 {
        separate_thinking_chars
    } else if has_thinking_output(value) {
        content.chars().count()
    } else {
        0
    };
    let eval_count = value.get("eval_count").and_then(Value::as_u64).unwrap_or(0);
    format!(
        "Ollama completed without answer text (done_reason={done_reason}, thinking_chars={thinking_chars}, eval_count={eval_count}). The thinking channel is not treated as an answer. Try a non-thinking model or increase answer.max_output_tokens."
    )
}

fn thinking_only_stream_error(error: &str) -> bool {
    error
        .split("thinking_chars=")
        .nth(1)
        .and_then(|value| value.split(|ch: char| !ch.is_ascii_digit()).next())
        .and_then(|value| value.parse::<usize>().ok())
        .map(|count| count > 0)
        .unwrap_or(false)
}

pub(super) fn generate_answer_with_callbacks(
    answer_cfg: &AnswerConfig,
    model: &str,
    messages: Vec<Value>,
    stream: bool,
    on_delta: &mut dyn FnMut(&str),
    on_thinking: &mut dyn FnMut(usize),
) -> (Option<String>, Option<String>) {
    // Ollama exposes per-model capabilities through /api/show. Only enable
    // thinking when the selected model explicitly advertises that capability.
    let show = ollama_show(
        &answer_cfg.endpoint,
        model,
        answer_cfg.timeout_seconds.min(5),
    );
    let thinking_mode = model_thinking_mode(show.as_ref());
    let thinking_supported = thinking_mode.is_some();
    let mut payload_value = json!({
        "model": model,
        "messages": messages,
        "stream": false,
        "options": {
            "num_ctx": answer_cfg.context_window,
            "num_predict": if thinking_supported { answer_cfg.max_output_tokens.max(1024) } else { answer_cfg.max_output_tokens },
            "temperature": answer_cfg.temperature,
            "top_p": answer_cfg.top_p,
            "repeat_penalty": answer_cfg.repeat_penalty
        }
    });
    if let Some(mode) = thinking_mode {
        payload_value["think"] = mode;
    }

    if stream {
        generate_streaming_with_callbacks(
            answer_cfg,
            show.as_ref(),
            thinking_supported,
            &mut payload_value,
            on_delta,
            on_thinking,
        )
    } else {
        generate_blocking(
            answer_cfg,
            show.as_ref(),
            thinking_supported,
            &mut payload_value,
        )
    }
}

pub(super) fn generate_answer(
    answer_cfg: &AnswerConfig,
    model: &str,
    messages: Vec<Value>,
    stream: bool,
) -> (Option<String>, Option<String>) {
    let mut emit = |text: &str| {
        println!("{}", json!({"event": "delta", "text": text}));
        let _ = std::io::stdout().flush();
    };
    let mut emit_thinking = |chars: usize| {
        println!("{}", json!({"event": "thinking", "chars": chars}));
        let _ = std::io::stdout().flush();
    };
    generate_answer_with_callbacks(
        answer_cfg,
        model,
        messages,
        stream,
        &mut emit,
        &mut emit_thinking,
    )
}

fn generate_streaming_with_callbacks(
    answer_cfg: &AnswerConfig,
    show: Option<&Value>,
    thinking_supported: bool,
    payload_value: &mut Value,
    on_delta: &mut dyn FnMut(&str),
    on_thinking: &mut dyn FnMut(usize),
) -> (Option<String>, Option<String>) {
    payload_value["stream"] = json!(true);
    let payload = payload_value.to_string();
    match stream_ollama_chat(
        &answer_cfg.endpoint,
        &payload,
        answer_cfg.timeout_seconds,
        &mut *on_delta,
        &mut *on_thinking,
    ) {
        Ok(answer) => (Some(answer), None),
        Err(error) if payload_value.get("think").is_some() && think_option_error(&error) => {
            if let Some(object) = payload_value.as_object_mut() {
                object.remove("think");
            }
            match stream_ollama_chat(
                &answer_cfg.endpoint,
                &payload_value.to_string(),
                answer_cfg.timeout_seconds,
                &mut *on_delta,
                &mut *on_thinking,
            ) {
                Ok(answer) => (Some(answer), None),
                Err(retry_error) => (
                    None,
                    Some(format!(
                        "{error}; retry without thinking also failed: {retry_error}"
                    )),
                ),
            }
        }
        Err(error) if thinking_supported && thinking_only_stream_error(&error) => {
            increase_output_tokens(payload_value, 2);
            match stream_ollama_chat(
                &answer_cfg.endpoint,
                &payload_value.to_string(),
                answer_cfg.timeout_seconds,
                &mut *on_delta,
                &mut *on_thinking,
            ) {
                Ok(answer) => (Some(answer), None),
                Err(retry_error)
                    if thinking_only_stream_error(&retry_error)
                        && model_supports_no_thinking(show) =>
                {
                    // Preserve Qwen reasoning on the first attempt. If it consumes
                    // the entire output budget twice, make one answer-only fallback.
                    payload_value["think"] = json!(false);
                    increase_output_tokens(payload_value, 2);
                    match stream_ollama_chat(
                        &answer_cfg.endpoint,
                        &payload_value.to_string(),
                        answer_cfg.timeout_seconds,
                        &mut *on_delta,
                        &mut *on_thinking,
                    ) {
                        Ok(answer) => (Some(answer), None),
                        Err(final_error) => (
                            None,
                            Some(format!(
                                "{error}; larger reasoning budget failed: {retry_error}; answer-only fallback failed: {final_error}"
                            )),
                        ),
                    }
                }
                Err(retry_error) => (
                    None,
                    Some(format!(
                        "{error}; retry with a larger output budget failed: {retry_error}"
                    )),
                ),
            }
        }
        Err(error) => (None, Some(error)),
    }
}

fn generate_blocking(
    answer_cfg: &AnswerConfig,
    show: Option<&Value>,
    thinking_supported: bool,
    payload_value: &mut Value,
) -> (Option<String>, Option<String>) {
    let first = request_ollama_chat(
        &answer_cfg.endpoint,
        &payload_value.to_string(),
        answer_cfg.timeout_seconds,
    );
    let first = match first {
        Err(error) if payload_value.get("think").is_some() && think_option_error(&error) => {
            if let Some(object) = payload_value.as_object_mut() {
                object.remove("think");
            }
            request_ollama_chat(
                &answer_cfg.endpoint,
                &payload_value.to_string(),
                answer_cfg.timeout_seconds,
            )
            .map_err(|retry| format!("{error}; retry without thinking also failed: {retry}"))
        }
        other => other,
    };
    match first {
        Ok(value) => {
            let answer = extract_ollama_answer(&value);
            if answer.as_deref().unwrap_or("").trim().is_empty()
                && thinking_supported
                && has_thinking_output(&value)
            {
                increase_output_tokens(payload_value, 2);
                match request_ollama_chat(
                    &answer_cfg.endpoint,
                    &payload_value.to_string(),
                    answer_cfg.timeout_seconds,
                ) {
                    Ok(retry) => {
                        let retry_answer = extract_ollama_answer(&retry);
                        if retry_answer.as_deref().unwrap_or("").trim().is_empty()
                            && model_supports_no_thinking(show)
                        {
                            // The reasoning attempt remains the default. Fall back
                            // to answer-only generation only after it exhausts its budget.
                            payload_value["think"] = json!(false);
                            increase_output_tokens(payload_value, 2);
                            match request_ollama_chat(
                                &answer_cfg.endpoint,
                                &payload_value.to_string(),
                                answer_cfg.timeout_seconds,
                            ) {
                                Ok(final_retry) => {
                                    let final_answer = extract_ollama_answer(&final_retry);
                                    if final_answer.as_deref().unwrap_or("").trim().is_empty() {
                                        (None, Some(ollama_empty_diagnostic(&final_retry)))
                                    } else {
                                        (final_answer, None)
                                    }
                                }
                                Err(error) => (
                                    None,
                                    Some(format!(
                                        "Qwen reasoning exhausted its output budget; answer-only fallback failed: {error}"
                                    )),
                                ),
                            }
                        } else if retry_answer.as_deref().unwrap_or("").trim().is_empty() {
                            (None, Some(ollama_empty_diagnostic(&retry)))
                        } else {
                            (retry_answer, None)
                        }
                    }
                    Err(error) => (
                        None,
                        Some(format!(
                            "Ollama used its thinking budget without producing answer text; retry failed: {error}"
                        )),
                    ),
                }
            } else if answer.as_deref().unwrap_or("").trim().is_empty() {
                (None, Some(ollama_empty_diagnostic(&value)))
            } else {
                (answer, None)
            }
        }
        Err(error) => (None, Some(error)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn streaming_hides_partial_and_complete_thinking_blocks() {
        assert_eq!(visible_stream_text("Answer <thi"), "Answer ");
        assert_eq!(visible_stream_text("Answer <think>secret"), "Answer ");
        assert_eq!(
            visible_stream_text("Answer <think>secret</think> done"),
            "Answer  done"
        );
        assert_eq!(visible_stream_text("Visible"), "Visible");
    }

    #[test]
    fn streaming_withholds_partial_think_tags_without_splitting_utf8() {
        assert_eq!(visible_stream_text("café <thi"), "café ");
        assert_eq!(
            visible_stream_text("Answer <think>hidden</think> after"),
            "Answer  after"
        );
        assert_eq!(visible_stream_text("visible <th"), "visible ");
    }

    #[test]
    fn extracts_ollama_chat_content() {
        let value = json!({"message": {"role": "assistant", "content": "  grounded answer  "}});
        assert_eq!(
            extract_ollama_answer(&value).as_deref(),
            Some("grounded answer")
        );
    }

    #[test]
    fn extracts_legacy_generate_content() {
        let value = json!({"response": "legacy answer"});
        assert_eq!(
            extract_ollama_answer(&value).as_deref(),
            Some("legacy answer")
        );
    }

    #[test]
    fn strips_think_blocks_without_removing_surrounding_answer() {
        let value =
            json!({"message": {"content": "Before. <think>private reasoning</think> After."}});
        assert_eq!(
            extract_ollama_answer(&value).as_deref(),
            Some("Before.  After.")
        );
    }

    #[test]
    fn ignores_a_response_that_contains_only_a_think_block() {
        let value = json!({"response": "<think>private reasoning</think>"});
        assert_eq!(extract_ollama_answer(&value), None);
    }

    #[test]
    fn does_not_mistake_thinking_for_an_answer() {
        let value = json!({
            "message": {"content": "", "thinking": "private reasoning"},
            "done_reason": "length",
            "eval_count": 180
        });
        assert_eq!(extract_ollama_answer(&value), None);
        let diagnostic = ollama_empty_diagnostic(&value);
        assert!(diagnostic.contains("thinking_chars=17"));
        assert!(diagnostic.contains("done_reason=length"));
    }

    #[test]
    fn detects_separate_and_tagged_thinking_without_treating_it_as_answer_text() {
        let separate = json!({"message": {"content": "", "thinking": "internal reasoning"}});
        let tagged = json!({"message": {"content": "<think>internal reasoning</think>"}});
        let ordinary_empty = json!({"message": {"content": ""}});
        assert!(has_thinking_output(&separate));
        assert!(has_thinking_output(&tagged));
        assert!(!has_thinking_output(&ordinary_empty));
        assert!(thinking_only_stream_error(
            "Ollama completed without answer text (thinking_chars=18)."
        ));
        assert!(!thinking_only_stream_error(
            "Ollama completed without answer text (thinking_chars=0)."
        ));
    }

    #[test]
    fn detects_thinking_only_when_ollama_advertises_the_capability() {
        let supported = json!({"capabilities": ["completion", "tools", "thinking"]});
        let unsupported = json!({"capabilities": ["completion", "tools"]});
        assert!(model_supports_thinking(Some(&supported)));
        assert!(!model_supports_thinking(Some(&unsupported)));
        assert!(!model_supports_thinking(None));
    }

    #[test]
    fn prefers_a_bounded_thinking_level_when_ollama_advertises_one() {
        let qwen = json!({"thinking": {"values": ["low", "medium", "high"], "default": "medium"}});
        assert_eq!(model_thinking_mode(Some(&qwen)), Some(json!("low")));
        let boolean_only = json!({"thinking": {"values": [true, false], "default": true}});
        assert_eq!(model_thinking_mode(Some(&boolean_only)), Some(json!(true)));
        let unsupported = json!({"capabilities": ["completion", "tools"]});
        assert_eq!(model_thinking_mode(Some(&unsupported)), None);
    }

    #[test]
    fn detects_when_a_model_allows_answer_only_fallback() {
        let supported = json!({"thinking": {"values": [true, false], "default": true}});
        let required = json!({"thinking": {"values": [true], "default": true}});
        assert!(model_supports_no_thinking(Some(&supported)));
        assert!(!model_supports_no_thinking(Some(&required)));
    }

    #[test]
    fn identifies_think_option_compatibility_errors() {
        assert!(think_option_error(
            "Ollama returned 400: model does not support thinking"
        ));
        assert!(think_option_error("invalid think parameter"));
        assert!(!think_option_error("model not found"));
    }

    #[test]
    fn thinking_models_receive_a_larger_bounded_output_budget() {
        let mut payload = json!({"options": {"num_predict": 180}});
        increase_output_tokens(&mut payload, 2);
        assert_eq!(
            payload
                .pointer("/options/num_predict")
                .and_then(Value::as_u64),
            Some(512)
        );
        payload["options"]["num_predict"] = json!(1800);
        increase_output_tokens(&mut payload, 2);
        assert_eq!(
            payload
                .pointer("/options/num_predict")
                .and_then(Value::as_u64),
            Some(2048)
        );
        payload["options"]["num_predict"] = json!(3000);
        increase_output_tokens(&mut payload, 2);
        assert_eq!(
            payload
                .pointer("/options/num_predict")
                .and_then(Value::as_u64),
            Some(3000)
        );
    }
}
