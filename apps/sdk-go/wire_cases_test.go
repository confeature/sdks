// SPDX-License-Identifier: MIT

package confeature_test

// Wire-protocol fixture suite (Go consumer).
//
// Drives sdk-go's `internal/configfetcher.Fetcher` against each case in
// `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The
// corpus is the language-agnostic contract; this file is the Go consumer
// that maps the fetcher's typed `FetchStatus` + stringly-typed
// `FetchResult.Error` onto the corpus's normalised
// `{fetched, notModified, failed}` x
// `{fetchFailed, timeout, parseFailed, invalidSdkKey}` vocabulary.
//
// See epic #146 (contract testing framework) + #148 slice 4 (this suite)
// + spec 112.
//
// Layer choice: this drives the fetcher directly (NOT the public Client),
// matching what sdk-node / sdk-browser-js / sdk-bun / sdk-deno / sdk-python
// already do — the wire-cases corpus by name tests wire behaviour, and
// the fetcher is sdk-go's wire layer. Driving the public Client would
// add poll-service indirection that the corpus does not assert.
//
// The expectation rules live in wire_case_assertions_test.go, shared with
// the live suite (wire_cases_live_test.go, #921): this file supplies only
// the hermetic transport.

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/confeature/sdks/apps/sdk-go/internal/configfetcher"
	"github.com/confeature/sdks/apps/sdk-go/internal/testutil"
)

// wireTestSDKKey configures the fetcher for a case that pins no
// given.sdkKey. It is a well-shaped legacy key, so its FR-001 path is the
// key verbatim.
const wireTestSDKKey = "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

// TestWireCorpus_UnknownFieldFails proves the strict decode fails closed:
// a `given` or `expected` field this consumer does not read is an error,
// never a silently skipped expectation (#803 FR-003).
func TestWireCorpus_UnknownFieldFails(t *testing.T) {
	for _, raw := range []string{
		`{"cases":[{"id":"x","given":{"previousEtag":null,"newKnob":1},"expected":{"outcome":"fetched"}}]}`,
		`{"cases":[{"id":"x","given":{"previousEtag":null},"expected":{"outcome":"fetched","requestQuery":"?a"}}]}`,
	} {
		var corpus wireCorpus
		if err := json.Unmarshal([]byte(raw), &corpus); err == nil {
			t.Errorf("decoding %s succeeded; want an unknown-field error", raw)
		}
	}
	var corpus wireCorpus
	known := `{"cases":[{"id":"x","given":{"previousEtag":null,"sdkKey":"k","baseUrl":"b","originScheme":"https"},` +
		`"expected":{"outcome":"fetched","requestPath":"/p","requestUrlPrefix":"b",` +
		`"downgradeTargetRequests":0,"failureReason":"insecure_redirect"}}]}`
	if err := json.Unmarshal([]byte(known), &corpus); err != nil {
		t.Errorf("decoding known fields failed: %v", err)
	}
}

// startWireOrigin serves handler on the scheme a case asks for.
func startWireOrigin(t *testing.T, scheme string, handler http.Handler) *httptest.Server {
	t.Helper()
	switch scheme {
	case "", "http":
		server := httptest.NewServer(handler)
		t.Cleanup(server.Close)
		return server
	case "https":
		return testutil.StartTLSOrigin(t, handler)
	}
	t.Fatalf("wire-cases: unsupported given.originScheme %q", scheme)
	return nil
}

// redirectLocation resolves a redirect's template for request r: an http
// target is httpTarget, an https one is the origin itself.
func redirectLocation(template string, r *http.Request, httpTarget string) string {
	authority := r.Host
	if strings.HasPrefix(template, "http://") {
		authority = httpTarget
	}
	return strings.NewReplacer("{origin}", authority, "{samePath}", r.RequestURI).Replace(template)
}

// wireOrigin plays the server side of one case: the origin, and the http
// target a redirect may name.
type wireOrigin struct {
	t          *testing.T
	c          wireCase
	body       []byte
	behavior   string
	httpTarget string

	redirectSent  atomic.Bool
	downgradeHits atomic.Int32

	// A handler goroutine writes `first` and the test goroutine reads it; on
	// the timeout case the client returns while the handler still runs, so
	// nothing else orders the two.
	mu    sync.Mutex
	first *http.Request
}

func (o *wireOrigin) firstRequest() *http.Request {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.first
}

// record keeps the first request, and reports whether r is it.
func (o *wireOrigin) record(r *http.Request) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.first != nil {
		return false
	}
	o.first = r.Clone(context.Background())
	return true
}

func (o *wireOrigin) answer(w http.ResponseWriter) {
	for k, v := range o.c.Server.Headers {
		w.Header().Set(k, v)
	}
	w.WriteHeader(o.c.Server.Status)
	if o.body != nil {
		_, _ = w.Write(o.body)
	}
}

// serveDowngradeTarget gives a valid answer, so a fetcher that follows a
// downgrade succeeds here and fails the case.
func (o *wireOrigin) serveDowngradeTarget(w http.ResponseWriter, _ *http.Request) {
	o.downgradeHits.Add(1)
	o.answer(w)
}

