// SPDX-License-Identifier: MIT

//! Wire-protocol fixture suite (Rust consumer).
//!
//! Drives sdk-rust's `internal::config_fetcher::ConfigFetcher` (exposed
//! via the `#[doc(hidden)]` `confeature::__wire_test_api` re-export)
//! against each case in
//! `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The
//! corpus is the language-agnostic contract; this file is the Rust
//! consumer that maps the fetcher's typed `FetchStatus` + stringly-
//! typed `FetchResult.error` onto the corpus's normalised
//! `{fetched, notModified, failed}` x `{fetchFailed, timeout,
//! parseFailed, invalidSdkKey}` vocabulary — the same mapping
//! sdk-node / sdk-browser-js / sdk-bun / sdk-deno / sdk-python / sdk-go
//! already conform to.
//!
//! Layer choice: this drives the fetcher directly (NOT the public
//! `Client`), matching what the five JS-family consumers + sdk-python +
//! sdk-go already do — the wire-cases corpus by name tests wire
//! behaviour, and the fetcher is sdk-rust's wire layer. Driving the
//! public `Client` would add poll-service indirection (cache writes,
//! AutoPoll ticker hooks) that the corpus does not assert.
//!
//! See epic #146 (contract testing framework) + #148 slice 5 + spec 112.
//!
//! The expectation rules live in `common::wire_case`, shared with the live
//! suite (`tests/wire_cases_live.rs`, #921): this file supplies only the
//! hermetic transport.

mod common;

use common::raw_http::{trusting_client, Behavior, RawServer};
use common::wire_case::{
    assert_wire_case, load_corpus, request_path_for, resolve_body, rust_error_to_class,
    sdk_key_for, SentRequest, WireCase, WireRedirect,
};
use confeature::__wire_test_api::{ConfigFetcher, FetchResult};
use confeature::{LogFacadeLogger, LogLevel};
use std::sync::Arc;
use std::time::Duration;

const WIRE_TEST_SDK_KEY: &str =
    "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

/// The error-class mapping fails closed (#921, as sdk-ruby/sdk-php did in
/// #920): a missing or unknown reason matches no corpus class, so it can
/// never pass a fetchFailed case by default.
#[test]
fn error_mapping_fails_closed() {
    assert_eq!(rust_error_to_class(None), "unmapped:None");
    assert_eq!(
        rust_error_to_class(Some("something_new")),
        "unmapped:Some(\"something_new\")"
    );
    for reason in [
        "connect_error",
        "body_read_failed",
        "request_error",
        "insecure_redirect",
        "HTTP 503",
    ] {
        assert_eq!(rust_error_to_class(Some(reason)), "fetchFailed", "{reason}");
    }
    assert_eq!(rust_error_to_class(Some("HTTP 403")), "invalidSdkKey");
    assert_eq!(rust_error_to_class(Some("timeout")), "timeout");
}

// ---------------------------------------------------------------------
// Test driver. Each case lands as a sub-assertion under a single
// `#[tokio::test]` driver (mirrors `parity_corpus.rs`'s pattern — Rust's
// integration test runner doesn't surface dynamically-named tests with
// the ergonomics of Go's `t.Run` / pytest's parametrise). Each case runs in
// its own task: a failing case is reported by id and the others still run.
// ---------------------------------------------------------------------
#[tokio::test(flavor = "current_thread")]
async fn wire_cases_conformance() {
    let mut failed = Vec::new();
    for case in load_corpus().cases {
        let id = case.id.clone();
        match tokio::spawn(async move { run_case(&case).await }).await {
            Ok(()) => eprintln!("wire case {id}: ok"),
            Err(_) => {
                eprintln!("wire case {id}: FAILED");
                failed.push(id);
            }
        }
    }
    assert!(
        failed.is_empty(),
        "failing wire cases (each one's panic is printed above): {}",
        failed.join(", ")
    );
}

/// Starts the server a redirect points at, giving `behavior`'s valid answer:
/// a client that follows a downgrade succeeds there and fails the case.
/// Returns it with the redirect the origin must answer.
async fn start_redirect_target(
    redirect: &WireRedirect,
    same_path: &str,
    behavior: Behavior,
) -> (RawServer, Behavior) {
    let target = match redirect.location.split("://").next() {
        Some("http") => RawServer::start(behavior).await,
        Some("https") => RawServer::start_tls(behavior).await,
        _ => panic!("unsupported redirect location {:?}", redirect.location),
    };
    let location = redirect
        .location
        .replace("{origin}", target.authority())
        .replace("{samePath}", same_path);
    let answer = Behavior::Respond {
        status: redirect.status,
        headers: vec![("Location".into(), location)],
        body: Vec::new(),
    };
    (target, answer)
}

