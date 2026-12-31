// SPDX-License-Identifier: MIT

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using Confeature.Client.Internal;
using Confeature.Client.Tests.TestUtils;
using FluentAssertions;
using Xunit;

namespace Confeature.Client.Tests.Wire;

/// <summary>
/// The request a fetch put on the wire (the first one, when it was
/// redirected), in the form both wire suites can
/// supply: the hermetic suite reads it from the captured
/// <c>HttpRequestMessage</c>, the live suite from the harness's
/// <c>GET /admin/requests</c>.
/// </summary>
/// <param name="Path">The request target exactly as sent, query excluded.</param>
/// <param name="Target">The request target as sent, query included.</param>
/// <param name="IfNoneMatch">The header's value, or <c>null</c> when it was not sent.</param>
/// <param name="Scheme">The scheme the origin was served on, when the suite knows it.</param>
/// <param name="Redirect">What the suite saw of the redirect, or <c>null</c> when it served none.</param>
internal sealed record SentRequest(
    string Path,
    string Target,
    string? IfNoneMatch,
    string? Scheme = null,
    ServedRedirect? Redirect = null);

/// <summary>What a suite that served a redirect counted.</summary>
/// <param name="Answered">How many times the origin answered with the redirect.</param>
/// <param name="HttpTargetRequests">How many requests the http target received.</param>
internal sealed record ServedRedirect(int Answered, int HttpTargetRequests);

/// <summary>
/// What a <c>wire-cases.json</c> case means for sdk-dotnet — ONE
/// implementation, shared by the hermetic suite (<see cref="WireCasesTests"/>,
/// a stub <c>HttpMessageHandler</c>) AND the live suite
/// (<see cref="WireCasesLiveTests"/>, real HTTP against the live-contract
/// harness, #923), so both are judged by the same rules.
/// </summary>
/// <remarks>
/// Mirrors sdk-go's <c>wire_case_assertions_test.go</c> (#921) and sdk-java's
/// <c>WireCaseAssertions</c> (#922).
/// </remarks>
internal static class WireCaseAssertions
{
    /// <summary>
    /// Every <c>given</c> field this consumer reads. A field outside this set
    /// FAILS the case (#803 FR-003): a new precondition is never ignored.
    /// </summary>
    private static readonly HashSet<string> KnownGivenFields = new(StringComparer.Ordinal)
    {
        "previousEtag", "sdkKey", "baseUrl", "originScheme",
    };

    /// <summary>
    /// Every <c>expected</c> field this consumer asserts. A field outside this
    /// set FAILS the case (#803 FR-003): a new expectation is never skipped.
    /// </summary>
    private static readonly HashSet<string> KnownExpectedFields = new(StringComparer.Ordinal)
    {
        "requestHeaderIfNoneMatch", "outcome", "resultingEtag", "hasConfig",
        "errorClass", "requestUrlPrefix", "requestPath",
        "downgradeTargetRequests", "failureReason",
    };

    /// <summary>
    /// Every top-level case field. A field outside this set FAILS the case
    /// (#803 FR-003), as sdk-go's <c>DisallowUnknownFields</c> decode does.
    /// </summary>
    private static readonly HashSet<string> KnownCaseFields = new(StringComparer.Ordinal)
    {
        "id", "description", "given", "server", "expected",
    };

    /// <summary>
    /// Every <c>server</c> field the behaviour adapter reads. A field outside
    /// this set FAILS the case (#803 FR-003): a new server behaviour knob is
    /// never ignored.
    /// </summary>
    private static readonly HashSet<string> KnownServerFields = new(StringComparer.Ordinal)
    {
        "status", "headers", "body", "bodyRef", "behavior", "redirect",
    };

    /// <summary>
    /// Every <c>server.redirect</c> field the suite serves. A field outside
    /// this set FAILS the case.
    /// </summary>
    private static readonly HashSet<string> KnownRedirectFields = new(StringComparer.Ordinal)
    {
        "status", "location",
    };

    /// <summary>Cached parse of <c>wire-cases.json</c>.</summary>
    private static readonly Lazy<JsonDocument> CorpusDoc = new(LoadCorpusDocument);

    /// <summary>Cached sdk-dotnet entry of <c>wire-cases-pending.json</c>: case id to ticket.</summary>
    private static readonly Lazy<Dictionary<string, string>> PendingDoc = new(LoadPendingCases);

