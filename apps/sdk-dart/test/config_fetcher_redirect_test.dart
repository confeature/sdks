// SPDX-License-Identifier: MIT

/// The fetcher's redirect rules: after an `https` request only an `https`
/// target is requested, 10 redirects at most, one time limit for the chain.
///
/// The refusals run over real TLS and count what reaches a plain `http`
/// server, so a transport that follows a redirect by itself fails here.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

// ignore: depend_on_referenced_packages
import 'package:confeature/src/internal/config_fetcher.dart';
import 'package:confeature/confeature.dart';

import 'loopback_server.dart';
import 'recording_logger.dart';

const String _configCatKey =
    'configcat-sdk-1/aB3_-dE5fG7hI9jK1lM3nO/pQ5rS7tU9vW1xY3zA5bC7d';
const String _legacyKey =
    'confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';

const String _config = '{"p":{},"f":{},"s":[]}';

void main() {
  group('a redirect from https to http is refused', () {
    late LoopbackTls tls;
    setUpAll(() async => tls = await LoopbackTls.create());

    // name: (https redirects before the http one, base scheme, http scheme)
    const cases = {
      'on the first hop': (0, 'https', 'http'),
      'after an https redirect': (1, 'https', 'http'),
      'on the hop that reaches the cap': (10, 'https', 'http'),
      'with an upper-case target scheme': (0, 'https', 'HTTP'),
      'with an upper-case base scheme': (0, 'HTTPS', 'http'),
    };
    for (final MapEntry(key: name, value: hops) in cases.entries) {
      for (final sdkKey in [_configCatKey, _legacyKey]) {
        test('$name (${sdkKey.substring(0, 16)})',
            () => _expectRefusal(tls, sdkKey, hops));
      }
    }

    test('a target that starts with // stays on https and is followed',
        () async {
      late LoopbackServer origin;
      var redirected = false;
      origin = await LoopbackServer.start((head) {
        if (redirected) return const RawAnswer(200, body: _config);
        redirected = true;
        return RawAnswer.redirect('//${origin.authority}${head.target}');
      }, tls: tls);
      addTearDown(origin.close);
      final result =
          await _fetch(baseUrl: origin.baseUrl, client: tls.newClient());
      expect(result.status, equals(FetchStatus.fetched),
          reason: 'error=${result.error}');
      expect(origin.heads, hasLength(2));
    });
  });

  group('redirects that are followed', _followedRedirects);
  group('redirects that end the fetch', _endedRedirects);
  group('who follows a redirect', _whoFollows);
}

/// Serves `hops.$1` https redirects then one to a plain http server, and
/// checks that the http server never hears from the fetcher.
Future<void> _expectRefusal(
  LoopbackTls tls,
  String sdkKey,
  (int, String, String) hops,
) async {
  final (httpsHops, baseScheme, targetScheme) = hops;
  final target =
      await LoopbackServer.start((_) => const RawAnswer(200, body: _config));
  addTearDown(target.close);
  var served = 0;
  final origin = await LoopbackServer.start((head) {
    return RawAnswer.redirect(served++ < httpsHops
        ? head.target
        : '$targetScheme://${target.authority}${head.target}');
  }, tls: tls);
  addTearDown(origin.close);

  final logger = RecordingLogger();
  final result = await _fetch(
    baseUrl: '$baseScheme://${origin.authority}',
    client: tls.newClient(),
    sdkKey: sdkKey,
    logger: logger,
  );

  expect(target.heads, isEmpty, reason: 'requests to the http target');
  expect(result.status, equals(FetchStatus.failed));
  expect(result.error, equals('INSECURE_REDIRECT'));
  expect(origin.heads, hasLength(httpsHops + 1));
  expect(logger.lines, hasLength(1));
  expect(logger.lines.single, contains('INSECURE_REDIRECT'));
  expect(logger.lines.single, isNot(contains('://')));
  expect(logger.lines.single, isNot(contains(target.authority)));
  expectKeyFree(sdkKey, logger, result);
}

