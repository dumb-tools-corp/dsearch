mod html;
mod prompt;
mod retrieval;
mod stream;

use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use crate::error::{DsearchError, Result};
use clap::Args;
use serde_json::{json, Value};
use std::io::Write;
use std::process::Command;

#[derive(Args, Debug)]
pub struct AnswerArgs {
    /// Question to answer from indexed local documents
    pub query: String,
    /// Maximum number of retrieved passages used as context
    #[arg(long)]
    pub limit: Option<usize>,
    /// Ollama model tag
    #[arg(long)]
    pub model: Option<String>,
    /// Write a formatted local HTML answer and include its path in the JSON response
    #[arg(long)]
    pub html: bool,
    /// Generate the HTML answer and open it in the default browser
    #[arg(long)]
    pub browser: bool,
    /// Reuse an existing conversation as multi-turn model context
    #[arg(long)]
    pub conversation: Option<String>,
    /// Emit incremental Ollama token events as newline-delimited JSON
    #[arg(long, hide = true)]
    pub stream: bool,
    /// Emit a single JSON object instead of streaming formatted text to stdout
    #[arg(long)]
    pub json: bool,
    /// Do not create a saved conversation (used by the frontend chat worker)
    #[arg(long, hide = true)]
    pub no_save: bool,
    /// Allow general model knowledge instead of restricting answers to retrieved excerpts
    #[arg(long)]
    pub no_grounding: bool,
}

fn emit_result(stream: bool, result: Value) {
    if stream {
        println!("{}", json!({"event": "result", "result": result}));
        let _ = std::io::stdout().flush();
    } else {
        println!("{}", result);
    }
}

/// Format retrieved sources cleanly for immediate display before LLM streaming starts.
pub fn format_early_sources(sources: &[Value]) -> String {
    if sources.is_empty() {
        return String::new();
    }
    let mut out = String::from("Sources:\n");
    for source in sources {
        let id = source.get("id").and_then(Value::as_u64).unwrap_or(0);
        let path = source.get("path").and_then(Value::as_str).unwrap_or("");
        let url = source.get("url").and_then(Value::as_str).unwrap_or("");
        let name = source.get("name").and_then(Value::as_str).unwrap_or("");
        let location = if !path.is_empty() {
            path
        } else if !url.is_empty() {
            url
        } else {
            name
        };
        let suffix = if let Some(page) = source.get("page").and_then(Value::as_i64) {
            format!(" (page {page})")
        } else if let Some(line) = source.get("line").and_then(Value::as_i64) {
            format!(" (line {line})")
        } else {
            String::new()
        };
        let snippet: String = source
            .get("snippet")
            .and_then(Value::as_str)
            .unwrap_or("")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(180)
            .collect();
        out.push_str(&format!("  [{id}] {location}{suffix}\n"));
        if !snippet.is_empty() {
            out.push_str(&format!("      {snippet}\n"));
        }
    }
    out.push('\n');
    out
}

/// Shared in-process RAG pipeline used by the HTTP SSE endpoint so early
/// citations are streamed to clients immediately before LLM generation starts.
pub fn stream_rag_in_process(
    cfg: &AppConfig,
    query: &str,
    model_override: Option<&str>,
    limit_override: Option<usize>,
    grounding: bool,
    conversation_id: Option<&str>,
    mut on_sources: impl FnMut(&[Value]),
    mut on_thinking: impl FnMut(usize),
    mut on_delta: impl FnMut(&str),
) -> Result<Value> {
    let query = query.trim();
    if query.chars().count() < cfg.settings.answer.min_query_chars
        || (!cfg.db_path.exists() && grounding)
    {
        on_sources(&[]);
        return Ok(json!({"status": "no_context", "answer": "", "sources": []}));
    }

    let model = model_override
        .map(str::trim)
        .filter(|m| !m.is_empty())
        .unwrap_or(&cfg.settings.answer.model);
    let limit = limit_override
        .unwrap_or(cfg.settings.answer.retrieval_limit)
        .clamp(1, 16);
    let answer_cfg = &cfg.settings.answer;
    if !answer_cfg.provider.eq_ignore_ascii_case("ollama") {
        return Err(DsearchError::Config(format!(
            "unsupported answer provider: {}",
            answer_cfg.provider
        )));
    }

    let retrieved = retrieval::retrieve_context(cfg, query, limit)?;
    on_sources(&retrieved.sources);

    if retrieved.sources.is_empty() && grounding {
        return Ok(json!({"status": "no_context", "answer": "", "sources": []}));
    }

    let messages =
        prompt::build_chat_messages(cfg, conversation_id, query, &retrieved.context, grounding);
    let (response, generation_error) = stream::generate_answer_with_callbacks(
        answer_cfg,
        model,
        messages,
        true,
        &mut on_delta,
        &mut on_thinking,
    );

    match response {
        Some(answer) if !answer.trim().is_empty() => Ok(json!({
            "status": "ready",
            "model": model,
            "answer": answer.trim(),
            "sources": retrieved.sources,
        })),
        _ => Ok(json!({
            "status": "unavailable",
            "model": model,
            "answer": "",
            "sources": retrieved.sources,
            "error": generation_error.unwrap_or_else(|| "Ollama returned no answer.".to_string())
        })),
    }
}

