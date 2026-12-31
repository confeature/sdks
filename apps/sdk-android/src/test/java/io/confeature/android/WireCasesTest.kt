// SPDX-License-Identifier: MIT
package io.confeature.android

import io.confeature.android.internal.ConfigFetcher
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.time.Duration
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.stream.Stream
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import okhttp3.mockwebserver.SocketPolicy
import org.junit.jupiter.api.Assertions.fail
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.Arguments
import org.junit.jupiter.params.provider.MethodSource

/**
 * Wire-protocol fixture suite — Android consumer.
 *
 * Drives sdk-android's [ConfigFetcher] against each case in
 * `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The corpus is the language-agnostic
 * contract; this file is the Android consumer that maps the fetcher's typed [ConfigFetcher.Status]
 * plus stringly-typed [ConfigFetcher.FetchResult.error] onto the corpus's normalised
 * `{fetched, notModified, failed}` x `{fetchFailed, timeout, parseFailed, invalidSdkKey}`
 * vocabulary — the same vocabulary the other SDK families already conform to (sdk-node /
 * sdk-browser-js / sdk-bun / sdk-deno / sdk-python / sdk-go / sdk-rust / sdk-java).
 *
 * Layer choice: this drives the fetcher directly (NOT the public [ConfeatureClient]), matching
 * what the other SDK slices already do — the wire-cases corpus by name tests wire behaviour, and
 * the fetcher is sdk-android's wire layer. Driving the public client would add poll-service
 * indirection that the corpus does not assert.
 *
 * Constitution invariant (Principle II NON-NEGOTIABLE): every corpus case MUST pass (incl. the
 * `timeout` + `network-reset` behaviour cases added in #490 and the #803 `request-path-*` cases).
 * If a case drifts, STOP and investigate the fetcher — never mutate the corpus to make the test
 * green. A `given` / `expected` field this consumer does not read FAILS the case (#803 FR-003).
 *
 * The corpus's `server.behavior` discriminator (#490) selects how the mock transport acts:
 * `"respond"` (default / absent) delivers status+headers+body verbatim; `"timeout"` withholds the
 * response past a short per-case client timeout (→ the fetcher's timeout error class);
 * `"close-mid-response"` drops the socket mid-body (→ the fetcher's body-read failure → fetchFailed,
 * NOT parseFailed). An unrecognised behaviour FAILS the case loudly — it never falls through to
 * respond. Mirrors sdk-go's behaviour adapter (apps/sdk-go/wire_cases_test.go, commit a804507).
 *
 * See spec 112 / epic #146 / issue #148 (slice 10 of 17) + #490 / #590.
 */
class WireCasesTest {
    private companion object {
        /**
         * Loads + projects each corpus case into a JUnit [Arguments] row keyed by case id so the
         * test output reports `WireCasesTest > wireCase("fresh-fetch-200")`.
         */
        @JvmStatic
        fun wireCases(): Stream<Arguments> =
            WireCaseAssertions.casesById().entries.stream().map { (id, wireCase) ->
                Arguments.of(id, wireCase)
            }
    }

    @ParameterizedTest(name = "{0}")
    @MethodSource("wireCases")
    @Suppress("UNCHECKED_CAST")
    fun wireCase(id: String, wireCase: Map<String, Any?>) {
        val given = wireCase["given"] as Map<String, Any?>
        val server = wireCase["server"] as Map<String, Any?>
        val sdkKey = WireCaseAssertions.sdkKeyFor(wireCase, WireCaseAssertions.DEFAULT_SDK_KEY)

        val behavior = behaviorOf(id, server)
        val redirect = server["redirect"] as Map<String, Any?>?
        val answer = buildMockResponse(server, behavior)
        val mockServer = originFor(id, given["originScheme"] as String?)
        // The http target gives the case's valid answer, so a fetcher that follows a downgrade
        // succeeds here and fails the case.
        val httpTarget = MockWebServer()
        try {
            serve(answer, redirect, mockServer, httpTarget)

            // The timeout case needs a short deadline so the suite stays fast; every other
            // behaviour keeps the standard 5s budget. Mirrors sdk-go's per-case requestTimeout.
            val requestTimeout =
                if (behavior == "timeout") Duration.ofMillis(200) else Duration.ofSeconds(5)

            val result = fetchFrom(mockServer, sdkKey, requestTimeout, given["previousEtag"] as String?)

            val downgraded = if (redirect == null) null else httpTarget.requestCount
            val sent = sentRequest(id, mockServer, downgraded)
            WireCaseAssertions.assertWireCase(id, wireCase, sdkKey, sent, result)
        } finally {
            mockServer.shutdown()
            httpTarget.shutdown()
        }
    }

    /**
     * How the mock transport acts for a case (#490): its `server.behavior`, `"respond"` when absent
     * or empty. A redirect goes with `"respond"` only.
     */
    private fun behaviorOf(id: String, server: Map<String, Any?>): String {
        val behavior = (server["behavior"] as String?)?.takeIf { it.isNotEmpty() } ?: "respond"
        if (server["redirect"] != null && behavior != "respond") {
            fail<Unit>("$id: server.redirect is defined only with behavior respond")
        }
        return behavior
    }

