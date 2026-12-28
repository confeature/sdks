// SPDX-License-Identifier: MIT
package io.confeature.kmp

import io.confeature.kmp.internal.ConfigFetcher
import io.ktor.client.HttpClient
import io.ktor.client.engine.mock.MockEngine
import io.ktor.client.engine.mock.respond
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.http.Url
import io.ktor.http.headersOf
import kotlinx.coroutines.runBlocking
import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.CsvSource
import java.util.concurrent.CopyOnWriteArrayList
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * The request URL carries the SDK key, so after an https request the fetcher sends nothing to a
 * target that is not https.
 */
class ConfigFetcherRedirectTest {
    private val requested = CopyOnWriteArrayList<Url>()
    private val logger = CapturingLogger()

    @ParameterizedTest(name = "{0}")
    @CsvSource(
        "first hop, 0, https, http",
        "https then https then http, 1, https, http",
        "upper-case target scheme, 0, https, HTTP",
        "upper-case base scheme, 0, HTTPS, http",
    )
    fun redirectFromHttpsToHttp_isRefused(name: String, httpsHops: Int, baseScheme: String, targetScheme: String) {
        for (key in listOf(LEGACY_KEY, CONFIGCAT_KEY)) {
            requested.clear()
            logger.messages.clear()
            val hops = List(httpsHops) { "https://cdn.example.test" } + "$targetScheme://target.example.test"

            val result = fetch("$baseScheme://cdn.example.test", key, hops)

            val http = requested.count { it.protocol.name != "https" }
            assertEquals(0, http, "$name: requests to the http target")
            assertEquals(httpsHops + 1, requested.size, "$name: requests to the https origin")
            assertEquals(ConfigFetcher.Status.FAILED, result.status, name)
            assertEquals("insecure_redirect", result.error, name)
            val line = logger.messages.single()
            assertTrue(line.startsWith("ERROR ConfigFetcher: fetch failed. sdkKey="), line)
            assertTrue(line.endsWith(" reason=insecure_redirect"), line)
            for (secret in listOf(key, "FAKEfixtureKeyNotRea", "://", "example.test")) {
                assertTrue(secret !in line, "the log line holds $secret: $line")
            }
        }
    }

    @Test
    fun schemeRelativeRedirect_staysOnHttpsAndIsFollowed() {
        val result = fetch("https://cdn.example.test", CONFIGCAT_KEY, listOf("//other.example.test"))
        assertEquals(ConfigFetcher.Status.FETCHED, result.status)
        assertEquals(listOf("cdn.example.test", "other.example.test"), requested.map { it.host })
        assertTrue(requested.all { it.protocol.name == "https" })
    }

    /** An http base URL is the host app's own choice. */
    @Test
    fun redirectFromAnHttpBase_isFollowed() {
        val result = fetch("http://cdn.example.test", CONFIGCAT_KEY, listOf("http://other.example.test"))
        assertEquals(ConfigFetcher.Status.FETCHED, result.status)
        assertEquals(2, requested.size)
    }

    /** Fetches from a server that redirects to each base of [hops] in turn, then answers a config. */
    private fun fetch(baseUrl: String, key: String, hops: List<String>): ConfigFetcher.FetchResult {
        val engine = MockEngine { request ->
            requested.add(request.url)
            val next = hops.getOrNull(requested.size - 1) ?: return@MockEngine respond("{\"f\":{}}")
            val location = next + request.url.encodedPathAndQuery
            respond("", HttpStatusCode.Found, headersOf(HttpHeaders.Location, location))
        }
        val fetcher = ConfigFetcher(baseUrl, key, null, logger, { HttpClient(engine) })
        return try {
            runBlocking { fetcher.fetch("") }
        } finally {
            fetcher.close()
        }
    }

    private companion object {
        const val LEGACY_KEY =
            "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
        const val CONFIGCAT_KEY = "configcat-sdk-1/FAKEfixtureKeyNotRea01/FAKEfixtureKeyNotRea02"
    }
}
