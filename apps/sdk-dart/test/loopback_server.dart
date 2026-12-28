// SPDX-License-Identifier: MIT

/// Loopback HTTP/1.1 servers for the suites that need the SDK's real
/// transport: plain, or TLS with a certificate made for the run.
///
/// Not a `_test.dart` file: `dart test` runs it only through the suites that
/// import it.
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// One request head as received: the raw bytes up to (not including) the
/// blank line that ends it.
final class RawHead {
  /// A request head holding [bytes].
  RawHead(this.bytes);

  /// The head's bytes.
  final List<int> bytes;

  /// The request line's bytes, up to the first CRLF.
  List<int> get requestLine {
    for (var i = 0; i + 1 < bytes.length; i++) {
      if (bytes[i] == 0x0D && bytes[i + 1] == 0x0A) return bytes.sublist(0, i);
    }
    return bytes;
  }

  /// The request target exactly as received, decoded byte-per-char (latin1)
  /// so a non-ASCII byte on the wire can never compare equal to an ASCII
  /// expectation.
  String get target => latin1.decode(requestLine).split(' ')[1];

  /// The value of header [name] (lower case), or `null`.
  String? header(String name) {
    final lines = latin1.decode(bytes).split('\r\n').skip(1);
    for (final line in lines) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      if (line.substring(0, colon).trim().toLowerCase() == name) {
        return line.substring(colon + 1).trim();
      }
    }
    return null;
  }
}

/// What a [LoopbackServer] answers to one request.
final class RawAnswer {
  /// An answer with [status], [headers] and [body].
  const RawAnswer(this.status, {this.headers = const {}, this.body});

  /// A redirect to [location].
  RawAnswer.redirect(String location, {int status = 302})
      : this(status, headers: {'Location': location});

  /// The status code.
  final int status;

  /// The headers, written as given.
  final Map<String, String> headers;

  /// The body, or `null` for an empty one.
  final String? body;
}

/// A raw HTTP/1.1 responder on a loopback TCP socket. It records each
/// request head BYTE FOR BYTE as received (nothing parses or decodes the
/// request target), sends the answer [_answer] picks, then closes the
/// connection.
final class LoopbackServer {
  LoopbackServer._(
    Stream<Socket> clients,
    this._port,
    this._closeSocket,
    this.scheme,
    this._answer,
  ) {
    clients.listen(_serve, onError: (Object e) => errors.add(e));
  }

  /// Starts a server on a free port, over TLS when [tls] is given.
  static Future<LoopbackServer> start(
    RawAnswer Function(RawHead head) answer, {
    LoopbackTls? tls,
  }) async {
    final address = InternetAddress.loopbackIPv4;
    if (tls == null) {
      final socket = await ServerSocket.bind(address, 0);
      return LoopbackServer._(
          socket, socket.port, socket.close, 'http', answer);
    }
    final socket = await SecureServerSocket.bind(address, 0, tls._server);
    return LoopbackServer._(socket, socket.port, socket.close, 'https', answer);
  }

  final int _port;
  final Future<void> Function() _closeSocket;
  final RawAnswer Function(RawHead head) _answer;

  /// The scheme this server speaks: `http` or `https`.
  final String scheme;

  /// Every request head received, oldest first.
  final List<RawHead> heads = [];

  /// Every error the listening or a client socket raised, kept so a
  /// failure names its cause instead of only a missing request.
  final List<Object> errors = [];

  /// The host and port, as a URL writes them.
  String get authority => '127.0.0.1:$_port';

  /// The base URL to give the fetcher.
  String get baseUrl => '$scheme://$authority';

  void _serve(Socket client) {
    final buffer = <int>[];
    var answered = false;
    client.listen(
      (chunk) {
        if (answered) return;
        buffer.addAll(chunk);
        final end = _endOfHead(buffer);
        if (end < 0) return;
        answered = true;
        final head = RawHead(buffer.sublist(0, end));
        heads.add(head);
        _respond(client, _answer(head));
      },
      onError: (Object e) {
        errors.add(e);
        client.destroy();
      },
      cancelOnError: true,
    );
  }

  Future<void> _respond(Socket client, RawAnswer answer) async {
    final noBody = answer.status == 304 || answer.status == 204;
    final body = noBody ? const <int>[] : utf8.encode(answer.body ?? '');
    final head = StringBuffer('HTTP/1.1 ${answer.status} Wire\r\n');
    answer.headers.forEach((name, value) => head.write('$name: $value\r\n'));
    if (!noBody) head.write('Content-Length: ${body.length}\r\n');
    head.write('Connection: close\r\n\r\n');
    client
      ..add(utf8.encode(head.toString()))
      ..add(body);
    await client.flush();
    await client.close();
  }

  /// Index of the CRLFCRLF ending the request head, or -1.
  static int _endOfHead(List<int> b) {
    for (var i = 0; i + 3 < b.length; i++) {
      if (b[i] == 0x0D &&
          b[i + 1] == 0x0A &&
          b[i + 2] == 0x0D &&
          b[i + 3] == 0x0A) {
        return i;
      }
    }
    return -1;
  }

  /// Stops listening.
  Future<void> close() => _closeSocket();
}

/// A throwaway certificate for `127.0.0.1`: what a [LoopbackServer] presents
/// and the one certificate [newClient] trusts.
final class LoopbackTls {
  LoopbackTls._(this._server, this._client);

  final SecurityContext _server;
  final SecurityContext _client;

  /// Makes the certificate with the `openssl` command. Throws when it cannot,
  /// so a suite that needs TLS fails instead of skipping.
  static Future<LoopbackTls> create() async {
    final dir = await Directory.systemTemp.createTemp('confeature-tls-');
    try {
      final key = '${dir.path}/key.pem';
      final certificate = '${dir.path}/certificate.pem';
      final made = await Process.run('openssl', [
        ...['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2'],
        ...['-subj', '/CN=127.0.0.1'],
        ...['-addext', 'subjectAltName=IP:127.0.0.1'],
        ...['-keyout', key, '-out', certificate],
      ]);
      if (made.exitCode != 0) {
        throw StateError('openssl made no test certificate: ${made.stderr}');
      }
      return LoopbackTls._(
        SecurityContext()
          ..useCertificateChain(certificate)
          ..usePrivateKey(key),
        SecurityContext()..setTrustedCertificates(certificate),
      );
    } finally {
      await dir.delete(recursive: true);
    }
  }

  /// The client `http.Client()` builds on dart:io, trusting this certificate
  /// only.
  http.Client newClient() => IOClient(HttpClient(context: _client));
}
