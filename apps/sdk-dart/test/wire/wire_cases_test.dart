// SPDX-License-Identifier: MIT

/// Wire-protocol fixture suite (Dart consumer).
///
/// Drives `package:confeature`'s `ConfigFetcher` against each case in
/// `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The
/// corpus is the language-agnostic contract; this file is the Dart
/// consumer that maps Dart's `FetchResult` shape onto the corpus's
/// normalised `{fetched, notModified, failed}` × `{fetchFailed,
/// timeout, parseFailed, invalidSdkKey}` vocabulary.
///
/// The Dart SDK encodes its failure reason as a string in
/// `FetchResult.error` rather than a typed enum (sdk-node ships
/// `SdkErrorCode`; this maps the string form back to the same
/// vocabulary). When a future revision of `ConfigFetcher` switches to
/// a typed enum, update `dartErrorToClass` (wire_case_assertions.dart).
///
/// See epic #146 (contract testing framework) + #148 (this suite) +
/// spec 112.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

// ignore: depend_on_referenced_packages
import 'package:confeature/src/internal/config_fetcher.dart';
import 'package:confeature/confeature.dart';

import '../loopback_server.dart';
import 'wire_case_assertions.dart';

const String _sdkKey =
    'confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';

const String _defaultBaseUrl = 'https://cdn.test.confeature.io';

/// Resolve a `server.bodyRef` or `server.body` into a raw response body.
///
/// `bodyRef` points to a sibling fixture JSON loaded verbatim; `body`
/// is the raw string used for malformed / wrong-shape payloads.
String? _resolveBody(Map<String, dynamic> server) {
  final bodyRef = server['bodyRef'];
  if (bodyRef is String && bodyRef.isNotEmpty) {
    return File('${wireFixturesDir()}/$bodyRef').readAsStringSync();
  }
  final body = server['body'];
  if (body is String) return body;
  return null;
}

void main() {
  final cases = loadWireCases();

  // A pending case is reported by name, never dropped (1.4, #994); its
  // proof (this reader still cannot read it) runs in loadWireCases.
  pendingWireCases().forEach((id, ticket) {
    test('case $id is pending ($ticket)', () {},
        skip: 'pending ($ticket): this reader cannot read it yet');
  });

  // The error-class mapping fails closed: a missing or unknown reason maps
  // to no corpus class, so it can never pass a fetchFailed case (the old
  // fold to fetchFailed did).
  group('dartErrorToClass', () {
    test('fails closed on a missing or unknown reason', () {
      expect(dartErrorToClass(null), startsWith('unmapped:'));
      expect(dartErrorToClass('SOME_NEW_REASON'), startsWith('unmapped:'));
    });

    test('maps every fixed reason the fetcher emits', () {
      const wanted = {
        'MALFORMED_JSON': 'parseFailed',
        'HTTP 403': 'invalidSdkKey',
        'HTTP 404': 'invalidSdkKey',
        'INVALID_SDK_KEY': 'invalidSdkKey',
        'HTTP 500': 'fetchFailed',
        'TIMEOUT': 'timeout',
        'NETWORK_ERROR': 'fetchFailed',
        'INSECURE_REDIRECT': 'fetchFailed',
        'TOO_MANY_REDIRECTS': 'fetchFailed',
        'FETCH_EXCEPTION': 'fetchFailed',
        'INVALID_REQUEST': 'fetchFailed',
      };
      wanted.forEach((raw, cls) =>
          expect(dartErrorToClass(raw), equals(cls), reason: 'raw=$raw'));
    });
  });

  group('wire-cases (#148)', () {
    // A failure here fails every case that needs https; none is skipped.
    late LoopbackTls tls;
    setUpAll(() async => tls = await LoopbackTls.create());

    for (final c in cases) {
      test(c['id'] as String, () => _runWireCase(c, tls));
    }
  });
}

