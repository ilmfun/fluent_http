// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

@TestOn('windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_http/fluent_http.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

void main() {
  late HttpServer server;
  late Uri baseUri;
  late FluentClient client;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUri = Uri.http('127.0.0.1:${server.port}', '/');
    client = FluentClient.fromConfiguration(
      const FluentConfiguration(
        proxy: FluentProxyConfiguration.direct(),
        connectTimeout: Duration(seconds: 5),
        receiveTimeout: Duration(seconds: 10),
      ),
    );
  });

  tearDown(() async {
    client.close(force: true);
    await server.close(force: true);
  });

  group('Basic HTTP methods, status codes & headers', () {
    test(
      'GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS, and custom verbs',
      () async {
        server.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          req.response.headers.set('X-Echo-Method', req.method);
          req.response.headers.set('X-Echo-Path', req.uri.toString());
          if (req.method == 'HEAD') {
            req.response.contentLength = 42;
            await req.response.close();
            return;
          }
          req.response.write('${req.method}:$body');
          await req.response.close();
        });

        final getRes = await client.get(baseUri.resolve('/hello?a=1&b=two'));
        expect(getRes.statusCode, 200);
        expect(getRes.headers['x-echo-method'], 'GET');
        expect(getRes.headers['x-echo-path'], '/hello?a=1&b=two');
        expect(getRes.body, 'GET:');

        final postRes = await client.post(
          baseUri.resolve('/items'),
          body: 'payload-utf8-salom-привет',
        );
        expect(postRes.statusCode, 200);
        expect(postRes.body, 'POST:payload-utf8-salom-привет');

        final putRes = await client.put(
          baseUri.resolve('/items/1'),
          body: 'upd',
        );
        expect(putRes.body, 'PUT:upd');

        final patchRes = await client.patch(
          baseUri.resolve('/items/1'),
          body: 'p',
        );
        expect(patchRes.body, 'PATCH:p');

        final delRes = await client.delete(baseUri.resolve('/items/1'));
        expect(delRes.body, 'DELETE:');

        final headStream = await client.send(
          http.Request('HEAD', baseUri.resolve('/meta')),
        );
        expect(headStream.statusCode, 200);
        expect(headStream.contentLength, 42);
        expect(await headStream.stream.toBytes(), isEmpty);

        final customReq = http.Request('PROPFIND', baseUri.resolve('/dav'))
          ..body = '<prop/>';
        final customStream = await client.send(customReq);
        final customRes = await http.Response.fromStream(customStream);
        expect(customRes.headers['x-echo-method'], 'PROPFIND');
        expect(customRes.body, 'PROPFIND:<prop/>');
      },
    );

    test(
      'Multi-value response headers, custom User-Agent, and empty 204/304',
      () async {
        server.listen((req) async {
          if (req.uri.path == '/empty204') {
            req.response.statusCode = 204;
            await req.response.close();
            return;
          }
          if (req.uri.path == '/empty304') {
            req.response.statusCode = 304;
            await req.response.close();
            return;
          }
          req.response.headers.add('X-Multi', 'one');
          req.response.headers.add('X-Multi', 'two');
          req.response.headers.set(
            'X-Got-UA',
            req.headers.value('user-agent') ?? '',
          );
          req.response.headers.set(
            'X-Custom',
            req.headers.value('x-custom') ?? '',
          );
          req.response.reasonPhrase = 'Super OK';
          req.response.write('ok');
          await req.response.close();
        });

        final res = await client.get(
          baseUri.resolve('/headers'),
          headers: {'User-Agent': 'CustomUA/2.0', 'X-Custom': 'val-123'},
        );
        expect(res.statusCode, 200);
        expect(res.reasonPhrase, 'Super OK');
        expect(res.headers['x-multi'], 'one, two');
        expect(res.headers['x-got-ua'], 'CustomUA/2.0');
        expect(res.headers['x-custom'], 'val-123');

        final res204 = await client.get(baseUri.resolve('/empty204'));
        expect(res204.statusCode, 204);
        expect(res204.bodyBytes, isEmpty);

        final res304 = await client.get(baseUri.resolve('/empty304'));
        expect(res304.statusCode, 304);
        expect(res304.bodyBytes, isEmpty);
      },
    );

    test(
      'Accepts 304 Not Modified and 204 No Content with non-zero Content-Length header and empty body',
      () async {
        final rawServer = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(rawServer.close);
        rawServer.listen((socket) {
          socket.listen((data) {
            final req = utf8.decode(data, allowMalformed: true);
            final status = req.contains('/204')
                ? '204 No Content'
                : '304 Not Modified';
            socket.write(
              'HTTP/1.1 $status\r\n'
              'ETag: W/"abc123"\r\n'
              'Content-Length: 4096\r\n'
              'Connection: close\r\n\r\n',
            );
            unawaited(socket.flush().then((_) => socket.close()));
          });
        });

        final res304 = await client.get(
          Uri.http('127.0.0.1:${rawServer.port}', '/304'),
        );
        expect(res304.statusCode, 304);
        expect(res304.headers['etag'], 'W/"abc123"');
        expect(res304.bodyBytes, isEmpty);

        final res204 = await client.get(
          Uri.http('127.0.0.1:${rawServer.port}', '/204'),
        );
        expect(res204.statusCode, 204);
        expect(res204.bodyBytes, isEmpty);
      },
    );

    test(
      'Rejects invalid header names, CRLF injection, and unsupported schemes',
      () async {
        await expectLater(
          client.get(baseUri, headers: {'X-Bad': 'val\r\nInjected: 1'}),
          throwsA(isA<http.ClientException>()),
        );
        await expectLater(
          client.get(baseUri, headers: {'': 'empty-name'}),
          throwsA(isA<http.ClientException>()),
        );
        await expectLater(
          client.get(baseUri, headers: {'Bad:Name': 'colon'}),
          throwsA(isA<http.ClientException>()),
        );
        await expectLater(
          client.get(Uri.parse('ftp://example.com/file')),
          throwsA(isA<http.ClientException>()),
        );
      },
    );

    test('Validates FluentConfiguration edge cases eagerly', () {
      expect(
        () => FluentClient.fromConfiguration(
          const FluentConfiguration(
            proxy: FluentProxyConfiguration.named('   '),
          ),
        ),
        throwsArgumentError,
      );
      expect(
        () => FluentClient.fromConfiguration(
          const FluentConfiguration(connectTimeout: Duration(milliseconds: -1)),
        ),
        throwsArgumentError,
      );
    });

    test('Rejects invalid Content-Length response header', () async {
      final rawServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(rawServer.close);
      rawServer.listen((socket) {
        socket.listen((_) {
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: not-a-number\r\n'
            'Connection: close\r\n\r\n'
            'hello',
          );
          unawaited(socket.flush().then((_) => socket.close()));
        });
      });

      await expectLater(
        client.get(Uri.http('127.0.0.1:${rawServer.port}', '/')),
        throwsA(isA<http.ClientException>()),
      );
    });
  });

  group('Compression (gzip / deflate)', () {
    test(
      'Transparently decompresses gzip and deflate when Accept-Encoding is omitted',
      () async {
        final payload = utf8.encode('Hello compressed world! ' * 200);
        server.listen((req) async {
          final accept = req.headers.value('accept-encoding') ?? '';
          req.response.headers.set('X-Saw-Accept-Encoding', accept);
          if (req.uri.path == '/gzip') {
            final compressed = gzip.encode(payload);
            req.response.headers.set('Content-Encoding', 'gzip');
            req.response.contentLength = compressed.length;
            req.response.add(compressed);
          } else if (req.uri.path == '/deflate') {
            final compressed = zlib.encode(payload);
            req.response.headers.set('Content-Encoding', 'deflate');
            req.response.contentLength = compressed.length;
            req.response.add(compressed);
          }
          await req.response.close();
        });

        final gzipRes = await client.get(baseUri.resolve('/gzip'));
        expect(gzipRes.statusCode, 200);
        expect(gzipRes.bodyBytes, payload);
        expect(gzipRes.headers['x-saw-accept-encoding'], contains('gzip'));

        final deflateRes = await client.get(baseUri.resolve('/deflate'));
        expect(deflateRes.statusCode, 200);
        expect(deflateRes.bodyBytes, payload);
      },
    );

    test(
      'Preserves raw bytes when caller explicitly sets Accept-Encoding',
      () async {
        final rawPayload = utf8.encode('Raw gzip test ' * 50);
        final compressed = gzip.encode(rawPayload);
        server.listen((req) async {
          req.response.headers.set('Content-Encoding', 'gzip');
          req.response.contentLength = compressed.length;
          req.response.add(compressed);
          await req.response.close();
        });

        final res = await client.get(
          baseUri.resolve('/raw-gzip'),
          headers: {'Accept-Encoding': 'gzip'},
        );
        expect(res.statusCode, 200);
        expect(res.headers['content-encoding'], 'gzip');
        expect(res.bodyBytes, compressed);
      },
    );
  });

  group('Streaming uploads, downloads & backpressure', () {
    test(
      'Streams large binary download with pause/resume backpressure',
      () async {
        const totalBytes = 2 * 1024 * 1024; // 2 MiB
        final expected = Uint8List(totalBytes);
        for (var i = 0; i < totalBytes; i++) {
          expected[i] = i & 0xFF;
        }

        server.listen((req) async {
          req.response.contentLength = totalBytes;
          const chunk = 64 * 1024;
          for (var off = 0; off < totalBytes; off += chunk) {
            req.response.add(expected.sublist(off, off + chunk));
            await req.response.flush();
          }
          await req.response.close();
        });

        final streamed = await client.send(
          http.Request('GET', baseUri.resolve('/big')),
        );
        expect(streamed.statusCode, 200);
        expect(streamed.contentLength, totalBytes);

        final collected = BytesBuilder(copy: false);
        final done = Completer<void>();
        var pausedOnce = false;
        late StreamSubscription<List<int>> sub;
        sub = streamed.stream.listen(
          (chunk) {
            collected.add(chunk);
            if (!pausedOnce && collected.length >= 256 * 1024) {
              pausedOnce = true;
              sub.pause();
              Timer(const Duration(milliseconds: 50), sub.resume);
            }
          },
          onDone: done.complete,
          onError: done.completeError,
        );
        try {
          await done.future;
        } finally {
          await sub.cancel();
        }

        expect(pausedOnce, isTrue);
        expect(collected.toBytes(), expected);
        expect(streamed.receivedByteCount, totalBytes);
      },
    );

    test(
      'Streams known-length StreamedRequest and MultipartRequest uploads',
      () async {
        server.listen((req) async {
          final bytes = await req.fold<BytesBuilder>(
            BytesBuilder(copy: false),
            (b, d) => b..add(d),
          );
          req.response.headers.set('X-Got-Len', '${bytes.length}');
          req.response.add(bytes.takeBytes());
          await req.response.close();
        });

        // Known-length StreamedRequest
        final chunks = [
          utf8.encode('chunk-one-'),
          utf8.encode('chunk-two-'),
          utf8.encode('chunk-three'),
        ];
        final totalLen = chunks.fold<int>(0, (s, c) => s + c.length);
        final sreq = http.StreamedRequest(
          'POST',
          baseUri.resolve('/stream-known'),
        )..contentLength = totalLen;
        final resFuture = client.send(sreq);
        for (final c in chunks) {
          sreq.sink.add(c);
        }
        await sreq.sink.close();
        final res = await http.Response.fromStream(await resFuture);
        expect(res.statusCode, 200);
        expect(res.body, 'chunk-one-chunk-two-chunk-three');

        // MultipartRequest upload
        final multi = http.MultipartRequest('POST', baseUri.resolve('/upload'))
          ..fields['title'] = 'Fluent HTTP Test'
          ..files.add(
            http.MultipartFile.fromBytes(
              'file',
              List<int>.generate(16384, (i) => i % 251),
              filename: 'sample.bin',
            ),
          );
        final multiRes = await http.Response.fromStream(
          await client.send(multi),
        );
        expect(multiRes.statusCode, 200);
        final multiText = latin1.decode(multiRes.bodyBytes);
        expect(multiText, contains('Fluent HTTP Test'));
        expect(multiText, contains('sample.bin'));
        expect(multiRes.bodyBytes.length, greaterThan(16384));
      },
    );

    test(
      'Streams unknown-length StreamedRequest using chunked transfer encoding',
      () async {
        server.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          req.response.write('RECEIVED:$body');
          await req.response.close();
        });

        final sreq = http.StreamedRequest(
          'POST',
          baseUri.resolve('/stream-unknown'),
        );
        expect(sreq.contentLength, isNull);
        final resFuture = client.send(sreq);
        sreq.sink.add(utf8.encode('alpha-'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        sreq.sink.add(utf8.encode('beta-'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        sreq.sink.add(utf8.encode('gamma'));
        await sreq.sink.close();

        final res = await http.Response.fromStream(await resFuture);
        expect(res.statusCode, 200);
        expect(res.body, 'RECEIVED:alpha-beta-gamma');
      },
    );
  });

  group('Redirects & RFC 9110 cross-origin security', () {
    test(
      'Follows relative redirects, tracks final url, and enforces maxRedirects / followRedirects',
      () async {
        server.listen((req) async {
          if (req.uri.path == '/r1') {
            req.response.statusCode = 302;
            req.response.headers.set('Location', '/r2');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/r2') {
            req.response.statusCode = 301;
            req.response.headers.set('Location', '/final');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/loop') {
            req.response.statusCode = 302;
            req.response.headers.set('Location', '/loop');
            await req.response.close();
            return;
          }
          req.response.write('reached:${req.method}:${req.uri.path}');
          await req.response.close();
        });

        final streamed = await client.send(
          http.Request('GET', baseUri.resolve('/r1')),
        );
        expect(streamed.statusCode, 200);
        expect(streamed.url, baseUri.resolve('/final'));
        expect(streamed.isRedirect, isFalse);
        expect(await streamed.stream.bytesToString(), 'reached:GET:/final');

        // followRedirects: false
        final noFollowReq = http.Request('GET', baseUri.resolve('/r1'))
          ..followRedirects = false;
        final noFollowRes = await client.send(noFollowReq);
        expect(noFollowRes.statusCode, 302);
        expect(noFollowRes.isRedirect, isTrue);
        expect(noFollowRes.headers['location'], '/r2');
        await noFollowRes.stream.drain<void>();

        // Redirect limit exceeded
        final loopReq = http.Request('GET', baseUri.resolve('/loop'))
          ..maxRedirects = 3;
        await expectLater(
          client.send(loopReq),
          throwsA(isA<http.ClientException>()),
        );
      },
    );

    test(
      'Strips Authorization and Cookie on cross-origin redirect and preserves on same-origin',
      () async {
        final server2 = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server2.close(force: true));

        server.listen((req) async {
          if (req.uri.path == '/cross') {
            req.response.statusCode = 302;
            req.response.headers.set(
              'Location',
              'http://127.0.0.1:${server2.port}/target',
            );
            await req.response.close();
            return;
          }
          if (req.uri.path == '/same') {
            req.response.statusCode = 302;
            req.response.headers.set('Location', '/same-target');
            await req.response.close();
            return;
          }
          req.response.write(
            jsonEncode({
              'auth': req.headers.value('authorization'),
              'cookie': req.headers.value('cookie'),
              'custom': req.headers.value('x-keep'),
            }),
          );
          await req.response.close();
        });

        server2.listen((req) async {
          req.response.write(
            jsonEncode({
              'auth': req.headers.value('authorization'),
              'cookie': req.headers.value('cookie'),
              'custom': req.headers.value('x-keep'),
            }),
          );
          await req.response.close();
        });

        final hdrs = {
          'Authorization': 'Bearer super-secret',
          'Cookie': 'sid=abc',
          'X-Keep': 'yes',
        };

        final crossRes = await client.get(
          baseUri.resolve('/cross'),
          headers: hdrs,
        );
        final crossJson = jsonDecode(crossRes.body) as Map<String, dynamic>;
        expect(crossJson['auth'], isNull);
        expect(crossJson['cookie'], isNull);
        expect(crossJson['custom'], 'yes');

        final sameRes = await client.get(
          baseUri.resolve('/same'),
          headers: hdrs,
        );
        final sameJson = jsonDecode(sameRes.body) as Map<String, dynamic>;
        expect(sameJson['auth'], 'Bearer super-secret');
        expect(sameJson['cookie'], 'sid=abc');
        expect(sameJson['custom'], 'yes');
      },
    );

    test(
      'Preserves POST body on 307/308 and converts POST to GET without body on 302/303',
      () async {
        server.listen((req) async {
          final body = await utf8.decoder.bind(req).join();
          if (req.uri.path == '/r307') {
            req.response.statusCode = 307;
            req.response.headers.set('Location', '/echo');
            await req.response.close();
            return;
          }
          if (req.uri.path == '/r303') {
            req.response.statusCode = 303;
            req.response.headers.set('Location', '/echo');
            await req.response.close();
            return;
          }
          req.response.write('${req.method}:$body');
          await req.response.close();
        });

        final r307 = await client.post(
          baseUri.resolve('/r307'),
          body: 'keep-me',
        );
        expect(r307.body, 'POST:keep-me');

        final r303 = await client.post(
          baseUri.resolve('/r303'),
          body: 'drop-me',
        );
        expect(r303.body, 'GET:');
      },
    );
  });

  group('Abortable cancellation, close(), timeouts & concurrency', () {
    test(
      'Pre-aborted AbortableRequest throws RequestAbortedException without hitting server',
      () async {
        var hits = 0;
        server.listen((req) async {
          hits++;
          await req.response.close();
        });

        final abort = Completer<void>()..complete();
        final req = http.AbortableRequest(
          'GET',
          baseUri.resolve('/never'),
          abortTrigger: abort.future,
        );

        await expectLater(
          client.send(req),
          throwsA(isA<http.RequestAbortedException>()),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(hits, 0);
      },
    );

    test(
      'Aborts in-flight hanging request immediately via abortTrigger',
      () async {
        final serverReceived = Completer<void>();
        server.listen((req) async {
          if (!serverReceived.isCompleted) serverReceived.complete();
          // Deliberately never finish response.
        });

        final abort = Completer<void>();
        final req = http.AbortableRequest(
          'GET',
          baseUri.resolve('/hang'),
          abortTrigger: abort.future,
        );

        final future = client.send(req);
        await serverReceived.future;
        abort.complete();

        await expectLater(future, throwsA(isA<http.RequestAbortedException>()));
      },
    );

    test(
      'close() is idempotent and blocks subsequent requests with ClientException',
      () async {
        server.listen((req) async {
          req.response.write('ok');
          await req.response.close();
        });

        final ok = await client.get(baseUri);
        expect(ok.statusCode, 200);

        client.close();
        client.close(); // idempotent
        expect(client.isClosed, isTrue);

        await expectLater(
          client.get(baseUri),
          throwsA(isA<http.ClientException>()),
        );
      },
    );

    test(
      'close(force: true) after graceful close(force: false) cancels hung in-flight request',
      () async {
        final serverReceived = Completer<void>();
        server.listen((req) {
          if (!serverReceived.isCompleted) serverReceived.complete();
        });

        final inFlight = client.get(baseUri.resolve('/hung'));
        await serverReceived.future;

        // Graceful close leaves in-flight running; escalating to force: true cancels it.
        client.close(force: false);
        client.close(force: true);

        await expectLater(inFlight, throwsA(isA<http.ClientException>()));
      },
    );

    test(
      'Handles 50 concurrent requests cleanly on pooled connections',
      () async {
        server.listen((req) async {
          final id = req.uri.queryParameters['id'] ?? '';
          req.response.write('resp-$id');
          await req.response.close();
        });

        final results = await Future.wait([
          for (var i = 0; i < 50; i++)
            client.get(baseUri.resolve('/item?id=$i')),
        ]);

        for (var i = 0; i < 50; i++) {
          expect(results[i].statusCode, 200);
          expect(results[i].body, 'resp-$i');
        }
      },
    );

    test(
      'Classifies timeout and unreachable host into structured FluentHttpException subclasses',
      () async {
        final fastClient = FluentClient.fromConfiguration(
          const FluentConfiguration(
            proxy: FluentProxyConfiguration.direct(),
            connectTimeout: Duration(milliseconds: 400),
            receiveTimeout: Duration(milliseconds: 300),
          ),
        );
        addTearDown(() => fastClient.close(force: true));

        server.listen((req) {
          // Hold open past receiveTimeout
        });

        await expectLater(
          fastClient.get(baseUri.resolve('/slow')),
          throwsA(isA<FluentTimeoutException>()),
        );

        await expectLater(
          fastClient.get(Uri.http('nonexistent.invalid', '/')),
          throwsA(
            isA<FluentNetworkException>().having(
              (e) => e.isNameResolutionError,
              'isNameResolutionError',
              isTrue,
            ),
          ),
        );
      },
    );

    test('Supports IPv6 loopback host literals', () async {
      final v6Server = await HttpServer.bind(InternetAddress.loopbackIPv6, 0);
      addTearDown(() => v6Server.close(force: true));
      v6Server.listen((req) async {
        req.response.write('ipv6-ok');
        await req.response.close();
      });

      final res = await client.get(
        Uri.parse('http://[::1]:${v6Server.port}/v6'),
      );
      expect(res.statusCode, 200);
      expect(res.body, 'ipv6-ok');
    });
  });

  group('Live HTTPS, HTTP/2 & HTTP/3 (Schannel)', () {
    test('Connects over HTTPS with HTTP/2 or HTTP/3 negotiation', () async {
      final liveClient = FluentClient.defaultConfiguration();
      addTearDown(() => liveClient.close(force: true));

      expect(liveClient.isHttp2Supported, isTrue);

      final uri = Uri.https('pub.dev', '/api/packages/http');
      final res1 = await liveClient.send(http.Request('GET', uri));
      final body1 = await res1.stream.bytesToString();
      expect(res1.statusCode, 200);
      expect(body1, contains('"name":"http"'));
      expect(res1.protocol, anyOf(FluentProtocol.http2, FluentProtocol.http3));

      // Second request reuses connection or upgrades via Alt-Svc to HTTP/3.
      final res2 = await liveClient.send(http.Request('GET', uri));
      final body2 = await res2.stream.bytesToString();
      expect(res2.statusCode, 200);
      expect(body2, contains('"name":"http"'));
      expect(res2.protocol, anyOf(FluentProtocol.http2, FluentProtocol.http3));
    });

    test(
      'FluentConfiguration.http2Only() negotiates HTTP/2 over TCP without QUIC',
      () async {
        final h2Client = FluentClient.fromConfiguration(
          const FluentConfiguration.http2Only(),
        );
        addTearDown(() => h2Client.close(force: true));

        expect(h2Client.isHttp2Supported, isTrue);
        expect(h2Client.isHttp3Supported, isFalse);

        final res = await h2Client.send(
          http.Request('GET', Uri.https('pub.dev', '/api/packages/http')),
        );
        await res.stream.drain<void>();
        expect(res.statusCode, 200);
        expect(res.protocol, FluentProtocol.http2);
      },
    );
  });
}