    /// <summary>
    /// The corpus's cases this reader runs, in file order. A case pending for
    /// sdk-dotnet (<c>wire-cases-pending.json</c>, 1.4, #994) is left out BY
    /// NAME, under a proof that the entry is still true: this reader still
    /// cannot read it. The day it can, enumerating throws and the entry must go.
    /// </summary>
    public static IEnumerable<JsonElement> Cases
    {
        get
        {
            var pending = PendingDoc.Value;
            var all = CorpusDoc.Value.RootElement.GetProperty("cases").EnumerateArray().ToList();
            var missing = pending.Keys.Except(all.Select(c => c.GetProperty("id").GetString())).ToList();
            if (missing.Count > 0)
            {
                throw new InvalidOperationException(
                    $"wire-cases-pending.json lists {string.Join(", ", missing)} for sdk-dotnet, not in the corpus");
            }

            foreach (var c in all)
            {
                var id = c.GetProperty("id").GetString()!;
                if (!pending.TryGetValue(id, out var ticket))
                {
                    continue;
                }

                if (UnreadFields(c).Count == 0)
                {
                    throw new InvalidOperationException(
                        $"{id} is pending for sdk-dotnet ({ticket}) but this reader reads every field of it — "
                        + "remove it from wire-cases-pending.json and run it");
                }
            }

            return all.Where(c => !pending.ContainsKey(c.GetProperty("id").GetString()!)).ToList();
        }
    }

    /// <summary>The case-level / given / server / expected fields this reader does not read.</summary>
    public static IReadOnlyList<string> UnreadFields(JsonElement root)
    {
        static IEnumerable<string> Unread(JsonElement section, HashSet<string> known, string name) =>
            section.EnumerateObject().Where(p => !known.Contains(p.Name)).Select(p => $"{name}.{p.Name}");

        return Unread(root, KnownCaseFields, "case")
            .Concat(Unread(root.GetProperty("given"), KnownGivenFields, "given"))
            .Concat(Unread(root.GetProperty("server"), KnownServerFields, "server"))
            .Concat(root.GetProperty("server").TryGetProperty("redirect", out var redirect)
                ? Unread(redirect, KnownRedirectFields, "server.redirect")
                : Array.Empty<string>())
            .Concat(Unread(root.GetProperty("expected"), KnownExpectedFields, "expected"))
            .ToList();
    }

    private static Dictionary<string, string> LoadPendingCases()
    {
        var path = Path.Combine(WireFixturesDir(), "wire-cases-pending.json");
        using var doc = JsonDocument.Parse(File.ReadAllText(path));
        var result = new Dictionary<string, string>(StringComparer.Ordinal);
        if (doc.RootElement.GetProperty("pending").TryGetProperty("sdk-dotnet", out var entry))
        {
            var ticket = entry.GetProperty("ticket").GetString()!;
            foreach (var id in entry.GetProperty("cases").EnumerateArray())
            {
                result[id.GetString()!] = ticket;
            }
        }

        return result;
    }

    /// <summary>The directory holding <c>wire-cases.json</c> and its body fixtures.</summary>
    public static string WireFixturesDir() => Path.Combine(
        WorkspaceRoot.Path,
        "packages",
        "test-fixtures-sdk-parity",
        "fixtures");

    /// <summary>
    /// Fails on any case field this consumer does not read (#803 FR-003).
    /// </summary>
    public static void AssertCaseHasOnlyKnownFields(JsonElement root)
    {
        AssertOnlyKnownFields(root, KnownCaseFields, "case");
        AssertOnlyKnownFields(root.GetProperty("given"), KnownGivenFields, "given");
        AssertOnlyKnownFields(root.GetProperty("server"), KnownServerFields, "server");
        if (root.GetProperty("server").TryGetProperty("redirect", out var redirect))
        {
            AssertOnlyKnownFields(redirect, KnownRedirectFields, "server.redirect");
        }

        AssertOnlyKnownFields(root.GetProperty("expected"), KnownExpectedFields, "expected");
    }

    /// <summary>
    /// The key a suite configures its fetcher with: the corpus's
    /// <c>given.sdkKey</c> when the case pins one, else the suite's own
    /// default (the live suite's default is the case id, the key the harness
    /// seeds).
    /// </summary>
    public static string SdkKeyFor(JsonElement root, string defaultKey) =>
        ReadNullableString(root.GetProperty("given"), "sdkKey") ?? defaultKey;

    /// <summary>
    /// Judges one fetch of a case — the request it sent and the result it
    /// returned — by the corpus's expectations.
    /// </summary>
    public static void AssertWireCase(JsonElement root, string sdkKey, SentRequest sent, FetchResult result)
    {
        AssertCaseHasOnlyKnownFields(root);
        AssertRequest(root, sdkKey, sent);
        AssertRedirect(root, sent);
        AssertOutcome(root, result);
        AssertFailureReason(root, sdkKey, result);
    }

