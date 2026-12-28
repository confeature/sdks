// SPDX-License-Identifier: MIT
package io.confeature.client;

import static org.assertj.core.api.Assertions.assertThat;

import io.confeature.client.internal.ConfigFetcher;
import io.confeature.client.internal.ConfigFetcherProbe;
import java.time.Duration;
import java.util.concurrent.atomic.AtomicInteger;
import okhttp3.mockwebserver.Dispatcher;
import okhttp3.mockwebserver.MockResponse;
import okhttp3.mockwebserver.MockWebServer;
import okhttp3.mockwebserver.RecordedRequest;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;

/**
 * The request URL carries the SDK key, so after an https request the fetcher sends nothing to a
 * target that is not https.
 */
final class ConfigFetcherRedirectTest {

  private static final String LEGACY_KEY =
      "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
  private static final String CONFIGCAT_KEY =
      "configcat-sdk-1/FAKEfixtureKeyNotRea01/FAKEfixtureKeyNotRea02";

  private MockWebServer origin;
  private MockWebServer target;
  private TestLogger logger;

  @BeforeEach
  void start() throws Exception {
    origin = TlsLoopback.httpsServer();
    origin.start();
    // The target gives a valid answer, so a fetcher that follows a downgrade succeeds.
    target = new MockWebServer();
    target.enqueue(new MockResponse().setBody("{\"f\":{}}"));
    target.start();
    logger = new TestLogger();
  }

  @AfterEach
  void stop() throws Exception {
    origin.shutdown();
    target.shutdown();
  }

  @ParameterizedTest(name = "{0}")
  @CsvSource({
    "first hop, 0, https, http",
    "https then https then http, 1, https, http",
    "upper-case target scheme, 0, https, HTTP",
    "upper-case base scheme, 0, HTTPS, http",
  })
  void fetch_redirectFromHttpsToHttp_isRefused(
      String name, int httpsHops, String baseScheme, String targetScheme) throws Exception {
    for (String key : new String[] {LEGACY_KEY, CONFIGCAT_KEY}) {
      final TestLogger lines = new TestLogger();
      final int requestsBefore = origin.getRequestCount();
      redirectAfter(httpsHops, targetScheme + "://" + authority(target));

      final ConfigFetcher.FetchResult result =
          fetch(baseScheme + "://" + authority(origin), key, lines);

      assertThat(target.getRequestCount()).as("%s: requests to the http target", name).isZero();
      assertThat(origin.getRequestCount() - requestsBefore)
          .as("%s: requests to the https origin", name)
          .isEqualTo(httpsHops + 1);
      assertThat(result.getStatus()).isEqualTo(ConfigFetcher.Status.FAILED);
      assertThat(result.getError()).isEqualTo("insecure_redirect");
      assertThat(lines.allMessages())
          .singleElement()
          .asString()
          .startsWith("ERROR ConfigFetcher: fetch raised. sdkKey=")
          .endsWith(" reason=insecure_redirect")
          .doesNotContain(key, "FAKEfixtureKeyNotRea", "://", authority(target));
    }
  }

  /** A target OkHttp cannot request is not a downgrade: the answer's status stays the reason. */
  @ParameterizedTest
  @CsvSource({"ftp://files.example/config", "http://[not-a-host/config"})
  void fetch_redirectToATargetOkHttpCannotRequest_reportsTheStatus(String location)
      throws Exception {
    origin.enqueue(new MockResponse().setResponseCode(302).setHeader("Location", location));
    final ConfigFetcher.FetchResult result =
        fetch("https://" + authority(origin), CONFIGCAT_KEY, logger);
    assertThat(result.getStatus()).isEqualTo(ConfigFetcher.Status.FAILED);
    assertThat(result.getError()).isEqualTo("HTTP 302");
    assertThat(logger.allMessages()).singleElement().asString().doesNotContain("://");
  }

  /**
   * The public constructor builds its own client. One that follows a change of scheme would fail on
   * the origin's certificate, which nothing here trusts, and report {@code network_error}.
   */
  @Test
  void fetch_withThePublicConstructor_doesNotFollowAChangeOfScheme() throws Exception {
    final MockWebServer plain = new MockWebServer();
    plain.enqueue(
        new MockResponse()
            .setResponseCode(302)
            .setHeader("Location", "https://" + authority(origin) + "/"));
    plain.start();
    try (ConfigFetcher fetcher =
        new ConfigFetcher(
            "http://" + authority(plain), CONFIGCAT_KEY, Duration.ofSeconds(5), logger)) {
      final ConfigFetcher.FetchResult result = fetcher.fetch("");
      assertThat(result.getStatus()).isEqualTo(ConfigFetcher.Status.FAILED);
      assertThat(result.getError()).isEqualTo("HTTP 302");
    } finally {
      plain.shutdown();
    }
  }

  /** Answers {@code httpsHops} redirects to the origin itself, then one to {@code lastBase}. */
  private void redirectAfter(int httpsHops, String lastBase) {
    final AtomicInteger answered = new AtomicInteger();
    origin.setDispatcher(
        new Dispatcher() {
          @Override
          public MockResponse dispatch(RecordedRequest request) {
            final String base = answered.getAndIncrement() < httpsHops ? "" : lastBase;
            return new MockResponse()
                .setResponseCode(302)
                .setHeader("Location", base + ConfigFetcherTest.rawTarget(request));
          }
        });
  }

  private static ConfigFetcher.FetchResult fetch(String baseUrl, String key, TestLogger logger) {
    try (ConfigFetcher fetcher =
        ConfigFetcherProbe.customized(
            baseUrl, key, Duration.ofSeconds(5), logger, TlsLoopback::trust)) {
      return fetcher.fetch("");
    }
  }

  private static String authority(MockWebServer server) {
    return server.getHostName() + ":" + server.getPort();
  }
}
