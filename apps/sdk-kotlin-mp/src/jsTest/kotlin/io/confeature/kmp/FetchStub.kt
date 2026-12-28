// SPDX-License-Identifier: MIT
package io.confeature.kmp

/** True on Node, where Ktor sends requests with `node-fetch`; false in the browser run. */
internal val onNode: Boolean = js("typeof process !== 'undefined' && !!process.versions && !!process.versions.node")
    .unsafeCast<Boolean>()

/**
 * Stands in for the `fetch` Ktor's JS engine calls: `node-fetch` on Node, the global one in a
 * browser. It answers a redirect to each URL of [redirects] in turn, then a valid config, and
 * treats `init.redirect` as the runtime does: with `follow` it requests the target itself, with
 * `manual` it hands the redirect back. A browser hides it: status 0, no `Location`, a null body.
 */
internal class FetchStub(private val redirects: List<String>) {
    /** Every URL a request was sent to, in order. */
    val requested = mutableListOf<String>()

    val httpRequests: Int get() = requested.count { !it.startsWith("https://") }

    /** Runs [block] with this stub installed, then restores the real transport. */
    suspend fun <T> use(block: suspend () -> T): T {
        val uninstall = if (onNode) installOnNode() else installInBrowser()
        try {
            return block()
        } finally {
            uninstall()
        }
    }

    private val fetch: (dynamic, dynamic) -> dynamic = { url, init ->
        js("Promise").resolve(answer(url.toString(), init.redirect.unsafeCast<String>()))
    }

    private fun answer(url: String, mode: String): dynamic {
        requested += url
        val target = redirects.getOrNull(requested.size - 1) ?: return response(200, null, "{\"f\":{}}")
        return when {
            mode == "follow" -> answer(target, mode)
            onNode -> response(302, target, "")
            else -> response(0, null, null)
        }
    }

    private fun response(status: Int, location: String?, text: String?): dynamic {
        val answer: dynamic = js("({ statusText: '' })")
        answer.status = status
        answer.headers = js("new Headers()")
        if (location != null) answer.headers.set("Location", location)
        answer.body = when {
            text == null -> null
            onNode -> nodeModule("stream").Readable.from(arrayOf(nodeModule("buffer").Buffer.from(text)))
            else -> js("(function (text) { return new Blob([text]).stream(); })")(text)
        }
        return answer
    }

    private fun installOnNode(): () -> Unit {
        val module = nodeModule("module")
        val load = module._load
        module._load = { name: dynamic, parent: dynamic, isMain: dynamic ->
            if (name == "node-fetch") fetch else load.call(module, name, parent, isMain)
        }
        return { module._load = load }
    }

    private fun installInBrowser(): () -> Unit {
        val scope = js("globalThis")
        val original = scope.fetch
        scope.fetch = fetch
        return { scope.fetch = original }
    }

    /** `require`, out of reach of the browser bundler. */
    private fun nodeModule(name: String): dynamic = js("eval('require')")(name)
}
