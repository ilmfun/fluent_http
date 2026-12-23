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
    'Exchanges text, binary, empty, and large fragmented frames, negotiates subprotocol, and sends UTF-8 close reason',
    () async {
      final serverCloseCompleter = Completer<(int?, String?)>();
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(
          req,
          protocolSelector: (protos) =>
              protos.contains('chat.v1') ? 'chat.v1' : protos.first,
        );
        addTearDown(ws.close);
        ws.listen(
          (msg) {
            if (msg is String) {
              ws.add('echo:$msg');
            } else if (msg is List<int>) {
              ws.add(Uint8List.fromList(msg.reversed.toList()));
            }
          },
          onDone: () {
            if (!serverCloseCompleter.isCompleted) {
              serverCloseCompleter.complete((ws.closeCode, ws.closeReason));
            }
          },
        );
      });

      final socket = await FluentWebSocket.connect(
        wsUri,
        protocols: const ['chat.v1', 'fallback'],
        configuration: const FluentConfiguration(
          proxy: FluentProxyConfiguration.direct(),
        ),
      );
      expect(socket.protocol, 'chat.v1');

      final received = <WebSocketEvent>[];
      final gotAll = Completer<void>();
      final sub = socket.events.listen((event) {
        received.add(event);
        if (received.length == 5 && !gotAll.isCompleted) {
          gotAll.complete();
        }
      });

      // Send rapid back-to-back text, binary, empty, and large (128 KiB)
      // messages to verify send queue serialization and fragment reassembly.
      socket.sendText('Salom fluent_http!');
      socket.sendBytes(Uint8List.fromList([1, 2, 3, 4, 5]));
      socket.sendText('');
      socket.sendBytes(Uint8List(0));
      final largeText = 'A' * (128 * 1024);
      socket.sendText(largeText);

      await gotAll.future.timeout(const Duration(seconds: 5));

      expect(received[0], isA<TextDataReceived>());
      expect((received[0] as TextDataReceived).text, 'echo:Salom fluent_http!');

      expect(received[1], isA<BinaryDataReceived>());
      expect(
        (received[1] as BinaryDataReceived).data,
        Uint8List.fromList([5, 4, 3, 2, 1]),
      );

      expect(received[2], isA<TextDataReceived>());
      expect((received[2] as TextDataReceived).text, 'echo:');

      expect(received[3], isA<BinaryDataReceived>());
      expect((received[3] as BinaryDataReceived).data, isEmpty);

      expect(received[4], isA<TextDataReceived>());
      expect((received[4] as TextDataReceived).text, 'echo:$largeText');

      await socket.close(1000, 'salom-clean-close');
      await sub.cancel();

      final (serverCode, serverReason) = await serverCloseCompleter.future
          .timeout(const Duration(seconds: 5));
      expect(serverCode, 1000);
      expect(serverReason, 'salom-clean-close');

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

    final socket = await FluentWebSocket.connect(
      wsUri,
      configuration: const FluentConfiguration(
        proxy: FluentProxyConfiguration.direct(),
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

  test(
    'Validates close code, reason, and handshake header constraints',
    () async {
      await expectLater(
        FluentWebSocket.connect(
          wsUri,
          headers: {'X-Bad': 'val\r\nInjected: 1'},
        ),
        throwsArgumentError,
      );
      await expectLater(
        FluentWebSocket.connect(wsUri, protocols: const ['bad,proto']),
        throwsArgumentError,
      );

      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        addTearDown(ws.close);
        ws.listen((_) {});
      });

      final socket = await FluentWebSocket.connect(
        wsUri,
        configuration: const FluentConfiguration(
          proxy: FluentProxyConfiguration.direct(),
        ),
      );

      expect(() => socket.close(1005), throwsArgumentError);
      expect(
        () => socket.close(null, 'reason-without-code'),
        throwsArgumentError,
      );
      expect(() => socket.close(1000, 'x' * 124), throwsArgumentError);

      await socket.close(1000, 'clean');
    },
  );
}
