use super::http;
use std::borrow::Cow;
use tiny_http::Request;

struct AssetSpec {
    route: &'static str,
    rel_path: &'static str,
    content_type: &'static str,
    embedded: &'static str,
}

const INDEX_REL_PATH: &str = "src/frontend/index.html";
const INDEX_HTML: &str = include_str!("../../frontend/index.html");

const ASSETS: &[AssetSpec] = &[
    AssetSpec {
        route: "/assets/styles/tokens.css",
        rel_path: "src/frontend/styles/tokens.css",
        content_type: "text/css; charset=utf-8",
        embedded: include_str!("../../frontend/styles/tokens.css"),
    },
    AssetSpec {
        route: "/assets/styles/layout.css",
        rel_path: "src/frontend/styles/layout.css",
        content_type: "text/css; charset=utf-8",
        embedded: include_str!("../../frontend/styles/layout.css"),
    },
    AssetSpec {
        route: "/assets/styles/components.css",
        rel_path: "src/frontend/styles/components.css",
        content_type: "text/css; charset=utf-8",
        embedded: include_str!("../../frontend/styles/components.css"),
    },
    AssetSpec {
        route: "/assets/js/api.js",
        rel_path: "src/frontend/js/api.js",
        content_type: "application/javascript; charset=utf-8",
        embedded: include_str!("../../frontend/js/api.js"),
    },
    AssetSpec {
        route: "/assets/js/state.js",
        rel_path: "src/frontend/js/state.js",
        content_type: "application/javascript; charset=utf-8",
        embedded: include_str!("../../frontend/js/state.js"),
    },
    AssetSpec {
        route: "/assets/js/keyboard.js",
        rel_path: "src/frontend/js/keyboard.js",
        content_type: "application/javascript; charset=utf-8",
        embedded: include_str!("../../frontend/js/keyboard.js"),
    },
    AssetSpec {
        route: "/assets/js/render.js",
        rel_path: "src/frontend/js/render.js",
        content_type: "application/javascript; charset=utf-8",
        embedded: include_str!("../../frontend/js/render.js"),
    },
];

/// In debug builds, read frontend files directly from disk for instant UI
/// iteration; in release builds, serve the compile-time embedded strings.
fn load_frontend_text(rel_path: &str, embedded: &'static str) -> Cow<'static, str> {
    if cfg!(debug_assertions) {
        let disk_path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(rel_path);
        if let Ok(contents) = std::fs::read_to_string(disk_path) {
            return Cow::Owned(contents);
        }
    }
    Cow::Borrowed(embedded)
}

fn find_asset(path: &str) -> Option<&'static AssetSpec> {
    ASSETS.iter().find(|spec| spec.route == path)
}

pub(super) fn is_public_asset_path(path: &str) -> bool {
    find_asset(path).is_some()
}

pub(super) fn serve_index(request: Request, token: &str) {
    let html = load_frontend_text(INDEX_REL_PATH, INDEX_HTML);
    http::respond(
        request,
        200,
        "text/html; charset=utf-8",
        html.replace("__DSEARCH_API_TOKEN__", token),
    );
}

pub(super) fn serve_asset(request: Request, path: &str) {
    match find_asset(path) {
        Some(spec) => {
            let body = load_frontend_text(spec.rel_path, spec.embedded);
            http::respond(request, 200, spec.content_type, body.into_owned());
        }
        None => http::respond(
            request,
            404,
            "text/plain; charset=utf-8",
            "Not found".into(),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_frontend_assets_are_registered_and_non_empty() {
        assert!(INDEX_HTML.contains("__DSEARCH_API_TOKEN__"));
        assert!(INDEX_HTML.contains("type=\"module\""));
        for path in [
            "/assets/styles/tokens.css",
            "/assets/styles/layout.css",
            "/assets/styles/components.css",
            "/assets/js/api.js",
            "/assets/js/state.js",
            "/assets/js/keyboard.js",
            "/assets/js/render.js",
        ] {
            let spec = find_asset(path).expect("asset should be registered");
            let body = load_frontend_text(spec.rel_path, spec.embedded);
            assert!(!body.trim().is_empty(), "{path} should not be empty");
            if path.ends_with(".js") {
                assert!(
                    !body.contains("innerHTML"),
                    "{path} must not use unsafe innerHTML"
                );
            }
        }
        assert!(!is_public_asset_path("/assets/unknown.js"));
    }
}
