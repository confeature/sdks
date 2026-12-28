// SPDX-License-Identifier: MIT

/// What a `wire-cases.json` case means for sdk-dart — ONE implementation,
/// shared by the hermetic suite (`wire_cases_test.dart`, a raw loopback
/// responder or a MockClient) AND the live suite
/// (`wire_cases_live_test.dart`, real HTTP against the live-contract
/// harness, #923), so both are judged by the same rules. The request is
/// passed in SDK-neutral form ([SentRequest]): the hermetic suite reads it
/// from the bytes or the captured request, the live suite from the
/// harness's `GET /admin/requests`.
///
/// Mirrors sdk-go's `wire_case_assertions_test.go` (#921) and sdk-java's
/// `WireCaseAssertions` (#922). Not a `_test.dart` file: `dart test` runs
/// it only through the two suites that import it.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

// ignore: depend_on_referenced_packages
import 'package:confeature/src/internal/config_fetcher.dart';
import 'package:confeature/confeature.dart';

import '../workspace_root.dart';

/// Every `given` / `expected` field this consumer reads. A corpus field
/// outside these sets FAILS the case (#803 FR-003), so a new expectation
/// can never be skipped silently.
const Set<String> _knownGiven = {
  'previousEtag',
  'sdkKey',
  'baseUrl',
  'originScheme',
};
const Set<String> _knownExpected = {
  'outcome',
  'errorClass',
  'hasConfig',
  'resultingEtag',
  'requestHeaderIfNoneMatch',
  'requestUrlPrefix',
  'requestPath',
  'downgradeTargetRequests',
  'failureReason',
};

/// The directory holding `wire-cases.json` and its body fixtures.
String wireFixturesDir() =>
    '${findWorkspaceRoot()}/packages/test-fixtures-sdk-parity/fixtures';

/// The corpus's cases this reader runs, in file order. Throws when it
/// carries none. A case pending for sdk-dart (`wire-cases-pending.json`,
/// 1.4, #994) is left out BY NAME, under a proof that the entry is still
/// true: this reader still cannot read it. The day it can, loading throws
/// and the entry must go.
List<Map<String, dynamic>> loadWireCases() {
  final raw = File('${wireFixturesDir()}/wire-cases.json').readAsStringSync();
  final corpus = jsonDecode(raw) as Map<String, dynamic>;
  final all = (corpus['cases'] as List).cast<Map<String, dynamic>>();
  final pending = pendingWireCases();
  final ids = all.map((c) => c['id'] as String).toSet();
  final missing = pending.keys.where((id) => !ids.contains(id)).toList();
  if (missing.isNotEmpty) {
    throw StateError(
        'wire-cases-pending.json lists $missing for sdk-dart, not in the corpus');
  }
  for (final c in all.where((c) => pending.containsKey(c['id']))) {
    if (unreadFields(c).isEmpty) {
      throw StateError(
          "${c['id']} is pending for sdk-dart (${pending[c['id']]}) but this "
          'reader reads every field of it — remove it from wire-cases-pending.json and run it');
    }
  }
  final cases = all.where((c) => !pending.containsKey(c['id'])).toList();
  if (cases.isEmpty) {
    throw StateError('wire-cases.json MUST ship at least one case');
  }
  return cases;
}

/// sdk-dart's entry of `wire-cases-pending.json`: case id -> ticket.
Map<String, String> pendingWireCases() {
  final raw =
      File('${wireFixturesDir()}/wire-cases-pending.json').readAsStringSync();
  final entry = ((jsonDecode(raw) as Map<String, dynamic>)['pending']
      as Map<String, dynamic>)['sdk-dart'] as Map<String, dynamic>?;
  if (entry == null) return {};
  return {
    for (final id in (entry['cases'] as List).cast<String>())
      id: entry['ticket'] as String
  };
}

/// The `given` / `expected` fields of a case this reader does not read.
List<String> unreadFields(Map<String, dynamic> c) => [
      ..._given(c).keys.toSet().difference(_knownGiven),
      ..._expected(c).keys.toSet().difference(_knownExpected),
    ];

/// The request the fetcher sent (the first one, when it was redirected), as
/// the suite observed it.
final class SentRequest {
  /// A request with its [path], full [target] and [ifNoneMatch] header.
  const SentRequest(
    this.path,
    this.target,
    this.ifNoneMatch, {
    this.originScheme,
    this.redirectSent = false,
    this.downgradeTargetRequests,
  });

  /// The path as SENT, still percent-encoded, with any query (the version
  /// carrier, #807) cut off.
  final String path;

