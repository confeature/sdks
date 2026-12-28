// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Confeature.Client.Internal;
using Confeature.Client.Tests.TestUtils;
using FluentAssertions;
using Xunit;

namespace Confeature.Client.Tests.Internal;

/// <summary>
/// The redirect rules of <see cref="ConfigFetcher"/>. The config URL carries
/// the SDK key, so after an https request only an https target is requested.
/// </summary>
public class ConfigFetcherRedirectTests
{
    private const string TestSdkKey = "configcat-sdk-1/aB3_-dE5fG7hI9jK1lM3nO/pQ5rS7tU9vW1xY3zA5bC7d";
    private const string TestBaseUrl = "https://cdn.test.confeature.io";
    private const string ConfigPath = "/configuration-files/" + TestSdkKey + "/config_v6.json";

    private static readonly TimeSpan LongTimeout = TimeSpan.FromSeconds(30);

    private static LoopbackReply Config(LoopbackStall stall = LoopbackStall.None) => new(
        200,
        new Dictionary<string, string> { ["ETag"] = "\"v1\"" },
        Encoding.UTF8.GetBytes("{\"f\":{}}"),
        stall);

    private static ConfigFetcher OwnedFetcher(
        HttpMessageHandler handler, string baseUrl, CapturingLogger logger, TimeSpan? timeout = null)
        => new(handler, baseUrl, TestSdkKey, "0.1.0", timeout ?? LongTimeout, logger);

    private static ConfigFetcher CustomerFetcher(HttpClient client, CapturingLogger logger)
        => new(client, TestBaseUrl, TestSdkKey, "0.1.0", LongTimeout, logger);

    [Fact]
    public void The_client_the_sdk_builds_follows_no_redirect_by_itself()
    {
        using var handler = ConfigFetcher.CreateHandler();

        handler.AllowAutoRedirect.Should().BeFalse();
    }

    [Theory]
    [InlineData("first hop", 0, "https", "http")]
    [InlineData("https then https then http", 1, "https", "http")]
    [InlineData("on the hop past the cap", ConfigFetcher.MaxRedirects, "https", "http")]
    [InlineData("upper-case target scheme", 0, "https", "HTTP")]
    [InlineData("upper-case base scheme", 0, "HTTPS", "http")]
    public async Task A_redirect_from_https_to_http_is_never_requested(
        string scenario, int httpsRedirects, string baseScheme, string targetScheme)
    {
        // The target gives a valid answer, so a fetcher that follows succeeds.
        using var target = new LoopbackServer(tls: false, _ => Config());
        using var origin = new LoopbackServer(tls: true, request => LoopbackReply.Redirect(
            request.Number <= httpsRedirects
                ? request.Target
                : targetScheme + "://" + target.Authority + request.Target));
        var logger = new CapturingLogger();
        using var fetcher = OwnedFetcher(
            origin.TrustedSdkHandler(), baseScheme + "://" + origin.Authority, logger);

        var result = await fetcher.FetchAsync(null, CancellationToken.None);

        target.Requests.Should().BeEmpty(because: scenario + ": the http target must receive nothing");
        origin.Requests.Should().HaveCount(httpsRedirects + 1);
        result.Status.Should().Be(FetchStatus.Failed);
        result.Error.Should().Be("INSECURE_REDIRECT");
        AssertOneKeyFreeLogLine(logger, "INSECURE_REDIRECT", target.Authority);
    }

    [Theory]
    [InlineData("https://{authority}{path}")]
    [InlineData("//{authority}{path}")]
    [InlineData("{path}")]
    public async Task A_redirect_to_https_is_followed(string location)
    {
        using var origin = new LoopbackServer(tls: true, request => request.Number > 1
            ? Config()
            : LoopbackReply.Redirect(location
                .Replace("{authority}", request.Headers["Host"], StringComparison.Ordinal)
                .Replace("{path}", request.Target, StringComparison.Ordinal)));
        var logger = new CapturingLogger();
        using var fetcher = OwnedFetcher(origin.TrustedSdkHandler(), origin.BaseUrl, logger);

        var result = await fetcher.FetchAsync("\"v0\"", CancellationToken.None);

        result.Status.Should().Be(FetchStatus.Fetched, because: $"raw error: '{result.Error}'");
        result.ETag.Should().Be("\"v1\"");
        logger.AllMessages.Should().BeEmpty();
        origin.Requests.Should().HaveCount(2).And.OnlyContain(request =>
            request.Target == ConfigPath
            && request.Headers["If-None-Match"] == "\"v0\""
            && request.Headers["User-Agent"] == "confeature-dotnet-sdk/0.1.0"
            && !request.Headers.ContainsKey("Referer"));
    }

    [Fact]
    public async Task A_target_that_cannot_be_parsed_is_a_failed_fetch()
    {
        var logger = new CapturingLogger();
        using var handler = new StubHandler((_, _) => Task.FromResult(Redirect("http://[unparseable/" + TestSdkKey)));
        using var fetcher = OwnedFetcher(handler, TestBaseUrl, logger);

        var result = await fetcher.FetchAsync(null, CancellationToken.None);

        result.Error.Should().Be("HTTP 302");
        handler.Requested.Should().ContainSingle();
        AssertOneKeyFreeLogLine(logger, "HTTP 302", "unparseable");
    }