void _followedRedirects() {
  test('10 redirects, with the ETag and the User-Agent on every hop', () async {
    var served = 0;
    final origin = await LoopbackServer.start((head) => served++ < 10
        ? RawAnswer.redirect(head.target)
        : const RawAnswer(304, headers: {'ETag': '"v1"'}));
    addTearDown(origin.close);
    final result = await _fetch(baseUrl: origin.baseUrl, etag: '"v1"');
    expect(result.status, equals(FetchStatus.notModified));
    expect(origin.heads, hasLength(11));
    for (final head in origin.heads) {
      expect(head.header('if-none-match'), equals('"v1"'));
      expect(head.header('user-agent'), equals('confeature-dart-sdk/test'));
      expect(head.header('referer'), isNull);
    }
  });

  test('from a configured http address to http', () async {
    final target =
        await LoopbackServer.start((_) => const RawAnswer(200, body: _config));
    addTearDown(target.close);
    final origin = await LoopbackServer.start(
        (head) => RawAnswer.redirect('${target.baseUrl}${head.target}'));
    addTearDown(origin.close);
    final result = await _fetch(baseUrl: origin.baseUrl);
    expect(result.status, equals(FetchStatus.fetched));
    expect(target.heads, hasLength(1));
  });

  test("a redirect's body is cancelled, never read to its end", () async {
    var cancelled = false;
    final endless = StreamController<List<int>>(
      onCancel: () => cancelled = true,
    );
    final client = MockClient.streaming((request, _) async {
      if (request.url.host == 'next.test') {
        return http.StreamedResponse(Stream.value(utf8.encode(_config)), 200);
      }
      return http.StreamedResponse(endless.stream, 302,
          headers: {'location': 'https://next.test/config'});
    });
    final result = await _fetch(client: client);
    expect(result.status, equals(FetchStatus.fetched));
    expect(cancelled, isTrue);
  });
}

void _endedRedirects() {
  test('the 11th redirect is TOO_MANY_REDIRECTS', () async {
    final origin =
        await LoopbackServer.start((head) => RawAnswer.redirect(head.target));
    addTearDown(origin.close);
    final result = await _fetch(baseUrl: origin.baseUrl);
    expect(result.error, equals('TOO_MANY_REDIRECTS'));
    expect(origin.heads, hasLength(11));
  });

  for (final location in ['https://[bad', 'https:///no-host']) {
    test('an unusable target ($location) is NETWORK_ERROR', () async {
      final sent = <Uri>[];
      final client = MockClient((request) async {
        sent.add(request.url);
        return http.Response('', 302, headers: {'location': location});
      });
      final result = await _fetch(client: client);
      expect(result.error, equals('NETWORK_ERROR'));
      expect(sent, hasLength(1));
    });
  }

  test('a redirect without a target keeps its status', () async {
    final client = MockClient((_) async => http.Response('', 302));
    expect((await _fetch(client: client)).error, equals('HTTP 302'));
  });

  test('nothing is sent after the time limit', () async {
    var requests = 0;
    final slowHop = Completer<http.Response>();
    final client = MockClient((_) {
      requests++;
      return slowHop.future;
    });
    final result =
        await _fetch(client: client, timeout: const Duration(milliseconds: 30));
    expect(result.error, equals('TIMEOUT'));
    slowHop.complete(http.Response('', 302,
        headers: {'location': 'https://next.test/config'}));
    await pumpEventQueue();
    expect(requests, equals(1));
  });

  test('the time limit covers the whole chain', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      return http.Response('', 302, headers: {'location': '${request.url}'});
    });
    final result = await _fetch(
        client: client, timeout: const Duration(milliseconds: 150));
    expect(result.error, equals('TIMEOUT'));
    final sentInTime = requests;
    expect(sentInTime, lessThanOrEqualTo(3));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(requests, equals(sentInTime));
  });
}

/// The browser follows a redirect only on an https page, where it blocks an
/// http target itself. Everywhere else the transport is told not to.
void _whoFollows() {
  const pages = {
    'https://app.test/': true,
    'http://app.test/': false,
    'http://localhost:8080/': false,
    'file:///srv/app/': false,
    'blob:https://app.test/worker': false,
  };
  pages.forEach((page, follows) {
    test('$page: ${follows ? 'the browser' : 'not the transport'}', () async {
      final asked = <bool>[];
      final client = MockClient.streaming((request, _) async {
        asked.add(request.followRedirects);
        return http.StreamedResponse(Stream.value(utf8.encode(_config)), 200);
      });
      final result = await _fetch(client: client, page: Uri.parse(page));
      expect(result.status, equals(FetchStatus.fetched));
      expect(asked, equals([follows]));
    });
  });

  test('outside a browser: not the transport', () async {
    final asked = <bool>[];
    final client = MockClient.streaming((request, _) async {
      asked.add(request.followRedirects);
      return http.StreamedResponse(Stream.value(utf8.encode(_config)), 200);
    });
    await _fetch(client: client);
    expect(asked, equals([false]));
  });
}

Future<FetchResult> _fetch({
  String? baseUrl,
  http.Client? client,
  String sdkKey = _legacyKey,
  String? etag,
  Duration timeout = const Duration(seconds: 10),
  Logger? logger,
  Uri? page,
}) async {
  final fetcher = ConfigFetcher(
    sdkKey: sdkKey,
    version: 'test',
    logger: logger ?? StderrLogger(level: LogLevel.off),
    baseUrl: baseUrl,
    requestTimeout: timeout,
    httpClient: client,
    pageUri: page,
  );
  try {
    return await fetcher.fetch(etag);
  } finally {
    fetcher.close();
  }
}