// serve maps server.behavior onto the mock transport (#490).
func (o *wireOrigin) serve(w http.ResponseWriter, r *http.Request) {
	first := o.record(r)
	switch o.behavior {
	case "respond":
		if redirect := o.c.Server.Redirect; redirect != nil && first {
			o.redirectSent.Store(true)
			w.Header().Set("Location", redirectLocation(redirect.Location, r, o.httpTarget))
			w.WriteHeader(redirect.Status)
			return
		}
		o.answer(w)
	case "timeout":
		// Hang until the client's timeout cancels the request: the
		// fetcher's http.Client.Timeout fires → a "Client.Timeout
		// exceeded" error → timeout class.
		<-r.Context().Done()
	case "close-mid-response":
		o.closeMidResponse(w)
	default:
		// Unrecognised behaviour — FAIL loudly, never fall through to the
		// respond path (FR-008 guard).
		o.t.Errorf("wire-cases: unsupported server.behavior %q — no adapter", o.behavior)
	}
}

// closeMidResponse drops the connection mid-body: it announces a larger
// Content-Length than it sends, then slams the socket shut. The client's body
// read returns unexpected EOF → fetchFailed (a transport failure, NOT
// parseFailed: a truncated body is not a JSON-shape error).
func (o *wireOrigin) closeMidResponse(w http.ResponseWriter) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		o.t.Errorf("ResponseWriter does not support hijacking")
		return
	}
	conn, _, err := hj.Hijack()
	if err != nil {
		o.t.Errorf("hijack: %v", err)
		return
	}
	var sb strings.Builder
	sb.WriteString("HTTP/1.1 200 OK\r\n")
	for k, v := range o.c.Server.Headers {
		sb.WriteString(k + ": " + v + "\r\n")
	}
	// Promise 4096 bytes, send a handful, then close.
	sb.WriteString("Content-Length: 4096\r\n\r\n")
	sb.WriteString(`{"p":{"s":"partial`)
	_, _ = conn.Write([]byte(sb.String()))
	_ = conn.Close()
}

// TestWireCases is the spec-112 / epic-#146 / issue-#148 wire-protocol
// contract gate for sdk-go. It MUST stay green across ALL corpus cases
// (14 as of #490, incl. the timeout + network-reset behaviour cases) —
// any drift implies a regression of the wire layer that other SDKs
// already classify correctly. Constitution Principle II (NON-NEGOTIABLE):
// fix the SDK, never mutate the corpus.
func TestWireCases(t *testing.T) {
	corpus := loadWireCorpus(t)

	// A pending case is reported by name, never dropped (1.4, #994).
	for _, p := range corpus.Pending {
		t.Run(p.ID, func(t *testing.T) {
			t.Skipf("pending (%s): this reader cannot read it yet — %s", p.Ticket, p.Reason)
		})
	}
	for _, c := range corpus.Cases {
		c := c // capture per-iteration
		t.Run(c.ID, func(t *testing.T) {
			body := resolveBody(t, c.Server)

			behavior := c.Server.Behavior
			if behavior == "" {
				behavior = "respond"
			}

			origin := &wireOrigin{t: t, c: c, body: body, behavior: behavior}
			if c.Server.Redirect != nil && behavior != "respond" {
				t.Fatalf("%s: server.redirect is defined only with behavior respond", c.ID)
			}
			httpTarget := httptest.NewServer(http.HandlerFunc(origin.serveDowngradeTarget))
			defer httpTarget.Close()
			origin.httpTarget = httpTarget.Listener.Addr().String()
			server := startWireOrigin(t, c.Given.OriginScheme, http.HandlerFunc(origin.serve))

			// The timeout case needs a short deadline so the suite stays
			// fast; every other behaviour keeps the standard 1s budget.
			requestTimeout := time.Second
			if behavior == "timeout" {
				requestTimeout = 100 * time.Millisecond
			}
			sdkKey := sdkKeyFor(c, wireTestSDKKey)
			fetcher := configfetcher.New(
				server.URL,
				sdkKey,
				"0.0.0-wire-test",
				requestTimeout,
				silentLogger{},
			)
			defer fetcher.Close()

			prevETag := ""
			if c.Given.PreviousEtag != nil {
				prevETag = *c.Given.PreviousEtag
			}
			result := fetcher.Fetch(context.Background(), prevETag)

			req := origin.firstRequest()
			if req == nil {
				t.Fatalf("the origin received no request")
			}
			// The path EXACTLY as it came over the wire — the request line's
			// target, query excluded; not req.URL.EscapedPath(), which
			// re-derives an encoding and could mask a client that sent other
			// bytes.
			path, _, _ := strings.Cut(req.RequestURI, "?")
			scheme, _, _ := strings.Cut(server.URL, ":")
			sent := sentRequest{Path: path, URL: req.RequestURI, Scheme: scheme}
			if origin.redirectSent.Load() {
				hits := int(origin.downgradeHits.Load())
				sent.DowngradeTargetRequests = &hits
			}
			if values := req.Header.Values("If-None-Match"); len(values) > 0 {
				sent.IfNoneMatch = &values[0]
			}
			assertWireCase(t, c, sdkKey, sent, result)
		})
	}
}
