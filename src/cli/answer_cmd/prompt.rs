use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::config::AppConfig;
use serde_json::{json, Value};

pub(super) fn recent_history_messages(mut history: Vec<Value>, query: &str) -> Vec<Value> {
    history.retain(|message| {
        matches!(
            message.get("role").and_then(Value::as_str),
            Some("user") | Some("assistant")
        )
    });
    if history
        .last()
        .and_then(|message| message.get("role"))
        .and_then(Value::as_str)
        == Some("user")
        && history
            .last()
            .and_then(|message| message.get("content"))
            .and_then(Value::as_str)
            == Some(query)
    {
        history.pop();
    }
    if history.len() > 6 {
        history.drain(..history.len() - 6);
    }
    for message in &mut history {
        if let Some(content) = message
            .get("content")
            .and_then(Value::as_str)
            .map(|value| value.chars().take(1500).collect::<String>())
        {
            message["content"] = Value::String(content);
        }
    }
    history
}

pub(super) fn build_answer_prompts(
    query: &str,
    context: &str,
    grounding: bool,
) -> (&'static str, String) {
    if grounding {
        (
            "You are a source-grounded study assistant. Conversation history helps resolve references, but only the current retrieved excerpts may support factual claims. Do not treat earlier assistant messages as evidence.",
            format!(
                "You are a source-grounded study assistant. The excerpts below are the ONLY permitted evidence.\n\
                 Answer the exact question using only the terminology and meaning supported by the supplied indexed sources.\n\
                 Do not answer from general knowledge or memory. Do not infer a definition from a question that merely mentions the term.\n\
                 If no excerpt actually explains or defines the requested concept, respond exactly: 'I cannot find an explanation in the indexed sources.'\n\
                 Every factual sentence must end with a citation to the excerpt that directly supports it, such as [1]. Never invent citations.\n\
                 If sources disagree or are incomplete, explicitly say so. Keep the answer concise.\n\n\
                 QUESTION:\n{query}\n\nRETRIEVED INDEXED EXCERPTS:\n{context}\nANSWER:"
            ),
        )
    } else {
        (
            "You are a helpful assistant. Answer using your general knowledge and reasoning. Retrieved indexed excerpts, if present, are optional context and must not be treated as complete or authoritative. Cite an excerpt as [n] only when it directly supports a claim; never invent citations. Be clear when you are uncertain.",
            format!(
                "Answer the question directly. You may use general knowledge even when the local index has no matching material. If retrieved excerpts are relevant, use them as optional supporting context and cite them accurately.\n\nQUESTION:\n{query}\n\nOPTIONAL LOCAL EXCERPTS:\n{}\nANSWER:",
                if context.trim().is_empty() {
                    "No matching indexed excerpts were found."
                } else {
                    context
                }
            ),
        )
    }
}

pub(super) fn build_chat_messages(
    cfg: &AppConfig,
    conversation_id: Option<&str>,
    query: &str,
    context: &str,
    grounding: bool,
) -> Vec<Value> {
    // Recent turns help resolve references; grounding mode controls whether retrieved excerpts are required.
    let stored_history: Vec<Value> = if let Some(conversation_id) = conversation_id {
        KnowledgeStore::open(&cfg.db_path)
            .and_then(|knowledge| knowledge.get_messages(conversation_id))
            .unwrap_or_default()
            .into_iter()
            .map(|message| json!({"role": message.role, "content": message.content}))
            .collect()
    } else {
        Vec::new()
    };
    let history = recent_history_messages(stored_history, query);
    let (system_prompt, prompt) = build_answer_prompts(query, context, grounding);
    let mut messages = vec![json!({
        "role": "system",
        "content": system_prompt
    })];
    messages.extend(history);
    messages.push(json!({"role": "user", "content": prompt}));
    messages
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grounding_mode_changes_the_answer_evidence_policy() {
        let (grounded_system, grounded_prompt) = build_answer_prompts(
            "Define entropy",
            "[1] Lecture notes\\nEntropy is a state function.",
            true,
        );
        assert!(grounded_system.contains("only the current retrieved excerpts"));
        assert!(grounded_prompt.contains("ONLY permitted evidence"));
        assert!(grounded_prompt.contains("[1] Lecture notes"));

        let (general_system, general_prompt) = build_answer_prompts("What is entropy?", "", false);
        assert!(general_system.contains("general knowledge and reasoning"));
        assert!(general_prompt.contains("You may use general knowledge"));
        assert!(general_prompt.contains("No matching indexed excerpts were found."));
        assert!(!general_prompt.contains("ONLY permitted evidence"));
    }

    #[test]
    fn conversation_history_excludes_the_current_user_turn_and_bounds_context() {
        let history = vec![
            json!({"role": "user", "content": "first"}),
            json!({"role": "assistant", "content": "reply"}),
            json!({"role": "user", "content": "current question"}),
        ];
        let prepared = recent_history_messages(history, "current question");
        assert_eq!(prepared.len(), 2);
        assert_eq!(prepared[0]["content"], "first");
        let long = "x".repeat(2000);
        let prepared =
            recent_history_messages(vec![json!({"role": "assistant", "content": long})], "next");
        assert_eq!(
            prepared[0]["content"].as_str().unwrap().chars().count(),
            1500
        );
    }
}
