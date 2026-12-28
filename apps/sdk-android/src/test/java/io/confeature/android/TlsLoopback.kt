// SPDX-License-Identifier: MIT
package io.confeature.android

import io.confeature.android.internal.ConfigFetcher
import java.net.InetAddress
import java.time.Duration
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate

/** A certificate for the loopback host: a test server presents it and a test client trusts it. */
internal object TlsLoopback {
    // MockWebServer names itself by this host name in its URLs.
    private val certificate: HeldCertificate = HeldCertificate.Builder()
        .addSubjectAlternativeName(InetAddress.getByName("localhost").canonicalHostName)
        .build()

    /** A server that speaks https once started. */
    fun httpsServer(): MockWebServer {
        val held = HandshakeCertificates.Builder().heldCertificate(certificate).build()
        return MockWebServer().apply { useHttps(held.sslSocketFactory(), false) }
    }

    /**
     * Runs [block] with the fetcher's own OkHttp client, changed only to trust [httpsServer], then
     * closes that client: a fetcher does not close a client it was handed.
     */
    fun <T> withTrustingClient(timeout: Duration, block: (OkHttpClient) -> T): T {
        val trusted = HandshakeCertificates.Builder()
            .addTrustedCertificate(certificate.certificate)
            .build()
        val client = ConfigFetcher.newHttpClient(timeout).newBuilder()
            .sslSocketFactory(trusted.sslSocketFactory(), trusted.trustManager)
            .build()
        try {
            return block(client)
        } finally {
            client.connectionPool.evictAll()
            client.dispatcher.executorService.shutdown()
        }
    }
}