pub fn run(args: AnswerArgs, cfg: &AppConfig) -> Result<()> {
    let query = args.query.trim();
    let interactive_stream = !args.stream && !args.json;
    if query.chars().count() < cfg.settings.answer.min_query_chars
        || (!cfg.db_path.exists() && !args.no_grounding)
    {
        if interactive_stream {
            eprintln!("No indexed context found for query.");
        } else {
            emit_result(
                args.stream,
                json!({"status": "no_context", "answer": "", "sources": []}),
            );
        }
        return Ok(());
    }

    let model = args.model.as_deref().unwrap_or(&cfg.settings.answer.model);
    let limit = args
        .limit
        .unwrap_or(cfg.settings.answer.retrieval_limit)
        .clamp(1, 16);
    let answer_cfg = &cfg.settings.answer;
    if !answer_cfg.provider.eq_ignore_ascii_case("ollama") {
        return Err(DsearchError::Config(format!(
            "unsupported answer provider: {}",
            answer_cfg.provider
        )));
    }

    let retrieved = retrieval::retrieve_context(cfg, query, limit)?;

    // Print or emit retrieved sources immediately before LLM generation starts.
    if args.stream {
        println!(
            "{}",
            json!({"event": "sources", "sources": retrieved.sources})
        );
        let _ = std::io::stdout().flush();
    } else if interactive_stream && !retrieved.sources.is_empty() {
        print!("{}", format_early_sources(&retrieved.sources));
        let _ = std::io::stdout().flush();
    }

    if retrieved.sources.is_empty() && !args.no_grounding {
        if interactive_stream {
            eprintln!("No matching local sources found.");
        } else {
            emit_result(
                args.stream,
                json!({"status": "no_context", "answer": "", "sources": []}),
            );
        }
        return Ok(());
    }

    let messages = prompt::build_chat_messages(
        cfg,
        args.conversation.as_deref(),
        query,
        &retrieved.context,
        !args.no_grounding,
    );

    let (response, generation_error) = if interactive_stream {
        let mut streamed_any = false;
        let mut on_delta = |text: &str| {
            streamed_any = true;
            print!("{text}");
            let _ = std::io::stdout().flush();
        };
        let mut on_thinking = |_chars: usize| {};
        let res = stream::generate_answer_with_callbacks(
            answer_cfg,
            model,
            messages,
            true,
            &mut on_delta,
            &mut on_thinking,
        );
        if streamed_any {
            println!();
        }
        res
    } else {
        stream::generate_answer(answer_cfg, model, messages, args.stream)
    };

    match response {
        Some(answer) if !answer.trim().is_empty() => {
            let answer = answer.trim();
            let html_path = if args.html || args.browser {
                Some(
                    html::write_answer_html(cfg, query, answer, model, &retrieved.sources)
                        .map_err(|error| {
                            DsearchError::Config(format!(
                                "could not write local answer page: {error}"
                            ))
                        })?,
                )
            } else {
                None
            };
            let conversation_id = if args.no_save {
                None
            } else {
                let knowledge = KnowledgeStore::open(&cfg.db_path).map_err(|error| {
                    DsearchError::Config(format!("could not save answer: {error}"))
                })?;
                let id = knowledge.create_conversation(query)?;
                knowledge.append_message(&id, "user", query, None)?;
                knowledge.append_message_with_sources(
                    &id,
                    "assistant",
                    answer,
                    Some(model),
                    Some(&json!(retrieved.sources)),
                )?;
                Some(id)
            };
            let browser_opened = if args.browser {
                if let Some(path) = html_path.as_deref() {
                    match Command::new("xdg-open").arg(path).spawn() {
                        Ok(_) => true,
                        Err(error) => {
                            eprintln!("dsearch could not open the answer in a browser: {error}");
                            false
                        }
                    }
                } else {
                    false
                }
            } else {
                false
            };
            if interactive_stream {
                if let Some(path) = html_path.as_deref() {
                    println!("\nHTML: {path}");
                }
            } else {
                emit_result(
                    args.stream,
                    json!({
                        "status": "ready",
                        "model": model,
                        "answer": answer,
                        "sources": retrieved.sources,
                        "html_path": html_path,
                        "browser_opened": browser_opened,
                        "conversation_id": conversation_id
                    }),
                );
            }
        }
        _ => {
            let err_msg =
                generation_error.unwrap_or_else(|| "Ollama returned no answer.".to_string());
            if interactive_stream {
                eprintln!("Error: {err_msg}");
            } else {
                emit_result(
                    args.stream,
                    json!({
                        "status": "unavailable",
                        "model": model,
                        "answer": "",
                        "sources": retrieved.sources,
                        "error": err_msg
                    }),
                );
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_early_sources_with_paths_locations_and_snippets() {
        let sources = vec![
            json!({
                "id": 1,
                "path": "/home/user/notes/thermo.pdf",
                "name": "thermo.pdf",
                "page": 4,
                "snippet": "Thermal resistance is defined as delta T over heat flux."
            }),
            json!({
                "id": 2,
                "path": "",
                "url": "https://example.com/guide",
                "name": "Guide",
                "snippet": "Web excerpt"
            }),
        ];
        let rendered = format_early_sources(&sources);
        assert!(rendered.contains("[1] /home/user/notes/thermo.pdf (page 4)"));
        assert!(rendered.contains("Thermal resistance is defined"));
        assert!(rendered.contains("[2] https://example.com/guide"));
    }
}
