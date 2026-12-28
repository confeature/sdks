// SPDX-License-Identifier: MIT

import XCTest

/// Base of the suites' `URLProtocol` mocks: serves a redirect the way
/// URLSession expects it, so the session's real delegate decides on it.
class RedirectingURLProtocol: URLProtocol {
    /// Finishes this load when URLSession does not follow the redirect.
    private var unfollowed: DispatchWorkItem?

    /// Reports `response` as a redirect to `target`.
    ///
    /// URLSession stops this load when it follows the redirect. When it does
    /// not, the redirect itself is the answer, delivered after a short wait.
    func serveRedirect(to target: URL, response: HTTPURLResponse) {
        var next = request
        next.url = target
        client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
        let finish = DispatchWorkItem { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
        unfollowed = finish
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5, execute: finish)
    }

    override func stopLoading() {
        unfollowed?.cancel()
        unfollowed = nil
    }
}