    /**
     * The first request [origin] received once the fetch has returned. It must be the only one
     * unless the case redirects, which is when [downgradeTargetRequests] is not null.
     */
    private fun sentRequest(
        id: String,
        origin: MockWebServer,
        downgradeTargetRequests: Int?,
    ): WireCaseAssertions.SentRequest {
        // Bounded: a fetcher that sent nothing fails the case instead of hanging the suite.
        val taken = origin.takeRequest(5, TimeUnit.SECONDS)
        assertThat(taken).`as`("fetcher MUST issue an HTTP request (case %s)", id).isNotNull()
        if (downgradeTargetRequests == null) {
            assertThat(origin.requestCount)
                .`as`("fetcher MUST issue exactly one HTTP request (case %s)", id)
                .isEqualTo(1)
        }
        val recorded = taken!!
        // The raw request-target of the request line, query excluded — never
        // MockWebServer's re-parsed requestUrl (#803).
        return WireCaseAssertions.SentRequest(
            path = wirePath(recorded),
            ifNoneMatch = recorded.getHeader("If-None-Match"),
            originScheme = origin.url("/").scheme,
            downgradeTargetRequests = downgradeTargetRequests,
        )
    }

    /** Starts both servers and has them give the case's answer, after its redirect if it has one. */
    private fun serve(
        answer: MockResponse,
        redirect: Map<String, Any?>?,
        origin: MockWebServer,
        httpTarget: MockWebServer,
    ) {
        origin.start()
        httpTarget.start()
        httpTarget.enqueue(answer)
        if (redirect == null) {
            origin.enqueue(answer)
        } else {
            origin.dispatcher = redirectOnce(redirect, answer, origin.authority(), httpTarget.authority())
        }
    }

    private fun fetchFrom(
        origin: MockWebServer,
        sdkKey: String,
        requestTimeout: Duration,
        prevETag: String?,
    ): ConfigFetcher.FetchResult = TlsLoopback.withTrustingClient(requestTimeout) { client ->
        ConfigFetcher(origin.url("/").toString(), sdkKey, requestTimeout, TestLogger(), client)
            .use { fetcher -> fetcher.fetch(prevETag ?: "") }
    }

    /** An unstarted server on the scheme a case asks for; no scheme means http. */
    private fun originFor(id: String, scheme: String?): MockWebServer = when (scheme) {
        null, "http" -> MockWebServer()
        "https" -> TlsLoopback.httpsServer()
        else -> fail("$id: unsupported given.originScheme \"$scheme\"")
    }

    /**
     * Answers the first request with the case's redirect and every later one with [answer]. In the
     * `location` template, `{origin}` is [httpTarget] for an http location and [origin] for an
     * https one; `{samePath}` is the path and query as sent.
     */
    private fun redirectOnce(
        redirect: Map<String, Any?>,
        answer: MockResponse,
        origin: String,
        httpTarget: String,
    ): Dispatcher {
        val redirected = AtomicBoolean()
        val template = redirect["location"] as String
        return object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                if (redirected.getAndSet(true)) return answer
                val authority = if (template.startsWith("http://")) httpTarget else origin
                val location = template
                    .replace("{origin}", authority)
                    .replace("{samePath}", request.requestLine.split(' ')[1])
                return MockResponse()
                    .setResponseCode((redirect["status"] as Number).toInt())
                    .setHeader("Location", location)
            }
        }
    }

    /**
     * Builds the [MockResponse] for one case, applying the `server.behavior` adapter (#490).
     *
     * - `"respond"` (default / absent): deliver status + headers + body verbatim. `bodyRef`
     *   resolves to a sibling fixture under `packages/test-fixtures-sdk-parity/fixtures/`; `body`
     *   is used verbatim (for malformed-payload cases). Either may be absent — 304 has no body.
     * - `"timeout"`: [SocketPolicy.NO_RESPONSE] — accept the connection but never send a response,
     *   so the fetcher's per-call timeout fires (→ the fixed `timeout` reason → `timeout` error
     *   class). The nominal status/headers are never delivered.
     * - `"close-mid-response"`: [SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY] — begin streaming the
     *   200 body, then drop the socket mid-body. The fetcher's body read sees a truncated stream
     *   (IOException) → `fetchFailed` (a transport failure, NOT a JSON-shape error → NOT
     *   parseFailed). The partial body is config-v6.boolean.json, cut off mid-stream.
     * - anything else: FAIL loudly — never fall through to respond (FR-008 guard).
     */
    @Suppress("UNCHECKED_CAST")
    private fun buildMockResponse(server: Map<String, Any?>, behavior: String): MockResponse {
        val response = MockResponse().setResponseCode((server["status"] as Number).toInt())
        val headers = (server["headers"] as? Map<String, String>) ?: emptyMap()
        for ((name, value) in headers) {
            response.setHeader(name, value)
        }
        val bodyRef = server["bodyRef"] as String?
        if (bodyRef != null) {
            val raw = Files.readAllBytes(WorkspaceRoot.fixturesDir().resolve(bodyRef))
            response.setBody(String(raw, StandardCharsets.UTF_8))
        } else {
            val body = server["body"] as String?
            if (body != null) {
                response.setBody(body)
            }
        }

        when (behavior) {
            "respond" -> Unit
            "timeout" -> response.socketPolicy = SocketPolicy.NO_RESPONSE
            "close-mid-response" ->
                response.socketPolicy = SocketPolicy.DISCONNECT_DURING_RESPONSE_BODY
            else ->
                fail<Unit>("wire-cases: unsupported server.behavior \"$behavior\" — no adapter")
        }
        return response
    }
}
