// SPDX-License-Identifier: MIT

//! The config URL carries the SDK key, so after an https request the SDK
//! never sends it to an http target, whichever hop that target comes on and
//! however its scheme is written.
//!
//! The origins serve real TLS, and the HTTP client is the SDK's own with only
//! their certificates added.

mod common;

use common::raw_http::{trusting_client, Behavior, RawServer};
use confeature::Logger;
use confeature::__wire_test_api::{ConfigFetcher, FetchResult, FetchStatus};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const KEYS: [&str; 2] = [
    "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
    "configcat-sdk-1/aB3_-dE5fG7hI9jK1lM3nO/pQ5rS7tU9vW1xY3zA5bC7d",
];

#[derive(Default)]
struct RecordingLogger(Mutex<Vec<String>>);

impl RecordingLogger {
    fn push(&self, m: &str) {
        self.0.lock().unwrap().push(m.to_string());
    }
}

impl Logger for RecordingLogger {
    fn error(&self, m: &str) {
        self.push(m)
    }
    fn warning(&self, m: &str) {
        self.push(m)
    }
    fn info(&self, m: &str) {
        self.push(m)
    }
    fn debug(&self, m: &str) {
        self.push(m)
    }
}

struct Downgrade {
    name: &'static str,
    /// How many https redirects come before the http one.
    https_hops: usize,
    base_scheme: &'static str,
    target_scheme: &'static str,
}

fn redirect_to(location: String) -> Behavior {
    Behavior::Respond {
        status: 302,
        headers: vec![("Location".into(), location)],
        body: Vec::new(),
    }
}

/// The https origins of `case`, the first request's one last. Each redirects to
/// the one before it, and the first of the list to the http `target`.
async fn serve_chain(case: &Downgrade, path: &str, target: &RawServer) -> Vec<RawServer> {
    let downgrade = format!("{}://{}{path}", case.target_scheme, target.authority());
    let mut origins = vec![RawServer::start_tls(redirect_to(downgrade)).await];
    for _ in 0..case.https_hops {
        let next = format!("{}{path}", origins[origins.len() - 1].base_url);
        origins.push(RawServer::start_tls(redirect_to(next)).await);
    }
    origins
}

/// The failure is one log line that gives its reason, and neither the key nor
/// a URL.
fn assert_one_clean_line(label: &str, logger: &RecordingLogger, key: &str, target: &RawServer) {
    let lines = logger.0.lock().unwrap().clone();
    assert_eq!(lines.len(), 1, "{label}: one log line, got {lines:?}");
    assert!(
        lines[0].contains("reason=insecure_redirect"),
        "{label}: {lines:?}"
    );
    let secrets = key
        .split('/')
        .skip(1)
        .chain([key, "://", target.authority()]);
    for secret in secrets {
        assert!(!lines[0].contains(secret), "{label}: log leaks {secret:?}");
    }
}

async fn fetch_once(
    base: String,
    key: &str,
    client: reqwest::Client,
    logger: Arc<RecordingLogger>,
) -> FetchResult {
    let fetcher = ConfigFetcher::new(
        Some(base),
        key.to_string(),
        "0.0.0-test",
        None,
        Some(client),
        logger,
    )
    .expect("ConfigFetcher::new");
    fetcher.fetch(None).await
}

async fn assert_refused(case: &Downgrade, key: &str) {
    let label = format!("{} / {}", case.name, &key[..15]);
    let path = format!("/configuration-files/{key}/config_v6.json");
    // A valid answer: a client that followed the downgrade would succeed.
    let mut target = RawServer::start(Behavior::Respond {
        status: 200,
        headers: Vec::new(),
        body: br#"{"f":{}}"#.to_vec(),
    })
    .await;
    let mut origins = serve_chain(case, &path, &target).await;

    let first = &origins[origins.len() - 1];
    let base = format!("{}://{}", case.base_scheme, first.authority());
    let client = trusting_client(Duration::from_secs(5), &origins.iter().collect::<Vec<_>>());
    let logger = Arc::new(RecordingLogger::default());
    let result = fetch_once(base, key, client, logger.clone()).await;

    let http_requests = target.requests().len();
    assert!(
        http_requests == 0,
        "{label}: requests to the http target: expected 0, got {http_requests}"
    );
    assert_eq!(result.status, FetchStatus::Failed, "{label}");
    assert_eq!(
        result.error.as_deref(),
        Some("insecure_redirect"),
        "{label}"
    );
    assert!(
        result.body.is_none(),
        "{label}: a refused fetch has no body"
    );
    for origin in &mut origins {
        assert_eq!(origin.requests().len(), 1, "{label}: requests per origin");
    }
    assert_one_clean_line(&label, &logger, key, &target);
}

#[tokio::test(flavor = "current_thread")]
async fn a_redirect_from_https_to_http_is_never_sent() {
    let cases = [
        Downgrade {
            name: "first hop",
            https_hops: 0,
            base_scheme: "https",
            target_scheme: "http",
        },
        Downgrade {
            name: "https then https then http",
            https_hops: 1,
            base_scheme: "https",
            target_scheme: "http",
        },
        Downgrade {
            name: "upper-case target scheme",
            https_hops: 0,
            base_scheme: "https",
            target_scheme: "HTTP",
        },
        Downgrade {
            name: "upper-case base scheme",
            https_hops: 0,
            base_scheme: "HTTPS",
            target_scheme: "http",
        },
    ];
    for case in &cases {
        for key in KEYS {
            assert_refused(case, key).await;
        }
    }
}
