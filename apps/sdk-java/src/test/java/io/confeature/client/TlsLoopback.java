// SPDX-License-Identifier: MIT
package io.confeature.client;

import java.net.InetAddress;
import java.net.UnknownHostException;
import okhttp3.OkHttpClient;
import okhttp3.mockwebserver.MockWebServer;
import okhttp3.tls.HandshakeCertificates;
import okhttp3.tls.HeldCertificate;

/** A certificate for the loopback host: a test server presents it and a test client trusts it. */
final class TlsLoopback {

  private static final HeldCertificate CERTIFICATE = certificate();

  private TlsLoopback() {}

  private static HeldCertificate certificate() {
    try {
      // MockWebServer names itself by this host name in its URLs.
      final String host = InetAddress.getByName("localhost").getCanonicalHostName();
      return new HeldCertificate.Builder().addSubjectAlternativeName(host).build();
    } catch (UnknownHostException e) {
      throw new IllegalStateException("localhost does not resolve", e);
    }
  }

  /** A server that speaks https once started. */
  static MockWebServer httpsServer() {
    final MockWebServer server = new MockWebServer();
    server.useHttps(
        new HandshakeCertificates.Builder().heldCertificate(CERTIFICATE).build().sslSocketFactory(),
        false);
    return server;
  }

  /** Makes {@code client} trust {@link #httpsServer()}, and changes nothing else in it. */
  static void trust(OkHttpClient.Builder client) {
    final HandshakeCertificates trusted =
        new HandshakeCertificates.Builder()
            .addTrustedCertificate(CERTIFICATE.certificate())
            .build();
    client.sslSocketFactory(trusted.sslSocketFactory(), trusted.trustManager());
  }
}