/// Serves case [c], fetches it once and judges it by the shared rules.
Future<void> _runWireCase(Map<String, dynamic> c, LoopbackTls tls) async {
  expectOnlyKnownFields(c);
  final given = (c['given'] as Map).cast<String, dynamic>();
  final server = (c['server'] as Map).cast<String, dynamic>();
  final sdkKey = sdkKeyFor(c, _sdkKey);

  // A plain "respond" case at the default base URL is served by a raw
  // loopback TCP responder through the SDK's REAL transport: the request
  // line is judged as the bytes received, never a `Uri` the client could
  // normalise or re-encode (#803 brief item 4). A case with its own
  // `baseUrl` (a host loopback cannot answer for) or a non-respond
  // behaviour keeps the MockClient.
  final servedRaw = (server['behavior'] ?? 'respond') == 'respond' &&
      given['baseUrl'] == null;
  final served = servedRaw ? await _serveRaw(c, tls) : _serveThroughMock(c);

  final fetcher = ConfigFetcher(
    sdkKey: sdkKey,
    version: '0.0.0-wire-test',
    logger: StderrLogger(level: LogLevel.off),
    baseUrl: served.baseUrl,
    requestTimeout: served.timeout,
    httpClient: served.client,
  );
  final FetchResult result;
  try {
    result = await fetcher.fetch(given['previousEtag'] as String?);
  } finally {
    fetcher.close();
    await served.close();
  }
  expectWireCase(c, sdkKey, served.sent(), result);
}

/// A case ready to be fetched, and what its server saw afterwards.
typedef _Served = ({
  String baseUrl,
  http.Client? client,
  Duration timeout,
  Future<void> Function() close,
  SentRequest Function() sent,
});

/// Serves [c] on loopback: the origin on the scheme the case asks for, and,
/// for a redirect, an http target that gives the case's own valid answer, so
/// a fetcher that follows a downgrade succeeds there and fails the case.
Future<_Served> _serveRaw(Map<String, dynamic> c, LoopbackTls tls) async {
  final server = (c['server'] as Map).cast<String, dynamic>();
  final redirect = (server['redirect'] as Map?)?.cast<String, dynamic>();
  final answer = RawAnswer(
    server['status'] as int,
    headers: ((server['headers'] as Map?) ?? const {}).cast<String, String>(),
    body: _resolveBody(server),
  );
  final https = (c['given'] as Map)['originScheme'] == 'https';
  final httpTarget =
      redirect == null ? null : await LoopbackServer.start((_) => answer);
  late final LoopbackServer origin;
  var redirectSent = false;
  origin = await LoopbackServer.start((head) {
    if (redirect == null || redirectSent) return answer;
    redirectSent = true;
    return RawAnswer.redirect(
      _location(redirect['location'] as String, head.target, origin.authority,
          httpTarget!.authority),
      status: redirect['status'] as int,
    );
  }, tls: https ? tls : null);
  return (
    baseUrl: origin.baseUrl,
    client: https ? tls.newClient() : null,
    timeout: _standardTimeout,
    close: () async {
      await origin.close();
      await httpTarget?.close();
    },
    sent: () => _sentOnWire(origin, httpTarget, redirectSent: redirectSent),
  );
}

/// Resolves a redirect's template: `{origin}` is the http target's address
/// in an http Location and the origin's own in an https one, `{samePath}`
/// the target of the request being redirected.
String _location(
  String template,
  String samePath,
  String origin,
  String httpTarget,
) =>
    template
        .replaceAll(
            '{origin}', template.startsWith('http://') ? httpTarget : origin)
        .replaceAll('{samePath}', samePath);

/// Serves [c] through a MockClient. It has no wire to judge a request path
/// on, no TLS and no redirect, so a case that needs one of them fails.
_Served _serveThroughMock(Map<String, dynamic> c) {
  final id = c['id'];
  final given = (c['given'] as Map).cast<String, dynamic>();
  final server = (c['server'] as Map).cast<String, dynamic>();
  expect((c['expected'] as Map).containsKey('requestPath'), isFalse,
      reason: "Case '$id': requestPath is judged on the wire only — "
          'no raw-wire adapter for this case');
  expect(server['redirect'] ?? given['originScheme'], isNull,
      reason: "Case '$id': a redirect or an origin scheme is served on "
          'loopback only — no adapter for this case');
  http.BaseRequest? captured;
  final (mock, timeout) = _mockTransport(
    (server['behavior'] as String?) ?? 'respond',
    server,
    _resolveBody(server),
    (req) => captured = req,
  );
  return (
    baseUrl: (given['baseUrl'] as String?) ?? _defaultBaseUrl,
    client: mock,
    timeout: timeout,
    close: () async {},
    sent: () => _sentThroughMock(captured),
  );
}

/// The fetcher's request budget for every behaviour but "timeout".
const Duration _standardTimeout = Duration(seconds: 30);