    /// <summary>
    /// Maps sdk-dotnet's stringly-typed <see cref="FetchResult.Error"/> onto
    /// the corpus's normalised error-class vocabulary:
    /// <list type="bullet">
    ///   <item><description><c>MALFORMED_JSON</c> → <c>parseFailed</c></description></item>
    ///   <item><description><c>HTTP 403</c> / <c>HTTP 404</c> / <c>INVALID_SDK_KEY</c> → <c>invalidSdkKey</c> (per ConfigCat only 403/404 are invalid-SDK-key statuses; 401 is a generic retryable failure)</description></item>
    ///   <item><description><c>HTTP &lt;other-non-2xx&gt;</c> → <c>fetchFailed</c></description></item>
    ///   <item><description><c>TIMEOUT</c> → <c>timeout</c></description></item>
    ///   <item><description><c>NETWORK_ERROR</c> / <c>CANCELLED</c> / <c>INSECURE_REDIRECT</c> / <c>TOO_MANY_REDIRECTS</c> → <c>fetchFailed</c></description></item>
    /// </list>
    /// A missing reason or one outside that list maps to
    /// <c>unmapped:&lt;reason&gt;</c>, which matches no corpus class — so it
    /// FAILS, like sdk-go's <c>goErrorToClass</c>. Folding the unknown into
    /// <c>fetchFailed</c> would let any unexpected failure pass every
    /// <c>fetchFailed</c> case.
    /// </summary>
    public static string MapDotnetErrorToClass(string? raw)
    {
        switch (raw)
        {
            case "MALFORMED_JSON":
                return "parseFailed";
            case "HTTP 403":
            case "HTTP 404":
            case "INVALID_SDK_KEY":
                return "invalidSdkKey";
            case "TIMEOUT":
                return "timeout";
            case "NETWORK_ERROR":
            case "CANCELLED":
            case ConfigFetcher.InsecureRedirect:
            case ConfigFetcher.TooManyRedirects:
                return "fetchFailed";
            case null:
                return "unmapped:<none>";
        }

        return raw.StartsWith("HTTP ", StringComparison.Ordinal) ? "fetchFailed" : "unmapped:" + raw;
    }

    /// <summary>Reads a string property, or <c>null</c> when absent or not a string.</summary>
    public static string? ReadNullableString(JsonElement parent, string key)
    {
        if (!parent.TryGetProperty(key, out var el))
        {
            return null;
        }

        return el.ValueKind == JsonValueKind.String ? el.GetString() : null;
    }

    /// <summary>
    /// The request side: the exact path as sent (compared byte for byte), no
    /// legacy <c>/v2/</c> prefix, a custom base leading the URL, and the
    /// If-None-Match round-trip.
    /// </summary>
    private static void AssertRequest(JsonElement root, string sdkKey, SentRequest sent)
    {
        var given = root.GetProperty("given");
        var expected = root.GetProperty("expected");

        // URL shape (#803 FR-001): ConfigCat's <baseURL>/configuration-files/
        // <sdkKey>/config_v6.json, the key's exact bytes. Compared on the
        // path, so a query string (#807) never breaks it.
        var wantedPath = ReadNullableString(expected, "requestPath")
            ?? "/configuration-files/" + sdkKey + "/config_v6.json";
        sent.Path.Should().Be(wantedPath, because: "the SDK MUST request the path the CDN serves");
        sent.Target.Should().NotContain("/v2/", because: "the legacy /v2/ prefix is gone (#803)");

        // A custom base must lead the request URL (custom-base-url). Checked
        // on the fetcher's Url — the one place the URL Fetch GETs is built —
        // so the check holds whatever host the suite really talks to.
        var baseUrl = ReadNullableString(given, "baseUrl");
        var prefix = ReadNullableString(expected, "requestUrlPrefix");
        (baseUrl is null).Should().Be(
            prefix is null,
            because: "given.baseUrl and expected.requestUrlPrefix come together");
        if (baseUrl is not null)
        {
            using var custom = new ConfigFetcher(
                httpClient: null,
                baseUrl: baseUrl,
                sdkKey: sdkKey,
                version: "0.0.0-wire-test",
                timeout: TimeSpan.FromSeconds(1),
                logger: new CapturingLogger());
            custom.Url.Should().NotBeNull();
            custom.Url!.AbsoluteUri.Should().StartWith(prefix);
        }

        // If-None-Match three-state semantics: absent (don't assert),
        // explicit null (header MUST NOT be sent), explicit string
        // (header MUST equal exact value).
        if (expected.TryGetProperty("requestHeaderIfNoneMatch", out var inmEl))
        {
            if (inmEl.ValueKind == JsonValueKind.Null)
            {
                sent.IfNoneMatch.Should().BeNull(
                    because: "a case with previousEtag=null MUST NOT send If-None-Match");
            }
            else
            {
                sent.IfNoneMatch.Should().Be(inmEl.GetString());
            }
        }
    }

