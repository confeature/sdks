// SPDX-License-Identifier: MIT
package io.confeature.kmp

import io.confeature.kmp.internal.ConfigFetcher
import io.confeature.kmp.internal.platform.guardRedirects
import io.ktor.client.HttpClientConfig
import io.ktor.client.engine.js.JsClientEngineConfig
import kotlinx.coroutines.test.runTest
import kotlin.js.json
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/**
 * The request URL carries the SDK key, and a JavaScript runtime follows redirects itself unless
 * told not to. These tests run the production client on Node and in a browser. The browser's page
 * is `http://localhost`, a secure context on which http is not blocked.
 */
class RedirectTest {
    @Test
    @JsName("downgradeRefused")
    fun `redirect-https-to-http-refused`() = runTest {
        assertRefused("redirect-https-to-http-refused", listOf(HTTP_TARGET))
    }

    @Test
    @JsName("laterDowngradeRefused")
    fun `redirect-https-to-http-refused on a later hop`() = runTest {
        assertRefused("redirect-https-to-http-refused on a later hop", listOf(HTTPS_TARGET, HTTP_TARGET))
    }

    /** Outside an https page a browser hides the target, so there an https one is refused too. */
    @Test
    fun httpsRedirect_isFollowedOnNode_andRefusedByABrowserOnAnHttpPage() = runTest {
        val stub = FetchStub(listOf(HTTPS_TARGET))
        val result = fetch(stub, CapturedLines())
        if (onNode) {
            assertEquals(ConfigFetcher.Status.FETCHED, result.status, result.error)
            assertEquals(HTTPS_TARGET, stub.requested.last())
            assertEquals(2, stub.requested.size)
        } else {
            assertEquals("insecure_redirect", result.error)
            assertEquals(1, stub.requested.size)
        }
    }

    @Test
    fun onlyABrowserOnAnHttpsPage_followsRedirectsItself() {
        assertTrue(runtimeFollows(json("isSecureContext" to true, "location" to json("protocol" to "https:"))))
        for (protocol in listOf("http:", "file:", "about:")) {
            val page = json("isSecureContext" to true, "location" to json("protocol" to protocol))
            assertEquals(false, runtimeFollows(page), protocol)
        }
        assertEquals(false, runtimeFollows(json("isSecureContext" to true)), "no location")
        assertEquals(false, runtimeFollows(json("location" to json("protocol" to "https:"))), "server runtime")
        val withNode = json(
            "isSecureContext" to true,
            "location" to json("protocol" to "https:"),
            "process" to json("versions" to json("node" to "22.0.0")),
        )
        assertEquals(false, runtimeFollows(withNode), "a page that sends requests with node-fetch")
    }

    private fun runtimeFollows(scope: dynamic): Boolean =
        HttpClientConfig<JsClientEngineConfig>().apply { guardRedirects(scope) }.followRedirects

    private suspend fun assertRefused(name: String, redirects: List<String>) {
        val stub = FetchStub(redirects)
        val log = CapturedLines()
        val result = fetch(stub, log)
        val http = stub.httpRequests
        assertTrue(http == 0, "$name: requests to the http downgrade target: expected 0, got $http")
        // Node sees the target of each hop; a browser refuses the first one without seeing it.
        assertEquals(if (onNode) redirects.size else 1, stub.requested.size, "$name: requests sent")
        assertEquals(ConfigFetcher.Status.FAILED, result.status, name)
        assertEquals("insecure_redirect", result.error, name)
        val line = log.lines.single()
        assertTrue(line.endsWith(" reason=insecure_redirect"), line)
        assertTrue("://" !in line && KEY_PART !in line, line)
    }

    private suspend fun fetch(stub: FetchStub, logger: Logger): ConfigFetcher.FetchResult {
        val fetcher = ConfigFetcher("https://cdn.example.test", KEY, null, logger)
        try {
            return stub.use { fetcher.fetch("") }
        } finally {
            fetcher.close()
        }
    }

    private class CapturedLines : Logger {
        val lines = mutableListOf<String>()
        override fun error(message: String, throwable: Throwable?) {
            lines += message + (throwable?.toString() ?: "")
        }
        override fun warning(message: String) { lines += message }
        override fun info(message: String) { lines += message }
        override fun debug(message: String) { lines += message }
    }

    private companion object {
        const val KEY_PART = "FAKEfixtureKeyNotRea"
        const val KEY = "configcat-sdk-1/${KEY_PART}01/${KEY_PART}02"
        const val HTTPS_TARGET = "https://other.example.test/configuration-files/$KEY/config_v6.json"
        const val HTTP_TARGET = "http://target.example.test/configuration-files/$KEY/config_v6.json"
    }
}
