// SPDX-License-Identifier: MIT
package io.confeature.kmp.internal.platform

import io.ktor.client.HttpClient
import io.ktor.client.HttpClientConfig
import io.ktor.client.engine.js.Js
import io.ktor.client.plugins.HttpRedirect

/**
 * JS Ktor engine: `Js`, which sends requests with the npm package `node-fetch` on Node and with the
 * global `fetch` everywhere else.
 */
public actual fun createHttpClient(block: HttpClientConfig<*>.() -> Unit): HttpClient =
    HttpClient(Js) {
        guardRedirects(js("globalThis"))
        block()
    }

/**
 * Keeps the runtime from following redirects itself, unless its browser blocks http.
 *
 * SECURITY: the request URL carries the SDK key, and left alone `fetch` follows a redirect from https
 * to http. With `followRedirects = false` it hands each redirect back, and [HttpRedirect] follows
 * the hops but not a downgrade.
 */
internal fun HttpClientConfig<*>.guardRedirects(scope: dynamic) {
    if (browserBlocksHttp(scope)) return
    followRedirects = false
    install(HttpRedirect)
}

/**
 * Whether requests go through a browser that blocks http: only on an https page. `isSecureContext`
 * tells a browser from a server runtime, but its value is also true on `http://localhost`, where
 * http is not blocked. A page with Node access (Electron) sends requests with `node-fetch`.
 */
private fun browserBlocksHttp(scope: dynamic): Boolean =
    jsTypeOf(scope.isSecureContext) == "boolean" &&
        scope.location?.protocol == "https:" &&
        scope.process?.versions?.node == null