    /// <summary>
    /// Checks that the suite served what the case describes, then that the
    /// http target received exactly the allowed number of requests.
    /// </summary>
    private static void AssertRedirect(JsonElement root, SentRequest sent)
    {
        var id = root.GetProperty("id").GetString();
        var scheme = ReadNullableString(root.GetProperty("given"), "originScheme");
        if (scheme is not null)
        {
            Assert.True(sent.Scheme == scheme, $"{id}: origin scheme: expected {scheme}, got {sent.Scheme ?? "none"}");
        }

        var counted = root.GetProperty("expected").TryGetProperty("downgradeTargetRequests", out var allowed);
        if (!counted && !root.GetProperty("server").TryGetProperty("redirect", out _))
        {
            return;
        }

        Assert.True(sent.Redirect?.Answered == 1, $"{id}: redirects served: expected 1, got {sent.Redirect?.Answered ?? 0}");
        if (counted)
        {
            var got = sent.Redirect!.HttpTargetRequests;
            Assert.True(
                got == allowed.GetInt32(),
                $"{id}: requests to the http downgrade target: expected {allowed.GetInt32()}, got {got}");
        }
    }

    /// <summary>Checks the fixed reason, and that it carries neither the key nor a URL.</summary>
    private static void AssertFailureReason(JsonElement root, string sdkKey, FetchResult result)
    {
        var wanted = ReadNullableString(root.GetProperty("expected"), "failureReason");
        if (wanted is null)
        {
            return;
        }

        var id = root.GetProperty("id").GetString();
        Assert.True(
            string.Equals(result.Error, wanted, StringComparison.OrdinalIgnoreCase),
            $"{id}: failure reason: expected {wanted}, got {result.Error}");
        result.Error.Should().NotContain(sdkKey).And.NotContain("://");
    }

    /// <summary>
    /// Maps the fetcher's typed status and reason code onto the corpus's
    /// <c>{fetched, notModified, failed}</c> x errorClass vocabulary, and
    /// checks <c>hasConfig</c>.
    /// </summary>
    private static void AssertOutcome(JsonElement root, FetchResult result)
    {
        var id = root.GetProperty("id").GetString();
        var expected = root.GetProperty("expected");
        var outcome = expected.GetProperty("outcome").GetString();
        var because = $"{id}: corpus expects '{outcome}' (raw error: '{result.Error}')";
        switch (outcome)
        {
            case "fetched":
                result.Status.Should().Be(FetchStatus.Fetched, because);
                AssertResultingEtag(expected, result);
                result.Body.ValueKind.Should().NotBe(
                    JsonValueKind.Undefined,
                    because: "Body must be populated on fetched outcome");
                break;

            case "notModified":
                result.Status.Should().Be(FetchStatus.NotModified, because);
                AssertResultingEtag(expected, result);

                // 304 carries no body; the fetcher's contract is that
                // RawBody stays null on NotModified.
                result.RawBody.Should().BeNull(
                    because: "Body must be unset on notModified outcome");
                break;

            case "failed":
                result.Status.Should().Be(FetchStatus.Failed, because);
                MapDotnetErrorToClass(result.Error).Should().Be(
                    expected.GetProperty("errorClass").GetString(),
                    because: $"errorClass mapped from raw='{result.Error}'");
                break;

            default:
                throw new InvalidOperationException(
                    $"Unknown outcome value in corpus: '{outcome}'");
        }

        AssertHasConfig(expected, result);
    }

    private static void AssertHasConfig(JsonElement expected, FetchResult result)
    {
        if (expected.TryGetProperty("hasConfig", out var hasConfigEl))
        {
            (result.Status == FetchStatus.Fetched).Should().Be(
                hasConfigEl.GetBoolean(),
                because: "hasConfig is true exactly when this fetch delivered a config");
        }
    }

    private static void AssertResultingEtag(JsonElement expected, FetchResult result)
    {
        if (expected.TryGetProperty("resultingEtag", out var etag)
            && etag.ValueKind == JsonValueKind.String)
        {
            result.ETag.Should().Be(etag.GetString());
        }
    }

    private static void AssertOnlyKnownFields(JsonElement section, HashSet<string> known, string sectionName)
    {
        foreach (var prop in section.EnumerateObject())
        {
            known.Should().Contain(
                prop.Name,
                because: $"wire-cases '{sectionName}.{prop.Name}' has no .NET adapter — read it, never skip it");
        }
    }

    private static JsonDocument LoadCorpusDocument()
    {
        var corpusPath = Path.Combine(WireFixturesDir(), "wire-cases.json");
        var doc = JsonDocument.Parse(File.ReadAllText(corpusPath));
        if (doc.RootElement.GetProperty("cases").GetArrayLength() == 0)
        {
            throw new InvalidOperationException("wire-cases.json carries no cases");
        }

        return doc;
    }
}
