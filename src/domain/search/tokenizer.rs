const STOPWORDS: &[&str] = &[
    "is", "of", "as", "at", "in", "on", "to", "by", "an", "be", "or", "it", "we", "he", "my",
    "so", "up", "no", "if", "do", "us", "am", "me", "the", "and", "for", "with", "this", "that",
    "from", "are", "was", "were", "have", "has", "had", "not", "but", "you", "your", "can", "will",
    "into", "also", "than", "then", "them", "they", "their", "there", "here", "what", "when",
    "where", "which", "while", "about", "after", "before", "between", "each", "other", "some",
    "such", "only", "same", "very", "just", "more", "most", "use", "used", "using", "its", "out",
    "all", "any", "both", "few", "how", "why", "who", "whom", "been", "being", "does", "did",
    "doing", "would", "could", "should", "may", "might", "must", "shall", "over", "under",
    "again", "further", "once", "during", "through", "above", "below", "import", "def", "return",
    "const", "let", "var", "function", "class", "true", "false", "null", "none", "void", "int",
    "str", "self", "public", "private", "static", "export", "default", "include", "endif", "ifdef",
];
fn math_alias(ch: char) -> Option<&'static str> {
    Some(match ch {
        '∫' => "integral",
        '∑' => "summation",
        '∏' => "product",
        '√' => "sqrt",
        'π' => "pi",
        'θ' | 'Θ' => "theta",
        'λ' | 'Λ' => "lambda",
        'μ' | 'Μ' => "mu",
        'σ' | 'Σ' => "sigma",
        'Δ' | 'δ' => "delta",
        '∞' => "infinity",
        '∂' => "partial",
        '∇' => "nabla",
        '≤' => "leq",
        '≥' => "geq",
        '≠' => "neq",
        '≈' => "approx",
        '×' => "times",
        '÷' => "divide",
        'α' | 'Α' => "alpha",
        'β' | 'Β' => "beta",
        'γ' | 'Γ' => "gamma",
        'ω' | 'Ω' => "omega",
        'φ' | 'Φ' => "phi",
        'ρ' | 'Ρ' => "rho",
        'ε' | 'Ε' => "epsilon",
        'η' | 'Η' => "eta",
        'τ' | 'Τ' => "tau",
        _ => return None,
    })
}
pub fn extract_raw_tokens(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut buf = String::new();
    let math_context = text.chars().any(|ch| {
        matches!(
            ch,
            '=' | '+' | '-' | '*' | '/' | '^' | '_' | '∫' | '∑' | '√' | '≤' | '≥' | '≠'
        )
    }) || text.contains("\\frac")
        || text.contains("\\sqrt")
        || text.contains("\\int");
    let flush = |buf: &mut String, out: &mut Vec<String>| {
        if buf.chars().count() >= 2 || (math_context && buf.chars().count() == 1) {
            out.push(std::mem::take(buf));
        } else {
            buf.clear();
        }
    };
    for ch in text.chars() {
        if let Some(alias) = math_alias(ch) {
            flush(&mut buf, &mut out);
            out.push(alias.to_string());
        } else if ch.is_alphanumeric() {
            for c in ch.to_lowercase() {
                buf.push(c);
            }
        } else {
            flush(&mut buf, &mut out);
        }
    }
    flush(&mut buf, &mut out);
    if math_context {
        // Short adjacent symbols often represent implicit multiplication (for
        // example, "ma" in F = ma). Keep the compound token and index its
        // individual variables as well. Avoid splitting common function names.
        const FUNCTIONS: &[&str] = &[
            "sin", "cos", "tan", "cot", "sec", "csc", "log", "ln", "exp", "max", "min",
        ];
        let mut variables = Vec::new();
        for token in &out {
            if token.chars().count() == 2
                && token.chars().all(|ch| ch.is_ascii_alphabetic())
                && !FUNCTIONS.contains(&token.as_str())
                && !matches!(token.as_str(), "pi" | "mu" | "nu")
            {
                variables.extend(token.chars().map(|ch| ch.to_string()));
            }
        }
        out.extend(variables);
    }
    out
}
pub fn tokenize_content(text: &str) -> Vec<String> {
    let raw = extract_raw_tokens(text);
    let filtered: Vec<String> = raw
        .iter()
        .filter(|t| !STOPWORDS.contains(&t.as_str()))
        .cloned()
        .collect();
    if filtered.is_empty() {
        raw
    } else {
        filtered
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn filters_stopwords_and_short_tokens() {
        assert_eq!(
            tokenize_content("The quick brown fox and a 123 diagram"),
            vec!["quick", "brown", "fox", "123", "diagram"]
        );
        assert_eq!(
            tokenize_content("The 1 kg sample of moist air is taken as the closed system at 1 bar"),
            vec!["kg", "sample", "moist", "air", "taken", "closed", "system", "bar"]
        );
    }
    #[test]
    fn falls_back_when_all_stopwords() {
        assert_eq!(tokenize_content("the and for"), vec!["the", "and", "for"]);
    }
    #[test]
    fn preserves_single_letter_variables_in_math_context() {
        let tokens = extract_raw_tokens("F = ma; x^2 + y^2 = r^2");
        for variable in ["f", "m", "a", "x", "y", "r"] {
            assert!(
                tokens.iter().any(|token| token == variable),
                "missing {variable}"
            );
        }
    }

    #[test]
    fn still_discards_single_letter_prose_tokens() {
        assert_eq!(extract_raw_tokens("a dog"), vec!["dog"]);
    }

    #[test]
    fn preserves_greek_and_math_symbols() {
        let t = extract_raw_tokens("∫ f(θ) dθ = π + √x ≥ 0");
        for s in ["integral", "theta", "pi", "sqrt", "geq"] {
            assert!(t.iter().any(|v| v == s));
        }
    }
}
