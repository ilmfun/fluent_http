// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

@TestOn('windows')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_http/fluent_http.dart';
import 'package:test/test.dart';
import 'package:web_socket/web_socket.dart';

void main() {
  late HttpServer server;
  late Uri wsUri;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsUri = Uri.parse('ws://127.0.0.1:${server.port}/ws');
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test(
    'Exchanges text, binary, large fragmented frames, and negotiates subprotocol',
    () async {
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(
          req,
          protocolSelector: (protos) =>
              protos.contains('chat.v1') ? 'chat.v1' : protos.first,
        );
        addTearDown(ws.close);
        ws.listen((msg) {
          if (msg is String) {
            ws.add('echo:$msg');
          } else if (msg is List<int>) {
            ws.add(Uint8List.fromList(msg.reversed.toList()));
          }
        });
      });

      final socket = await WinHttpWebSocket.connect(
        wsUri,
        protocols: const ['chat.v1', 'fallback'],
        configuration: const WinHttpConfiguration(
          proxy: WinHttpProxyConfiguration.direct(),
        ),
      );
      expect(socket.protocol, 'chat.v1');

      final received = <WebSocketEvent>[];
      final gotAll = Completer<void>();
      final sub = socket.events.listen((event) {
        received.add(event);
        if (received.length == 3 && !gotAll.isCompleted) {
          gotAll.complete();
        }
      });

      // Send rapid back-to-back text, binary, and large (128 KiB) messages to
      // verify send queue serialization and fragment reassembly.
      socket.sendText('Salom WinHTTP!');
      socket.sendBytes(Uint8List.fromList([1, 2, 3, 4, 5]));
      final largeText = 'A' * (128 * 1024);
      socket.sendText(largeText);

      await gotAll.future.timeout(const Duration(seconds: 5));

      expect(received[0], isA<TextDataReceived>());
      expect((received[0] as TextDataReceived).text, 'echo:Salom WinHTTP!');

      expect(received[1], isA<BinaryDataReceived>());
      expect(
        (received[1] as BinaryDataReceived).data,
        Uint8List.fromList([5, 4, 3, 2, 1]),
      );

      expect(received[2], isA<TextDataReceived>());
      expect((received[2] as TextDataReceived).text, 'echo:$largeText');

      await socket.close(1000, 'bye');
      await sub.cancel();

      expect(
        () => socket.sendText('after-close'),
        throwsA(isA<WebSocketConnectionClosed>()),
      );
    },
  );

  test('Handles server-initiated close with code and reason', () async {
    server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      await ws.close(4001, 'server_goodbye');
    });

    final socket = await WinHttpWebSocket.connect(
      wsUri,
      configuration: const WinHttpConfiguration(
        proxy: WinHttpProxyConfiguration.direct(),
      ),
    );

    final events = await socket.events.toList().timeout(
      const Duration(seconds: 5),
    );
    expect(events, hasLength(1));
    expect(events.first, isA<CloseReceived>());
    final close = events.first as CloseReceived;
    expect(close.code, 4001);
    expect(close.reason, 'server_goodbye');
  });

  test('Validates close code and reason constraints', () async {
    server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      addTearDown(ws.close);
      ws.listen((_) {});
    });

    final socket = await WinHttpWebSocket.connect(
      wsUri,
      configuration: const WinHttpConfiguration(
        proxy: WinHttpProxyConfiguration.direct(),
      ),
    );

    expect(() => socket.close(1005), throwsArgumentError);
    expect(
      () => socket.close(null, 'reason-without-code'),
      throwsArgumentError,
    );
    expect(() => socket.close(1000, 'x' * 124), throwsArgumentError);

    await socket.close(1000, 'clean');
  });
}