  /// The request target as sent, query included.
  final String target;

  /// The If-None-Match header's value, or `null` when it was not sent.
  final String? ifNoneMatch;

  /// The scheme the origin was served on, or `null` when the suite served it
  /// on none.
  final String? originScheme;

  /// Whether the origin really answered with the case's redirect.
  final bool redirectSent;

  /// How many requests reached the http target of a redirect, or `null` when
  /// the suite counted none.
  final int? downgradeTargetRequests;
}

/// The key a suite configures its fetcher with: the corpus's
/// `given.sdkKey` when the case pins one, else the suite's own default
/// (the live suite's default is the case id, the key the harness seeds).
String sdkKeyFor(Map<String, dynamic> c, String defaultKey) =>
    (_given(c)['sdkKey'] as String?) ?? defaultKey;

/// Fails on any `given` or `expected` field this consumer does not read
/// (#803 FR-003).
void expectOnlyKnownFields(Map<String, dynamic> c) {
  final id = c['id'];
  expect(_given(c).keys.toSet().difference(_knownGiven), isEmpty,
      reason: "Case '$id': unknown given field(s) — no adapter");
  expect(_expected(c).keys.toSet().difference(_knownExpected), isEmpty,
      reason: "Case '$id': unknown expected field(s) — no adapter");
}

/// Judges one fetch of case [c] — the request it [sent] and the [result]
/// it returned — by the corpus's expectations.
void expectWireCase(
  Map<String, dynamic> c,
  String sdkKey,
  SentRequest sent,
  FetchResult result,
) {
  expectOnlyKnownFields(c);
  _expectRequest(c, sdkKey, sent);
  _expectRedirect(c, sent);
  _expectOutcome(c, result);
  _expectFailureReason(c, sdkKey, result);
}

/// Map Dart's stringly-typed `FetchResult.error` onto the corpus's
/// normalised error-class vocabulary.
///
/// The fetcher emits FIXED reason codes only (#803 FR-002): `MALFORMED_JSON`,
/// `HTTP <status>`, `INVALID_SDK_KEY`, `INVALID_REQUEST`, `TIMEOUT`,
/// `INSECURE_REDIRECT`, `TOO_MANY_REDIRECTS`, `NETWORK_ERROR` and
/// `FETCH_EXCEPTION`. HTTP 403 and 404 both map to
/// `invalidSdkKey` (per ConfigCat only 403/404 are invalid-SDK-key statuses;
/// 401 is a generic retryable failure).
///
/// A missing reason or one outside that list maps to `unmapped:<reason>`,
/// which matches no corpus class — so it FAILS, like sdk-go's
/// `goErrorToClass`. Folding the unknown into `fetchFailed` would let any
/// unexpected failure pass every `fetchFailed` case.
String dartErrorToClass(String? error) {
  switch (error) {
    case null:
      return 'unmapped:<none>';
    case 'MALFORMED_JSON':
      return 'parseFailed';
    case 'HTTP 403' || 'HTTP 404' || 'INVALID_SDK_KEY':
      return 'invalidSdkKey';
    case 'TIMEOUT':
      return 'timeout';
    case 'NETWORK_ERROR' ||
          'FETCH_EXCEPTION' ||
          'INVALID_REQUEST' ||
          'INSECURE_REDIRECT' ||
          'TOO_MANY_REDIRECTS':
      return 'fetchFailed';
  }
  return error.startsWith('HTTP ') ? 'fetchFailed' : 'unmapped:$error';
}

/// The request side: the exact path as sent (compared byte for byte), no
/// legacy `/v2/` prefix, a custom base leading the URL, and the
/// If-None-Match round-trip.
void _expectRequest(Map<String, dynamic> c, String sdkKey, SentRequest sent) {
  final id = c['id'];
  final given = _given(c);
  final expected = _expected(c);

  // URL shape (#803 FR-001): ConfigCat's `<baseUrl>/configuration-files/
  // <sdkKey>/config_v6.json`, the key's exact bytes.
  final wantedPath = (expected['requestPath'] as String?) ??
      '/configuration-files/$sdkKey/config_v6.json';
  expect(sent.path, equals(wantedPath),
      reason: "Case '$id': request path ON THE WIRE");
  expect(sent.target, isNot(contains('/v2/')),
      reason: "Case '$id': the legacy /v2/ prefix is gone (#803)");

  // A custom base must lead the request URL (custom-base-url). Checked on
  // the fetcher's `url` — the one place the URL `fetch` GETs is built — so
  // the check holds whatever host the suite really talks to.
  final baseUrl = given['baseUrl'] as String?;
  final prefix = expected['requestUrlPrefix'] as String?;
  expect(baseUrl == null, equals(prefix == null),
      reason: 'given.baseUrl and expected.requestUrlPrefix come together');
  if (baseUrl != null) {
    final custom = ConfigFetcher(
      sdkKey: sdkKey,
      version: '0.0.0-wire-test',
      logger: StderrLogger(level: LogLevel.off),
      baseUrl: baseUrl,
    );
    try {
      expect(custom.url, startsWith(prefix!),
          reason: "Case '$id': request URL prefix");
    } finally {
      custom.close();
    }
  }

  // If-None-Match three-state semantics: absent (don't assert), explicit
  // null (header MUST NOT be sent), explicit string (header MUST equal).
  if (expected.containsKey('requestHeaderIfNoneMatch')) {
    final wanted = expected['requestHeaderIfNoneMatch'];
    if (wanted == null) {
      expect(sent.ifNoneMatch, isNull,
          reason: 'previousEtag=null MUST NOT send an If-None-Match');
    } else {
      expect(sent.ifNoneMatch, equals(wanted));
    }
  }
}

