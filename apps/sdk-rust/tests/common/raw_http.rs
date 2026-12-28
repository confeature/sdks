// SPDX-License-Identifier: MIT

//! A raw-TCP HTTP/1.1 server for wire tests (#803).
//!
//! It records each request head exactly as the bytes arrived — the
//! request line's target is never parsed, decoded or normalised — so a
//! test compares the path the SDK put ON THE WIRE, not a mock's parsed
//! view of it (`url::Url` may re-encode, wiremock re-parses).
//!
//! Every accepted connection is recorded and answered with the same
//! [`Behavior`]; [`RawServer::requests`] returns them all, so a test can
//! also assert how many requests the SDK issued.
//!
//! [`RawServer::start_tls`] serves the same over https, with a certificate
//! made for that server; [`trusting_client`] builds the SDK's own HTTP client
//! with that certificate added to its trusted roots.

#![allow(dead_code)]

use confeature::__wire_test_api::default_client_builder;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_rustls::rustls::crypto::ring;
use tokio_rustls::rustls::pki_types::PrivateKeyDer;
use tokio_rustls::rustls::ServerConfig;
use tokio_rustls::TlsAcceptor;

/// One request head as received.
#[derive(Debug, Clone)]
pub struct RawRequest {
    /// The request line, verbatim (`GET <target> HTTP/1.1`).
    pub request_line: String,
    /// Header lines, names and values trimmed, in arrival order.
    pub headers: Vec<(String, String)>,
}

impl RawRequest {
    /// The request-target, verbatim (second token of the request line).
    pub fn target(&self) -> &str {
        self.request_line.split(' ').nth(1).unwrap_or("")
    }

    /// The raw path: the request-target up to the first `?`.
    pub fn path(&self) -> &str {
        let target = self.target();
        target.split('?').next().unwrap_or(target)
    }

    /// First header named `name` (case-insensitive).
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(n, _)| n.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

/// How the server answers every connection.
#[derive(Debug, Clone)]
pub enum Behavior {
    /// A complete response, then the connection closes.
    Respond {
        status: u16,
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    },
    /// Never answer; hold the connection open.
    Hang,
    /// Promise `body.len() + 4096` bytes, send the first 16, close.
    CloseMidBody {
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    },
}

pub struct RawServer {
    pub base_url: String,
    /// The certificate an https client must trust; `None` over http.
    certificate: Option<reqwest::Certificate>,
    rx: mpsc::UnboundedReceiver<RawRequest>,
    handle: tokio::task::JoinHandle<()>,
}

impl RawServer {
    /// Serves `behavior` over http.
    pub async fn start(behavior: Behavior) -> Self {
        Self::serve_on("http", None, behavior).await
    }

    /// Serves `behavior` over https.
    pub async fn start_tls(behavior: Behavior) -> Self {
        Self::serve_on("https", Some(make_identity()), behavior).await
    }

    async fn serve_on(scheme: &str, tls: Option<TlsIdentity>, behavior: Behavior) -> Self {
        let (acceptor, certificate) = tls.unzip();
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind raw listener");
        let address = listener.local_addr().expect("local_addr");
        let base_url = format!("{scheme}://{address}");
        let (tx, rx) = mpsc::unbounded_channel();
        let handle = tokio::spawn(async move {
            while let Ok((socket, _)) = listener.accept().await {
                let tx = tx.clone();
                let behavior = behavior.clone();
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let Some(acceptor) = acceptor else {
                        return serve(socket, tx, behavior).await;
                    };
                    // A failed handshake carries no request to record; the
                    // client under test reports it as a failed fetch.
                    if let Ok(socket) = acceptor.accept(socket).await {
                        serve(socket, tx, behavior).await;
                    }
                });
            }
        });
        Self {
            base_url,
            certificate,
            rx,
            handle,
        }
    }

    /// The scheme this server is served on.
    pub fn scheme(&self) -> &str {
        self.base_url.split("://").next().unwrap_or("")
    }

    /// The host and port this server listens on.
    pub fn authority(&self) -> &str {
        self.base_url.split("://").nth(1).unwrap_or("")
    }

    /// Every request head received so far.
    pub fn requests(&mut self) -> Vec<RawRequest> {
        let mut out = Vec::new();
        while let Ok(r) = self.rx.try_recv() {
            out.push(r);
        }
        out
    }
}

impl Drop for RawServer {
    fn drop(&mut self) {
        self.handle.abort();
    }
}

/// Accepts TLS with one certificate, and that certificate for the client.
type TlsIdentity = (TlsAcceptor, reqwest::Certificate);