/// Serves `behavior` on the scheme a case asks for.
async fn start_origin(case: &WireCase, behavior: Behavior) -> RawServer {
    match case.given.origin_scheme.as_deref() {
        None | Some("http") => RawServer::start(behavior).await,
        Some("https") => RawServer::start_tls(behavior).await,
        Some(other) => panic!("case {:?}: unsupported originScheme {other:?}", case.id),
    }
}

/// Runs one case and judges it.
///
/// Every behaviour runs on the raw-TCP server of `common::raw_http`, which
/// records the request line AS RECEIVED: the request-side assertions see
/// the bytes the SDK put on the wire, never a mock's parsed or re-encoded
/// view of them (#803 — `expected.requestPath` is compared byte for byte).
async fn run_case(case: &WireCase) {
    let (answer, request_timeout) = behavior_for(case);
    let sdk_key = sdk_key_for(case, WIRE_TEST_SDK_KEY);
    let (mut target, origin_answer) = match &case.server.redirect {
        None => (None, answer),
        Some(redirect) => {
            assert!(
                matches!(answer, Behavior::Respond { .. }),
                "case {:?}: server.redirect is defined only with behavior respond",
                case.id
            );
            let path = request_path_for(case, sdk_key);
            let (target, redirected) = start_redirect_target(redirect, &path, answer).await;
            (Some(target), redirected)
        }
    };
    let mut server = start_origin(case, origin_answer).await;

    // Over https the client must trust the test certificates; any other case
    // runs on the client the fetcher builds for itself.
    let servers: Vec<&RawServer> = std::iter::once(&server).chain(&target).collect();
    let client = (server.scheme() == "https").then(|| trusting_client(request_timeout, &servers));
    let fetcher = ConfigFetcher::new(
        Some(server.base_url.clone()),
        sdk_key.to_string(),
        "0.0.0-wire-test",
        Some(request_timeout),
        client,
        Arc::new(LogFacadeLogger::new(LogLevel::Off)),
    )
    .expect("ConfigFetcher::new");

    let prev_etag = case.given.previous_etag.as_deref();
    let result: FetchResult = fetcher.fetch(prev_etag).await;

    let requests = server.requests();
    assert_eq!(
        requests.len(),
        1,
        "case {:?}: the origin MUST receive exactly one HTTP request (got {:?})",
        case.id,
        requests
    );
    let raw = &requests[0];
    let sent = SentRequest {
        path: raw.path(),
        url: raw.target(),
        if_none_match: raw.header("if-none-match"),
        scheme: server.scheme(),
        downgrade_target_requests: target
            .as_mut()
            .filter(|target| target.scheme() == "http")
            .map(|target| target.requests().len()),
    };
    assert_wire_case(case, sdk_key, &sent, &result);
}

/// Dispatches on `server.behavior` (#590), mirroring sdk-go's switch
/// (commit a804507): absent / "respond" serves the case's response,
/// "timeout" never answers, "close-mid-response" drops the connection
/// mid-body; anything else FAILS loudly (never falls through to respond —
/// FR-008 guard).
///
/// Returns how the server that gives the case's answer acts, and the client
/// timeout that goes with it.
fn behavior_for(case: &WireCase) -> (Behavior, Duration) {
    let body = resolve_body(case).unwrap_or_default();
    let headers: Vec<(String, String)> = case
        .server
        .headers
        .iter()
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    let behavior = case.server.behavior.as_deref().unwrap_or("respond");
    match behavior {
        "respond" => (
            Behavior::Respond {
                status: case.server.status,
                headers,
                body,
            },
            Duration::from_secs(1),
        ),
        // A short deadline keeps the suite fast.
        "timeout" => (Behavior::Hang, Duration::from_millis(200)),
        // A truncated body is a transport failure → fetchFailed, NOT
        // parseFailed. Mirrors sdk-go's hijack path.
        "close-mid-response" => (
            Behavior::CloseMidBody { headers, body },
            Duration::from_secs(1),
        ),
        other => panic!(
            "case {:?}: unsupported server.behavior {:?} — no adapter (never \
             fall through to respond)",
            case.id, other
        ),
    }
}
