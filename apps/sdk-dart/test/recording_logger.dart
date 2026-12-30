// SPDX-License-Identifier: MIT

/// A logger that keeps its lines, and the check that none carries the key.
///
/// Not a `_test.dart` file: `dart test` runs it only through the suites that
/// import it.
library;

import 'package:test/test.dart';

// ignore: depend_on_referenced_packages
import 'package:confeature/src/internal/config_fetcher.dart';
import 'package:confeature/confeature.dart';

/// Records every log line, at every level.
class RecordingLogger extends Logger {
  final List<String> lines = [];

  @override
  void debug(String message) => lines.add(message);

  @override
  void info(String message) => lines.add(message);

  @override
  void warning(String message) => lines.add(message);

  @override
  void error(String message) => lines.add(message);
}

/// The secret parts of [key]: the full key and each random part (the
/// 22-character parts of a ConfigCat-shaped key, the 32-character parts
/// of a legacy key).
List<String> _secretParts(String key) {
  if (key.startsWith('configcat-sdk-1/')) {
    return [key, ...key.split('/').skip(1)];
  }
  const prefix = 'confeature-sdk-1-';
  final body = key.substring(prefix.length);
  return [key, body.substring(0, 32), body.substring(33)];
}

void expectKeyFree(String key, RecordingLogger logger, FetchResult result) {
  for (final secret in _secretParts(key)) {
    for (final line in logger.lines) {
      expect(line, isNot(contains(secret)), reason: 'log line leaks the key');
      expect(line, isNot(contains(Uri.encodeComponent(secret))),
          reason: 'log line leaks the escaped key');
      expect(line, isNot(contains(ConfigFetcher.pathEscape(secret)!)),
          reason: 'log line leaks the path-escaped key');
    }
    expect(result.error ?? '', isNot(contains(secret)),
        reason: 'FetchResult.error leaks the key');
  }
}