/// A self-signed identity for 127.0.0.1. Its key exists only in this process.
// ring is deprecated for its lack of post-quantum algorithms, which a loopback
// test does not need.
#[allow(deprecated)]
fn make_identity() -> TlsIdentity {
    let made = rcgen::generate_simple_self_signed(vec!["127.0.0.1".to_string()])
        .expect("make a test certificate");
    let certificate =
        reqwest::Certificate::from_der(made.cert.der()).expect("read the test certificate");
    let key = PrivateKeyDer::Pkcs8(made.key_pair.serialize_der().into());
    // The provider is named: several may be compiled into a test binary.
    let config = ServerConfig::builder_with_provider(Arc::new(ring::default_provider()))
        .with_safe_default_protocol_versions()
        .expect("TLS versions")
        .with_no_client_auth()
        .with_single_cert(vec![made.cert.der().clone()], key)
        .expect("TLS server config");
    (TlsAcceptor::from(Arc::new(config)), certificate)
}

/// The SDK's own HTTP client, trusting the certificates of `servers` as well.
/// Everything else, the redirect policy included, is what the SDK ships.
pub fn trusting_client(timeout: Duration, servers: &[&RawServer]) -> reqwest::Client {
    // rustls is the TLS stack the crate ships with; a dev-dependency also
    // compiles native-tls into reqwest, which would otherwise win here.
    let shipped = default_client_builder(timeout).use_rustls_tls();
    servers
        .iter()
        .filter_map(|server| server.certificate.clone())
        .fold(shipped, |builder, certificate| {
            builder.add_root_certificate(certificate)
        })
        .build()
        .expect("build the trusting client")
}

fn push_headers(head: &mut String, headers: &[(String, String)]) {
    for (k, v) in headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
}

/// The head of a complete answer, up to its blank line.
fn respond_head(status: u16, headers: &[(String, String)], body_len: usize) -> String {
    let reason = reqwest::StatusCode::from_u16(status)
        .ok()
        .and_then(|s| s.canonical_reason())
        .unwrap_or("Status");
    let mut head = format!("HTTP/1.1 {status} {reason}\r\n");
    push_headers(&mut head, headers);
    // A 304 carries no body; everything else is length-delimited.
    if status != 304 {
        head.push_str(&format!("Content-Length: {body_len}\r\n"));
    }
    head.push_str("Connection: close\r\n\r\n");
    head
}

async fn serve<S>(mut socket: S, tx: mpsc::UnboundedSender<RawRequest>, behavior: Behavior)
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let Some(request) = read_head(&mut socket).await else {
        return;
    };
    // Recorded BEFORE answering: once the client has a response (or gave
    // up), the request is already in the channel.
    let _ = tx.send(request);
    match behavior {
        Behavior::Respond {
            status,
            headers,
            body,
        } => {
            let head = respond_head(status, &headers, body.len());
            let _ = socket.write_all(head.as_bytes()).await;
            if status != 304 {
                let _ = socket.write_all(&body).await;
            }
            let _ = socket.flush().await;
            let _ = socket.shutdown().await;
        }
        Behavior::Hang => {
            tokio::time::sleep(Duration::from_secs(5)).await;
        }
        Behavior::CloseMidBody { headers, body } => {
            let mut head = String::from("HTTP/1.1 200 OK\r\n");
            push_headers(&mut head, &headers);
            head.push_str(&format!("Content-Length: {}\r\n\r\n", body.len() + 4096));
            let _ = socket.write_all(head.as_bytes()).await;
            let _ = socket.write_all(&body[..body.len().min(16)]).await;
            let _ = socket.flush().await;
            // Dropping the socket closes it before the promised bytes land.
        }
    }
}

/// Reads up to the blank line ending the head. The bytes are kept as
/// received; only the split into lines happens here.
async fn read_head<S: AsyncRead + Unpin>(socket: &mut S) -> Option<RawRequest> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") {
        let n = socket.read(&mut chunk).await.ok()?;
        if n == 0 || buf.len() > 64 * 1024 {
            return None;
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    let end = buf.windows(4).position(|w| w == b"\r\n\r\n")?;
    // Lossy: a non-ASCII byte shows up as U+FFFD and fails a path check
    // loudly instead of hiding the request.
    let head = String::from_utf8_lossy(&buf[..end]).into_owned();
    let mut lines = head.split("\r\n");
    let request_line = lines.next()?.to_string();
    let headers = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(n, v)| (n.trim().to_string(), v.trim().to_string()))
        .collect();
    Some(RawRequest {
        request_line,
        headers,
    })
}
