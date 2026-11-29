use crate::config::WebConfig;
use glob::{MatchOptions, Pattern};
use url::Url;

pub(super) const BUILTIN_EXCLUDED_DOMAINS: &[&str] = &[
    "paypal.com",
    "stripe.com",
    "chase.com",
    "bankofamerica.com",
    "wellsfargo.com",
    "accounts.google.com",
    "login.microsoftonline.com",
];

pub(super) const BUILTIN_EXCLUDED_PATTERNS: &[&str] = &[
    "*://*/login*",
    "*://*/signin*",
    "*://*/checkout*",
    "*://*/payment*",
    "*://*/account*",
    "*://*/settings*",
];

pub(super) fn normalize_http_url(raw: &str) -> std::result::Result<String, &'static str> {
    let mut parsed =
        Url::parse(raw.trim()).map_err(|_| "URL must be an absolute HTTP or HTTPS URL")?;
    if !matches!(parsed.scheme(), "http" | "https")
        || parsed.host_str().is_none()
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("only HTTP and HTTPS URLs without embedded credentials are supported");
    }
    parsed.set_fragment(None);
    Ok(parsed.to_string())
}

pub(super) fn normalized_domain(raw: &str) -> Option<String> {
    let value = raw
        .trim()
        .trim_start_matches('.')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if value.is_empty() || value.contains('/') || value.contains('*') || value.contains(':') {
        return None;
    }
    let parsed = Url::parse(&format!("http://{value}/")).ok()?;
    let host = parsed.host_str()?.to_ascii_lowercase();
    (host == value).then_some(host)
}

pub(super) fn url_domain_matches(url: &str, domain: &str) -> bool {
    let host = Url::parse(url)
        .ok()
        .and_then(|value| value.host_str().map(str::to_ascii_lowercase));
    match (host, normalized_domain(domain)) {
        (Some(host), Some(domain)) => host == domain || host.ends_with(&format!(".{domain}")),
        _ => false,
    }
}

pub(super) fn url_matches_patterns(url: &str, patterns: &[String]) -> bool {
    let parsed = match Url::parse(url) {
        Ok(parsed) => parsed,
        Err(_) => return false,
    };
    let options = MatchOptions {
        case_sensitive: false,
        require_literal_leading_dot: false,
        require_literal_separator: true,
    };

    let matches = |candidate: &str, pattern: &str| {
        Pattern::new(pattern)
            .map(|compiled| compiled.matches_with(candidate, options))
            .unwrap_or(false)
    };

    patterns
        .iter()
        .filter_map(|pattern| {
            let pattern = pattern.trim();
            if pattern.is_empty() {
                return None;
            }

            // URL patterns are matched by component. In particular, a path wildcard
            // must not consume a slash into a different path segment, while query
            // strings must not make an otherwise matching path fail.
            let (scheme_pattern, remainder) = match pattern.split_once("://") {
                Some(parts) => parts,
                None => return Some(matches(url, pattern)),
            };
            let (authority_pattern, path_pattern) = remainder
                .split_once('/')
                .map(|(authority, path)| (authority, Some(format!("/{path}"))))
                .unwrap_or((remainder, None));

            let host = parsed.host_str()?;
            let authority = match parsed.port() {
                Some(port) => format!("{host}:{port}"),
                None => host.to_string(),
            };

            let scheme_matches = matches!(parsed.scheme(), "http" | "https")
                && matches(parsed.scheme(), scheme_pattern);
            let authority_matches = matches(&authority, authority_pattern);
            let path_matches = match path_pattern {
                None => true,
                Some(path_pattern) => {
                    let (path_glob, query_glob) = path_pattern
                        .split_once('?')
                        .map(|(path, query)| (path, Some(query)))
                        .unwrap_or((&path_pattern, None));
                    let path = parsed.path();
                    // Match the complete path first. If a trailing wildcard is
                    // intended to cover a route, also test each segment boundary.
                    // This makes "/checkout*" cover "/checkout/order" without
                    // allowing it to match unrelated paths such as "/blog/checkout".
                    let path_matches = matches(path, path_glob)
                        || path
                            .match_indices('/')
                            .skip(1)
                            .any(|(index, _)| matches(&path[..index], path_glob));
                    let query_matches = query_glob
                        .map(|query_glob| matches(parsed.query().unwrap_or(""), query_glob))
                        .unwrap_or(true);
                    path_matches && query_matches
                }
            };

            Some(scheme_matches && authority_matches && path_matches)
        })
        .any(|matched| matched)
}

pub(super) fn web_rule_decision(web: &WebConfig, url: &str) -> std::result::Result<String, String> {
    let normalized = normalize_http_url(url).map_err(str::to_string)?;
    if BUILTIN_EXCLUDED_DOMAINS
        .iter()
        .any(|domain| url_domain_matches(&normalized, domain))
        || web
            .exclude_domains
            .iter()
            .any(|domain| url_domain_matches(&normalized, domain))
    {
        return Err("domain is excluded".into());
    }
    if !web.allow_domains.is_empty()
        && !web
            .allow_domains
            .iter()
            .any(|domain| url_domain_matches(&normalized, domain))
    {
        return Err("domain is not in the allow list".into());
    }
    let builtin_patterns: Vec<String> = BUILTIN_EXCLUDED_PATTERNS
        .iter()
        .map(|value| (*value).to_string())
        .collect();
    if url_matches_patterns(&normalized, &builtin_patterns)
        || url_matches_patterns(&normalized, &web.exclude_patterns)
    {
        return Err("URL matches an excluded pattern".into());
    }
    Ok(normalized)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_normalization_removes_fragments_and_default_ports() {
        assert_eq!(
            normalize_http_url("HTTPS://Example.COM:443/article#section").unwrap(),
            "https://example.com/article"
        );
        assert!(normalize_http_url("file:///etc/passwd").is_err());
        assert!(normalize_http_url("https://user:pass@example.com/").is_err());
    }

    #[test]
    fn domain_rules_match_only_exact_hosts_and_subdomains() {
        assert!(url_domain_matches(
            "https://blog.example.com/post",
            "example.com"
        ));
        assert!(url_domain_matches(
            "https://example.com/post",
            "example.com"
        ));
        assert!(!url_domain_matches(
            "https://notexample.com/post",
            "example.com"
        ));
    }

    #[test]
    fn empty_patterns_do_not_exclude_every_url_and_globs_match_paths() {
        assert!(!url_matches_patterns("https://example.com/article", &[]));
        assert!(!url_matches_patterns(
            "https://example.com/article",
            &["".into()]
        ));
        assert!(url_matches_patterns(
            "https://example.com/login?next=/home",
            &["*://*/login*".into()]
        ));
        assert!(!url_matches_patterns(
            "https://example.com/blog/login-tips",
            &["*://*/login*".into()]
        ));
    }

    #[test]
    fn web_rules_respect_allow_and_exclude_lists() {
        let mut web = WebConfig::default();
        web.exclude_domains.clear();
        web.exclude_patterns.clear();
        web.allow_domains = vec!["example.com".into()];
        assert!(web_rule_decision(&web, "https://blog.example.com/post").is_ok());
        assert!(web_rule_decision(&web, "https://other.test/post").is_err());
        web.exclude_domains.push("private.example.com".into());
        assert!(web_rule_decision(&web, "https://private.example.com/post").is_err());
        assert!(web_rule_decision(&web, "https://www.paypal.com/login").is_err());
        assert!(web_rule_decision(&web, "https://example.com/checkout/order").is_err());
    }
}
