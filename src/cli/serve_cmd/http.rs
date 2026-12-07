use crate::config::AppConfig;
use serde_json::Value;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::process::Command;
use tiny_http::{Header, Method, Request, Response, StatusCode};

fn header(name: &str, value: &str) -> Header {
    Header::from_bytes(name.as_bytes(), value.as_bytes()).expect("valid static HTTP header")
}

pub(super) fn respond(request: Request, status: u16, content_type: &str, body: String) {
    let origin = request
        .headers()
        .iter()
        .find(|item| item.field.equiv("Origin"))
        .map(|item| item.value.as_str().to_string());
    let mut response = Response::from_string(body)
        .with_status_code(StatusCode(status))
        .with_header(header("Content-Type", content_type))
        .with_header(header("Cache-Control", "no-store"));
    if let Some(origin) = origin.filter(|value| {
        value.starts_with("http://localhost:")
            || value.starts_with("http://127.0.0.1:")
            || value.starts_with("http://[::1]:")
    }) {
        response = response
            .with_header(header("Access-Control-Allow-Origin", &origin))
            .with_header(header(
                "Access-Control-Allow-Methods",
                "GET, POST, PATCH, DELETE, OPTIONS",
            ))
            .with_header(header(
                "Access-Control-Allow-Headers",
                "Content-Type, Authorization",
            ))
            .with_header(header("Vary", "Origin"));
    }
    let _ = request.respond(response);
}

pub(super) fn json(request: Request, status: u16, value: Value) {
    respond(
        request,
        status,
        "application/json; charset=utf-8",
        value.to_string(),
    );
}

pub(super) fn read_body(request: &mut Request) -> std::io::Result<String> {
    let mut body = String::new();
    request
        .as_reader()
        .take(12 * 1024 * 1024)
        .read_to_string(&mut body)?;
    Ok(body)
}

pub(super) fn api_token(cfg: &AppConfig) -> std::io::Result<String> {
    fs::create_dir_all(&cfg.state_dir)?;
    let path = cfg.state_dir.join("dsearch-api-token");
    if path.exists() {
        let token = fs::read_to_string(path)?.trim().to_string();
        if token.len() != 64 || !token.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "stored API token is invalid; remove dsearch-api-token and restart dsearch",
            ));
        }
        return Ok(token);
    }
    let mut bytes = [0u8; 32];
    OpenOptions::new()
        .read(true)
        .open("/dev/urandom")?
        .read_exact(&mut bytes)?;
    let token: String = bytes.iter().map(|byte| format!("{byte:02x}")).collect();
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)?;
    file.write_all(token.as_bytes())?;
    file.write_all(b"\n")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    }
    Ok(token)
}

pub(super) fn constant_time_eq(left: &str, right: &str) -> bool {
    let a = left.as_bytes();
    let b = right.as_bytes();
    let mut difference = a.len() ^ b.len();
    for index in 0..a.len().max(b.len()) {
        difference |=
            (a.get(index).copied().unwrap_or(0) ^ b.get(index).copied().unwrap_or(0)) as usize;
    }
    difference == 0
}

pub(super) fn request_security_error(
    request: &Request,
    bind_address: &str,
    token: &str,
) -> Option<(u16, &'static str)> {
    let header_value = |name: &str| {
        request
            .headers()
            .iter()
            .find(|item| {
                item.field
                    .as_str()
                    .as_bytes()
                    .eq_ignore_ascii_case(name.as_bytes())
            })
            .map(|item| item.value.as_str())
    };

    let port = bind_address
        .rsplit_once(':')
        .map(|(_, port)| port)
        .unwrap_or("");
    let host = header_value("Host");
    let valid_host = host
        .map(|value| {
            let value = value.trim().to_ascii_lowercase();
            value == bind_address.to_ascii_lowercase()
                || value == format!("localhost:{port}")
                || value == format!("127.0.0.1:{port}")
                || value == format!("[::1]:{port}")
        })
        .unwrap_or(false);
    if !valid_host {
        return Some((400, "invalid Host header"));
    }

    if let Some(origin) = header_value("Origin") {
        let origin = origin.trim().trim_end_matches('/');
        let valid_origin = origin == format!("http://localhost:{port}")
            || origin == format!("http://127.0.0.1:{port}")
            || origin == format!("http://[::1]:{port}");
        if !valid_origin {
            return Some((403, "request Origin is not allowed"));
        }
    }

    if request.method() == &Method::Options {
        return None;
    }
    let path = request.url().split('?').next().unwrap_or("/");
    let is_public_get = request.method() == &Method::Get && path == "/api/health";
    if !is_public_get {
        let authorization = header_value("Authorization").unwrap_or("");
        let supplied = authorization.strip_prefix("Bearer ").unwrap_or("");
        if !constant_time_eq(supplied, token) {
            return Some((401, "missing or invalid API token"));
        }
    }

    let is_mutating = request.method() == &Method::Post
        || request.method() == &Method::Put
        || request.method() == &Method::Patch
        || request.method() == &Method::Delete;
    if is_mutating {
        let content_type = header_value("Content-Type").unwrap_or("");
        if !content_type
            .to_ascii_lowercase()
            .starts_with("application/json")
        {
            return Some((415, "mutating API requests must use application/json"));
        }
    }
    None
}

pub(super) fn decode_query_component(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => {
                decoded.push(b' ');
                index += 1;
            }
            b'%' if index + 2 < bytes.len() => {
                let hex = |byte: u8| match byte {
                    b'0'..=b'9' => Some(byte - b'0'),
                    b'a'..=b'f' => Some(byte - b'a' + 10),
                    b'A'..=b'F' => Some(byte - b'A' + 10),
                    _ => None,
                };
                if let (Some(high), Some(low)) = (hex(bytes[index + 1]), hex(bytes[index + 2])) {
                    decoded.push((high << 4) | low);
                    index += 3;
                } else {
                    decoded.push(bytes[index]);
                    index += 1;
                }
            }
            byte => {
                decoded.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

pub(super) fn query_parameter(url: &str, name: &str) -> Option<String> {
    url.split_once('?')?
        .1
        .split('&')
        .filter_map(|pair| pair.split_once('='))
        .find_map(|(key, value)| {
            (decode_query_component(key) == name).then(|| decode_query_component(value))
        })
}

pub(super) fn run_cli(args: &[&str]) -> std::io::Result<std::process::Output> {
    let executable = std::env::current_exe()?;
    Command::new(executable).args(args).output()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_spaces_unicode_and_reserved_query_characters() {
        assert_eq!(
            decode_query_component("throttling+device%3F+%E2%9C%93"),
            "throttling device? ✓"
        );
    }

    #[test]
    fn finds_query_parameter_without_consuming_following_parameters() {
        assert_eq!(
            query_parameter("/api/search?kind=all&q=throttling%20device&limit=10", "q").as_deref(),
            Some("throttling device")
        );
    }

    #[test]
    fn missing_query_parameter_is_none() {
        assert_eq!(query_parameter("/api/search?limit=10", "q"), None);
    }

    #[test]
    fn api_token_comparison_requires_exact_secret_match() {
        assert!(constant_time_eq("0123456789abcdef", "0123456789abcdef"));
        assert!(!constant_time_eq("0123456789abcdef", "0123456789abcdeg"));
        assert!(!constant_time_eq("", "0123456789abcdef"));
    }
}