/// The redirect side: the suite served what the case describes, and the http
/// target received exactly the allowed number of requests.
void _expectRedirect(Map<String, dynamic> c, SentRequest sent) {
  final id = c['id'];
  final scheme = _given(c)['originScheme'];
  if (scheme != null && sent.originScheme != scheme) {
    fail('$id: origin served on ${sent.originScheme}, not $scheme');
  }
  if ((c['server'] as Map)['redirect'] != null && !sent.redirectSent) {
    fail('$id: the origin never sent the redirect');
  }
  final allowed = _expected(c)['downgradeTargetRequests'];
  if (allowed != null && sent.downgradeTargetRequests != allowed) {
    fail('$id: requests to the http downgrade target: '
        'expected $allowed, got ${sent.downgradeTargetRequests}');
  }
}

/// The fixed failure reason, compared in lower case, and that it carries
/// neither the key nor a URL.
void _expectFailureReason(
  Map<String, dynamic> c,
  String sdkKey,
  FetchResult result,
) {
  final wanted = _expected(c)['failureReason'];
  if (wanted == null) return;
  final reason = result.error ?? '';
  expect(reason.toLowerCase(), contains(wanted),
      reason: '${c['id']}: failure reason');
  expect(reason, isNot(contains(sdkKey)),
      reason: '${c['id']}: the failure reason carries the SDK key');
  expect(reason, isNot(contains('://')),
      reason: '${c['id']}: the failure reason carries a URL');
}

/// Maps the fetcher's status and reason code onto the corpus's
/// `{fetched, notModified, failed}` × errorClass vocabulary, and checks
/// `hasConfig`.
void _expectOutcome(Map<String, dynamic> c, FetchResult result) {
  final id = c['id'];
  final expected = _expected(c);
  final hasConfig = expected['hasConfig'];
  if (hasConfig is bool) {
    expect(result.body != null, equals(hasConfig),
        reason: "Case '$id': hasConfig");
  }
  final resultingEtag = expected['resultingEtag'];
  final outcome = expected['outcome'] as String;
  switch (outcome) {
    case 'fetched':
      expect(result.status, equals(FetchStatus.fetched),
          reason: "Case '$id' expected 'fetched' but got "
              '${result.status} (error=${result.error})');
      expect(result.body, isNotNull);
      if (resultingEtag is String) expect(result.etag, equals(resultingEtag));
    case 'notModified':
      expect(result.status, equals(FetchStatus.notModified),
          reason: "Case '$id' expected 'notModified' but got "
              '${result.status} (error=${result.error})');
      expect(result.body, isNull,
          reason: 'Body must be unset on notModified outcome');
      if (resultingEtag is String) expect(result.etag, equals(resultingEtag));
    case 'failed':
      expect(result.status, equals(FetchStatus.failed),
          reason: "Case '$id' expected 'failed' but got "
              '${result.status} (body=${result.body})');
      final mapped = dartErrorToClass(result.error);
      expect(mapped, equals(expected['errorClass']),
          reason: "Case '$id' expected errorClass="
              "${expected['errorClass']} but mapped='$mapped' "
              'from raw error=${result.error}');
    default:
      fail("Unknown outcome value in corpus: '$outcome'");
  }
}

Map<String, dynamic> _given(Map<String, dynamic> c) =>
    (c['given'] as Map).cast<String, dynamic>();

Map<String, dynamic> _expected(Map<String, dynamic> c) =>
    (c['expected'] as Map).cast<String, dynamic>();
