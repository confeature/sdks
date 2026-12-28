// SPDX-License-Identifier: MIT

import XCTest

@testable import Confeature

/// The fetcher's redirect rules: after an `https` request, a redirect to any
/// other scheme is never requested, and a redirect to `https` is followed.
///
/// The session is the one the SDK makes, with ``MockURLProtocol`` below it,
/// so its real delegate decides on each redirect.
final class ConfigFetcherRedirectTests: XCTestCase {
    private static let sdkKey = "configcat-sdk-1/aB3_-dE5fG7hI9jK1lM3nO/pQ5rS7tU9vW1xY3zA5bC7d"

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private static func mockConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.timeoutIntervalForRequest = 10
        return config
    }

    /// Redirects request number n to `hops[n]`, answers the request after the
    /// last hop with a valid config, and returns the URLs requested.
    private func fetch(
        from baseURL: String = "https://cdn.example", through hops: [String],
        logger: Logger = NoOpLogger()
    ) async -> (result: ConfigFetcher.FetchResult, requested: [URL]) {
        var requested: [URL] = []
        MockURLProtocol.handler = { request in
            let hop = requested.count
            requested.append(request.url!)
            guard hop < hops.count else {
                return MockResponse(statusCode: 200, headers: ["ETag": "v1"], body: "{\"f\": {}}")
            }
            return MockResponse(
                statusCode: 302, headers: ["Location": hops[hop]], body: "",
                redirectTarget: URL(string: hops[hop], relativeTo: request.url)?.absoluteURL)
        }
        let session = ConfigFetcher.makeSession(configuration: Self.mockConfiguration())
        defer { session.finishTasksAndInvalidate() }
        let fetcher = ConfigFetcher(
            sdkKey: Self.sdkKey, version: "0.1.0", baseURL: baseURL, session: session,
            logger: logger)
        let result = await fetcher.fetch(previousETag: nil)
        return (result, requested)
    }

    func testARedirectFromHTTPSToHTTPIsNeverRequested() async {
        let cases: [(name: String, base: String, hops: [String])] = [
            ("first hop", "https://cdn.example", ["http://plain.example/c"]),
            (
                "after an https redirect", "https://cdn.example",
                ["https://next.example/c", "http://plain.example/c"]
            ),
            ("upper-case target", "https://cdn.example", ["HTTP://plain.example/c"]),
            ("upper-case base", "HTTPS://cdn.example", ["http://plain.example/c"]),
        ]
        for (name, base, hops) in cases {
            let logger = RecordingLogger()
            let (result, requested) = await fetch(from: base, through: hops, logger: logger)

            let plain = requested.filter { $0.scheme?.lowercased() == "http" }
            XCTAssertEqual(plain.count, 0, "\(name): requests to the http target")
            XCTAssertEqual(requested.count, hops.count, "\(name): all requests")
            XCTAssertEqual(result.status, .failed, name)
            XCTAssertEqual(result.error, "insecure_redirect", name)
            XCTAssertNil(result.body, name)
            let lines = logger.entries().map(\.message)
            XCTAssertEqual(lines.count, 1, "\(name): \(lines)")
            for line in lines {
                XCTAssertTrue(line.contains("insecure_redirect"), "\(name): \(line)")
                XCTAssertFalse(line.contains("://"), "\(name): a URL in \(line)")
                for secret in ["aB3_-dE5fG7hI9jK1lM3nO", "pQ5rS7tU9vW1xY3zA5bC7d"] {
                    XCTAssertFalse(line.contains(secret), "\(name): a key part in \(line)")
                }
            }
        }
    }

    func testARedirectToHTTPSIsFollowed() async {
        for target in ["https://next.example/c", "HTTPS://next.example/c", "//next.example/c"] {
            let (result, requested) = await fetch(through: [target])
            XCTAssertEqual(
                result.status, .fetched, "\(target): \(String(describing: result.error))")
            XCTAssertEqual(result.etag, "v1", target)
            XCTAssertEqual(requested.map(\.host), ["cdn.example", "next.example"], target)
        }
    }

    /// A configured `http` address is the operator's choice.
    func testARedirectFromHTTPIsFollowed() async {
        let (result, requested) = await fetch(
            from: "http://plain.example", through: ["http://next.example/c"])
        XCTAssertEqual(result.status, .fetched, String(describing: result.error))
        XCTAssertEqual(requested.count, 2)
    }

    /// The host app's session decides which redirects it follows. The fetcher
    /// still names a downgrade it returns, and never uses a config that came
    /// over another scheme.
    func testAHostSessionsAnswerIsChecked() async {
        let plain = "http://plain.example/c"
        let config = "{\"f\": {}}"
        let cases: [(answer: MockResponse, error: String?)] = [
            (.init(statusCode: 302, headers: ["Location": plain], body: ""), "insecure_redirect"),
            (.init(statusCode: 302, headers: ["Location": "/other"], body: ""), "HTTP 302"),
            (.init(statusCode: 302, headers: [:], body: ""), "HTTP 302"),
            (
                .init(statusCode: 200, headers: [:], body: config, answeredBy: URL(string: plain)),
                "insecure_redirect"
            ),
            (.init(statusCode: 200, headers: ["Location": plain], body: config), nil),
        ]
        let session = URLSession(configuration: Self.mockConfiguration())
        // Each round's fetcher is freed, and must leave the host's session valid.
        for (index, (answer, error)) in cases.enumerated() {
            MockURLProtocol.handler = { _ in answer }
            let fetcher = ConfigFetcher(
                sdkKey: Self.sdkKey, version: "0.1.0", session: session, logger: NoOpLogger())
            let result = await fetcher.fetch(previousETag: nil)
            XCTAssertEqual(result.error, error, "case \(index)")
            XCTAssertEqual(result.body == nil, error != nil, "case \(index)")
        }
    }

    func testTheSDKsOwnSessionHasTheGuard() {
        let fetcher = ConfigFetcher(sdkKey: Self.sdkKey, version: "0.1.0", logger: NoOpLogger())
        XCTAssertTrue(fetcher.session.delegate is RedirectGuard)
    }

    /// A session with a delegate lives until it is invalidated.
    func testTheSDKsOwnSessionIsReleasedWithItsFetcher() async throws {
        weak var delegate: AnyObject?
        do {
            let fetcher = ConfigFetcher(sdkKey: Self.sdkKey, version: "0.1.0", logger: NoOpLogger())
            delegate = fetcher.session.delegate
            XCTAssertNotNil(delegate)
        }
        for _ in 0..<100 where delegate != nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(delegate, "the session outlived its fetcher")
    }
}
