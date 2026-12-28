// SPDX-License-Identifier: MIT
package io.confeature.android

import io.confeature.android.internal.ConfigFetcher
import java.time.Duration
import java.util.concurrent.atomic.AtomicInteger
import okhttp3.mockwebserver.Dispatcher
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.assertj.core.api.Assertions.assertThat
import org.junit.jupiter.api.AfterEach
import org.junit.jupiter.api.BeforeEach
import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.CsvSource
import org.junit.jupiter.params.provider.ValueSource

/**
 * The request URL carries the SDK key, so after an https request the fetcher sends nothing to a
 * target that is not https.
 */
class ConfigFetcherRedirectTest {
    private companion object {
        const val LEGACY_KEY =
            "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        const val CONFIGCAT_KEY = "configcat-sdk-1/FAKEfixtureKeyNotRea01/FAKEfixtureKeyNotRea02"
    }

    private lateinit var origin: MockWebServer
    private lateinit var target: MockWebServer

    @BeforeEach
    fun start() {
        origin = TlsLoopback.httpsServer()
        origin.start()
        // The target gives a valid answer, so a fetcher that follows a downgrade succeeds.
        target = MockWebServer()
        target.enqueue(MockResponse().setBody("{\"f\":{}}"))
        target.start()
    }

    @AfterEach
    fun stop() {
        origin.shutdown()
        target.shutdown()
    }

    @ParameterizedTest(name = "{0}")
    @CsvSource(
        "first hop, 0, https, http",
        "https then https then http, 1, https, http",
        "upper-case target scheme, 0, https, HTTP",
        "upper-case base scheme, 0, HTTPS, http",
    )
    fun fetch_redirectFromHttpsToHttp_isRefused(
        name: String,
        httpsHops: Int,
        baseScheme: String,
        targetScheme: String,
    ) {
        for (key in listOf(LEGACY_KEY, CONFIGCAT_KEY)) {
            val logger = TestLogger()
            val requestsBefore = origin.requestCount
            redirectAfter(httpsHops, "$targetScheme://${target.authority()}")

            val result = fetch("$baseScheme://${origin.authority()}", key, logger)

            assertThat(target.requestCount).`as`("%s: requests to the http target", name).isZero()
            assertThat(origin.requestCount - requestsBefore)
                .`as`("%s: requests to the https origin", name)
                .isEqualTo(httpsHops + 1)
            assertThat(result.status).isEqualTo(ConfigFetcher.Status.FAILED)
            assertThat(result.error).isEqualTo("insecure_redirect")
            assertThat(logger.throwables()).isEmpty()
            assertThat(logger.allMessages()).hasSize(1)
            assertThat(logger.allMessages()[0])
                .startsWith("ERROR: ConfigFetcher: fetch raised. sdkKey=")
                .endsWith(" reason=insecure_redirect")
                .doesNotContain(key, "FAKEfixtureKeyNotRea", "://", target.authority())
        }
    }

    /** A target OkHttp cannot request is not a downgrade: the answer's status stays the reason. */
    @ParameterizedTest
    @ValueSource(strings = ["ftp://files.example/config", "http://[not-a-host/config"])
    fun fetch_redirectToATargetOkHttpCannotRequest_reportsTheStatus(location: String) {
        origin.enqueue(MockResponse().setResponseCode(302).setHeader("Location", location))
        val logger = TestLogger()
        val result = fetch("https://${origin.authority()}", CONFIGCAT_KEY, logger)
        assertThat(result.status).isEqualTo(ConfigFetcher.Status.FAILED)
        assertThat(result.error).isEqualTo("HTTP 302")
        assertThat(logger.allMessages()).hasSize(1)
        assertThat(logger.allMessages()[0]).doesNotContain("://")
    }

    /**
     * The public constructor builds its own client. One that follows a change of scheme would fail
     * on the origin's certificate, which nothing here trusts, and report `network_error`.
     */
    @Test
    fun fetch_withThePublicConstructor_doesNotFollowAChangeOfScheme() {
        val plain = MockWebServer()
        plain.enqueue(
            MockResponse().setResponseCode(302).setHeader("Location", "https://${origin.authority()}/"),
        )
        plain.start()
        try {
            val fetcher =
                ConfigFetcher("http://${plain.authority()}", CONFIGCAT_KEY, Duration.ofSeconds(5), TestLogger())
            val result = fetcher.use { it.fetch("") }
            assertThat(result.status).isEqualTo(ConfigFetcher.Status.FAILED)
            assertThat(result.error).isEqualTo("HTTP 302")
        } finally {
            plain.shutdown()
        }
    }

    /** Answers [httpsHops] redirects to the origin itself, then one to [lastBase]. */
    private fun redirectAfter(httpsHops: Int, lastBase: String) {
        val answered = AtomicInteger()
        origin.dispatcher = object : Dispatcher() {
            override fun dispatch(request: RecordedRequest): MockResponse {
                val base = if (answered.getAndIncrement() < httpsHops) "" else lastBase
                return MockResponse()
                    .setResponseCode(302)
                    .setHeader("Location", base + wirePath(request))
            }
        }
    }

    private fun fetch(baseUrl: String, key: String, logger: TestLogger): ConfigFetcher.FetchResult {
        val timeout = Duration.ofSeconds(5)
        return TlsLoopback.withTrustingClient(timeout) { client ->
            ConfigFetcher(baseUrl, key, timeout, logger, client).use { it.fetch("") }
        }
    }
}

/** The host and port [this] listens on, as a URL writes them. */
internal fun MockWebServer.authority(): String = "$hostName:$port"
