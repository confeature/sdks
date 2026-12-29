// SPDX-License-Identifier: MIT

package testutil

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

// StartTLSOrigin serves handler over https and makes http.DefaultTransport
// trust its certificate until the test ends, so the test must not run in
// parallel with another one.
func StartTLSOrigin(t *testing.T, handler http.Handler) *httptest.Server {
	t.Helper()
	server := httptest.NewTLSServer(handler)
	previous := http.DefaultTransport
	http.DefaultTransport = server.Client().Transport
	t.Cleanup(func() {
		http.DefaultTransport = previous
		server.Close()
	})
	return server
}