    [Theory]
    [InlineData(nameof(LoopbackStall.InHeaders))]
    [InlineData(nameof(LoopbackStall.InBody))]
    public async Task One_deadline_covers_the_redirect_and_the_body(string stall)
    {
        using var origin = new LoopbackServer(tls: true, request => request.Number == 1
            ? LoopbackReply.Redirect(request.Target)
            : Config(Enum.Parse<LoopbackStall>(stall)));
        var logger = new CapturingLogger();
        using var fetcher = OwnedFetcher(
            origin.TrustedSdkHandler(), origin.BaseUrl, logger, TimeSpan.FromSeconds(3));

        var result = await fetcher.FetchAsync(null, CancellationToken.None).WaitAsync(LongTimeout);

        origin.Requests.Should().HaveCount(2);
        result.Status.Should().Be(FetchStatus.Failed);
        result.Error.Should().Be("TIMEOUT");
        AssertOneKeyFreeLogLine(logger, "TIMEOUT", origin.Authority);
    }

    [Fact]
    public async Task Nothing_is_sent_after_the_deadline()
    {
        // The first hop answers late and ignores its token.
        var logger = new CapturingLogger();
        using var handler = new StubHandler(async (_, _) =>
        {
            await Task.Delay(TimeSpan.FromMilliseconds(500), CancellationToken.None);
            return Redirect(TestBaseUrl + ConfigPath);
        });
        using var fetcher = OwnedFetcher(handler, TestBaseUrl, logger, TimeSpan.FromMilliseconds(50));

        var result = await fetcher.FetchAsync(null, CancellationToken.None);

        handler.Requested.Should().ContainSingle();
        result.Error.Should().Be("TIMEOUT");
        AssertOneKeyFreeLogLine(logger, "TIMEOUT", "cdn.test");
    }

    [Fact]
    public async Task A_caller_that_cancels_between_hops_gets_CANCELLED()
    {
        using var caller = new CancellationTokenSource();
        var logger = new CapturingLogger();
        using var handler = new StubHandler((_, _) =>
        {
            caller.Cancel();
            return Task.FromResult(Redirect(TestBaseUrl + ConfigPath));
        });
        using var fetcher = OwnedFetcher(handler, TestBaseUrl, logger);

        var result = await fetcher.FetchAsync(null, caller.Token);

        handler.Requested.Should().ContainSingle();
        result.Error.Should().Be("CANCELLED");
        logger.AllMessages.Should().BeEmpty();
    }

    /// <summary>
    /// A customer's client keeps its own redirect policy: the SDK only names
    /// the downgrade that client did not follow.
    /// </summary>
    [Theory]
    [InlineData("http://other.test/config", "INSECURE_REDIRECT")]
    [InlineData("https://other.test/config", "HTTP 302")]
    public async Task A_customer_client_that_returns_a_redirect_is_only_classified(string location, string reason)
    {
        var logger = new CapturingLogger();
        using var handler = new StubHandler((_, _) => Task.FromResult(Redirect(location)));
        using var client = new HttpClient(handler);
        using var fetcher = CustomerFetcher(client, logger);

        var result = await fetcher.FetchAsync(null, CancellationToken.None);

        handler.Requested.Should().ContainSingle();
        result.Status.Should().Be(FetchStatus.Failed);
        result.Error.Should().Be(reason);
        AssertOneKeyFreeLogLine(logger, reason, "other.test");
    }

    [Fact]
    public async Task A_customer_client_that_left_https_itself_is_not_refused()
    {
        // The last request that client sent was already http.
        var logger = new CapturingLogger();
        using var handler = new StubHandler((request, _) =>
        {
            request.RequestUri = new Uri("http://followed.test/config");
            var response = Redirect("http://other.test/config");
            response.RequestMessage = request;
            return Task.FromResult(response);
        });
        using var client = new HttpClient(handler);
        using var fetcher = CustomerFetcher(client, logger);

        var result = await fetcher.FetchAsync(null, CancellationToken.None);

        result.Error.Should().Be("HTTP 302");
    }

    private static HttpResponseMessage Redirect(string location)
    {
        var response = new HttpResponseMessage(HttpStatusCode.Found);
        response.Headers.TryAddWithoutValidation("Location", location);
        return response;
    }

    private static void AssertOneKeyFreeLogLine(CapturingLogger logger, string reason, string targetText)
    {
        var line = logger.AllRendered.Should().ContainSingle().Subject;
        line.Should().EndWith("reason=" + reason);
        line.Should().NotContain("://").And.NotContain(targetText);
        foreach (var secret in TestSdkKey.Split('/').Where(part => part.Length == 22))
        {
            line.Should().NotContain(secret);
        }
    }

    /// <summary>Answers from a function and records the URLs requested.</summary>
    private sealed class StubHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _respond;

        public StubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> respond)
            => _respond = respond;

        public List<Uri?> Requested { get; } = new();

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Requested.Add(request.RequestUri);
            return _respond(request, cancellationToken);
        }
    }
}