/// Build the MockClient for a case that is not served raw, and the request
/// timeout it needs. [onRequest] receives each request the client sees.
///
/// `server.behavior` (#490) selects how the mock transport acts:
///   - "respond" (default / absent): deliver status + headers + body.
///   - "timeout": never complete within the SDK's request timeout → the
///     fetcher's `.timeout(...)` path → TimeoutException → the `timeout`
///     error class. Its deadline is short so the suite stays fast.
///   - "close-mid-response": deliver a 200 + start the body, then drop the
///     connection mid-read (the body stream errors) → the fetcher's
///     body-read failure → ClientException → `fetchFailed` (NOT
///     `parseFailed`: a truncated body is a transport failure, not a
///     JSON-shape error).
/// An unrecognised behaviour FAILS the case loudly (never falls through to
/// "respond").
(http.Client, Duration) _mockTransport(
  String behavior,
  Map<String, dynamic> server,
  String? bodyText,
  void Function(http.BaseRequest) onRequest,
) {
  final status = server['status'] as int;
  // `package:http` exposes response headers via a case-sensitive
  // lower-case lookup (`response.headers['etag']`). The corpus ships
  // canonical HTTP-style mixed case (`ETag`), so lower-case every header
  // before handing it to MockClient — anything else hides the ETag from
  // the fetcher.
  final headers = <String, String>{};
  final serverHeaders = server['headers'];
  if (serverHeaders is Map) {
    for (final entry in serverHeaders.entries) {
      headers[entry.key.toString().toLowerCase()] = entry.value.toString();
    }
  }

  switch (behavior) {
    case 'respond':
      return (
        MockClient((req) async {
          onRequest(req);
          return http.Response(bodyText ?? '', status, headers: headers);
        }),
        _standardTimeout,
      );
    case 'timeout':
      return (
        MockClient.streaming((req, _) async {
          onRequest(req);
          // Never complete: the fetcher's `.timeout(...)` cancels the
          // in-flight request and reports the timeout error class.
          return Completer<http.StreamedResponse>().future;
        }),
        const Duration(milliseconds: 100),
      );
    case 'close-mid-response':
      return (
        MockClient.streaming((req, _) async {
          onRequest(req);
          // Begin a 200 body, then error the stream mid-read: the partial
          // chunk lands, then the connection "drops". The fetcher's body
          // read (Response.fromStream → toBytes) sees the error and
          // rethrows as a ClientException → fetchFailed.
          final full = bodyText ?? '{"p":{"s":"partial';
          final cut = (full.length / 2).ceil().clamp(1, full.length);
          final partial = full.substring(0, cut);
          final stream = () async* {
            yield utf8.encode(partial);
            throw http.ClientException(
              'Connection closed mid-response',
              Uri.parse('https://cdn.test.confeature.io'),
            );
          }();
          return http.StreamedResponse(stream, status, headers: headers);
        }),
        _standardTimeout,
      );
    default:
      fail("wire-cases: unsupported server.behavior '$behavior' "
          '— no adapter');
  }
}

/// The request [origin] received (the first one, when it was redirected),
/// read from its bytes, and what reached the [httpTarget] of a redirect.
SentRequest _sentOnWire(
  LoopbackServer origin,
  LoopbackServer? httpTarget, {
  required bool redirectSent,
}) {
  // A socket error before the request head leaves `heads` empty; this
  // check names the cause the length check below cannot.
  expect(origin.errors, isEmpty,
      reason: 'raw test server: socket error(s) while serving the request');
  expect(origin.heads, httpTarget == null ? hasLength(1) : isNotEmpty,
      reason: 'Fetcher MUST issue exactly one HTTP request to the origin, '
          'plus the redirects it follows');
  final head = origin.heads.first;
  final requestLine = latin1.decode(head.requestLine);
  final parts = requestLine.split(' ');
  expect(parts, hasLength(3), reason: 'request line: $requestLine');
  expect(parts[0], equals('GET'));
  expect(parts[2], equals('HTTP/1.1'));
  final target = head.target;
  final q = target.indexOf('?');
  return SentRequest(
    q < 0 ? target : target.substring(0, q),
    target,
    head.header('if-none-match'),
    originScheme: origin.scheme,
    redirectSent: redirectSent,
    downgradeTargetRequests: httpTarget?.heads.length,
  );
}

/// The request the MockClient captured.
SentRequest _sentThroughMock(http.BaseRequest? captured) {
  expect(captured, isNotNull,
      reason: 'Fetcher MUST issue exactly one HTTP request');
  final req = captured!;
  return SentRequest(
    req.url.path,
    req.url.hasQuery ? '${req.url.path}?${req.url.query}' : req.url.path,
    req.headers['If-None-Match'],
  );
}
