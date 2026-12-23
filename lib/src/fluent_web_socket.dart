// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:web_socket/web_socket.dart';

import 'fluent_configuration.dart';
import 'fluent_session.dart';
import 'native_winhttp_bindings.dart';

/// Exception thrown when a native WinHTTP WebSocket operation fails.
class FluentWebSocketException extends WebSocketException {
  /// Underlying Win32 / WinHTTP error code.
  final int errorCode;

  FluentWebSocketException(super.message, {required this.errorCode});

  @override
  String toString() => 'FluentWebSocketException: $message [code=$errorCode]';
}

final class _QueuedWsSend {
  final int sendId;
  final bool isBinary;
  final Uint8List bytes;

  const _QueuedWsSend({
    required this.sendId,
    required this.isBinary,
    required this.bytes,
  });
}

/// A native Windows [WebSocket] powered by WinHTTP's `WinHttpWebSocket*` APIs,
/// Schannel TLS, and Windows system proxy / PAC / WPAD support.
///
/// Mirrors `CupertinoWebSocket` from `package:cupertino_http` and implements
/// Dart's standard `package:web_socket` [WebSocket] interface (adaptable to
/// `package:web_socket_channel` via `AdapterWebSocketChannel`).
class FluentWebSocket implements WebSocket {
  static int _nextSendId = 1;

  final FluentSessionManager _session;
  final bool _ownsSession;
  final int _wsId;

  @override
  final String protocol;

  late final StreamController<WebSocketEvent> _eventsController;
  final Queue<_QueuedWsSend> _sendQueue = Queue<_QueuedWsSend>();
  final BytesBuilder _fragmentBuilder = BytesBuilder(copy: false);
  bool? _fragmentIsBinary;

  bool _sendInFlight = false;
  bool _recvInFlight = false;
  bool _streamListening = false;
  bool _streamPaused = false;
  bool _localCloseSent = false;
  bool _closeEventEmitted = false;
  bool _closed = false;
  final Completer<void> _closedCompleter = Completer<void>();

  FluentWebSocket._({
    required FluentSessionManager session,
    required bool ownsSession,
    required int wsId,
    required this.protocol,
  }) : _session = session,
       _ownsSession = ownsSession,
       _wsId = wsId {
    _eventsController = StreamController<WebSocketEvent>(
      onListen: () {
        _streamListening = true;
        _streamPaused = false;
        _pumpReceive();
      },
      onPause: () {
        _streamPaused = true;
      },
      onResume: () {
        _streamPaused = false;
        _pumpReceive();
      },
      onCancel: () async {
        if (!_closed) {
          winHttpWsAbort(_session.sessionHandle, _wsId);
        }
        await _closedCompleter.future;
      },
    );
  }

  /// Opens a native WinHTTP WebSocket connection to [url] (`ws://` or `wss://`).
  static Future<FluentWebSocket> connect(
    Uri url, {
    Iterable<String>? protocols,
    Map<String, String>? headers,
    FluentConfiguration? configuration,
  }) async {
    final scheme = url.scheme.toLowerCase();
    if (scheme != 'ws' && scheme != 'wss') {
      throw ArgumentError.value(
        url,
        'url',
        'only ws: and wss: schemes are supported',
      );
    }
    if (url.host.isEmpty) {
      throw ArgumentError.value(url, 'url', 'host cannot be empty');
    }

    final headerBuf = StringBuffer();
    if (headers != null) {
      for (final entry in headers.entries) {
        if (entry.key.trim().isEmpty ||
            entry.key.contains(':') ||
            entry.key.contains('\r') ||
            entry.key.contains('\n')) {
          throw ArgumentError.value(
            entry.key,
            'headers',
            'invalid HTTP header name',
          );
        }
        if (entry.value.contains('\r') || entry.value.contains('\n')) {
          throw ArgumentError.value(
            entry.value,
            'headers',
            'header value for "${entry.key}" cannot contain CR/LF',
          );
        }
        headerBuf
          ..write(entry.key)
          ..write(': ')
          ..write(entry.value)
          ..write('\r\n');
      }
    }

    if (protocols != null) {
      final protoList = <String>[];
      for (final p in protocols) {
        final trimmed = p.trim();
        if (trimmed.isEmpty) continue;
        if (trimmed.contains('\r') ||
            trimmed.contains('\n') ||
            trimmed.contains(',')) {
          throw ArgumentError.value(
            p,
            'protocols',
            'invalid WebSocket subprotocol token',
          );
        }
        protoList.add(trimmed);
      }
      if (protoList.isNotEmpty) {
        headerBuf
          ..write('Sec-WebSocket-Protocol: ')
          ..write(protoList.join(', '))
          ..write('\r\n');
      }
    }

    final session = FluentSessionManager(
      configuration ?? const FluentConfiguration.defaultConfiguration(),
    );
    final wsId = session.allocateOperationId();
    final readyCompleter = Completer<FluentWebSocket>();
    FluentWebSocket? activeSocket;

    session.registerHandler(wsId, (eventType, arg1, arg2, data) {
      if (eventType == kWinHttpEventWsOpened) {
        if (readyCompleter.isCompleted) return;
        final negotiated = data == null
            ? ''
            : utf8.decode(data, allowMalformed: true).trim();
        final ws = FluentWebSocket._(
          session: session,
          ownsSession: true,
          wsId: wsId,
          protocol: negotiated,
        );
        activeSocket = ws;
        readyCompleter.complete(ws);
        return;
      }

      if (activeSocket != null) {
        activeSocket!._handleEvent(eventType, arg1, arg2, data);
        return;
      }

      // Pre-open failure or early close.
      if (eventType == kWinHttpEventWsError) {
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(
            FluentWebSocketException(
              'WebSocket handshake failed (code=$arg1, status=$arg2)',
              errorCode: arg1,
            ),
          );
        }
      } else if (eventType == kWinHttpEventWsClosed) {
        if (!readyCompleter.isCompleted) {
          readyCompleter.completeError(
            FluentWebSocketException(
              'WebSocket closed before handshake completed',
              errorCode: 0,
            ),
          );
        }
        session.close(cancelActive: true);
      }
    });

    final isWss = scheme == 'wss';
    final port = url.hasPort ? url.port : (isWss ? 443 : 80);
    final path = url.path.isEmpty ? '/' : url.path;
    final pathAndQuery = url.hasQuery ? '$path?${url.query}' : path;
    final rawHeaders = headerBuf.toString();

    final rc = using((arena) {
      final hostPtr = url.host.toNativeUtf8(allocator: arena).cast<Char>();
      final pathPtr = pathAndQuery.toNativeUtf8(allocator: arena).cast<Char>();
      final hdrPtr = rawHeaders.isNotEmpty
          ? rawHeaders.toNativeUtf8(allocator: arena).cast<Char>()
          : nullptr;
      return winHttpWsConnect(
        session.sessionHandle,
        wsId,
        hostPtr,
        port,
        isWss ? 1 : 0,
        pathPtr,
        hdrPtr,
      );
    });

    if (rc != 0) {
      session.unregisterHandler(wsId);
      session.close(cancelActive: true);
      throw FluentWebSocketException(
        'Failed to start WebSocket connection',
        errorCode: rc,
      );
    }

    return readyCompleter.future;
  }

  @override
  Stream<WebSocketEvent> get events => _eventsController.stream;

  @override
  void sendBytes(Uint8List b) {
    if (_closed || _localCloseSent) {
      throw WebSocketConnectionClosed();
    }
    _sendQueue.add(
      _QueuedWsSend(
        sendId: _nextSendId++,
        isBinary: true,
        bytes: Uint8List.fromList(b),
      ),
    );
    _pumpSend();
  }

  @override
  void sendText(String s) {
    if (_closed || _localCloseSent) {
      throw WebSocketConnectionClosed();
    }
    _sendQueue.add(
      _QueuedWsSend(
        sendId: _nextSendId++,
        isBinary: false,
        bytes: Uint8List.fromList(utf8.encode(s)),
      ),
    );
    _pumpSend();
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_closed || _localCloseSent) {
      throw WebSocketConnectionClosed();
    }
    if (code != null && code != 1000 && !(code >= 3000 && code <= 4999)) {
      throw ArgumentError.value(
        code,
        'code',
        'Invalid WebSocket close code (must be 1000 or 3000..4999)',
      );
    }
    if (reason != null && code == null) {
      throw ArgumentError.value(
        reason,
        'reason',
        'Close reason requires a close code',
      );
    }
    final reasonBytes = reason != null ? utf8.encode(reason) : const <int>[];
    if (reasonBytes.length > 123) {
      throw ArgumentError.value(
        reason,
        'reason',
        'Close reason must be <= 123 UTF-8 bytes',
      );
    }

    _localCloseSent = true;
    _sendQueue.clear();

    final effectiveCode = code ?? 1000;
    using((arena) {
      Pointer<Char> reasonPtr = nullptr;
      if (reasonBytes.isNotEmpty) {
        final raw = arena<Uint8>(reasonBytes.length);
        raw.asTypedList(reasonBytes.length).setAll(0, reasonBytes);
        reasonPtr = raw.cast<Char>();
      }
      winHttpWsClose(
        _session.sessionHandle,
        _wsId,
        effectiveCode,
        reasonPtr,
        reasonBytes.length,
      );
    });

    await _closedCompleter.future;
  }

  void _pumpSend() {
    if (_closed || _localCloseSent || _sendInFlight || _sendQueue.isEmpty) {
      return;
    }
    final item = _sendQueue.removeFirst();
    _sendInFlight = true;
    final rc = using((arena) {
      Pointer<Uint8> ptr = nullptr;
      if (item.bytes.isNotEmpty) {
        ptr = arena<Uint8>(item.bytes.length);
        ptr.asTypedList(item.bytes.length).setAll(0, item.bytes);
      }
      return winHttpWsSend(
        _session.sessionHandle,
        _wsId,
        item.sendId,
        item.isBinary ? 1 : 0,
        ptr,
        item.bytes.length,
      );
    });
    if (rc != 0) {
      _sendInFlight = false;
      _handleFatalError(rc);
    }
  }

  void _pumpReceive() {
    if (_closed || _recvInFlight || !_streamListening || _streamPaused) {
      return;
    }
    _recvInFlight = true;
    final rc = winHttpWsReceiveNext(_session.sessionHandle, _wsId);
    if (rc != 0) {
      _recvInFlight = false;
      _handleFatalError(rc);
    }
  }

  void _handleEvent(int eventType, int arg1, int arg2, Uint8List? data) {
    switch (eventType) {
      case kWinHttpEventWsData:
        _recvInFlight = false;
        if (_closed) return;
        final isBinary = arg1 == 2 || arg1 == 3;
        final isFragment = arg1 == 1 || arg1 == 3;
        if (data != null && data.isNotEmpty) {
          _fragmentBuilder.add(data);
        }
        _fragmentIsBinary ??= isBinary;
        if (!isFragment) {
          final fullBytes = _fragmentBuilder.takeBytes();
          final binary = _fragmentIsBinary ?? isBinary;
          _fragmentIsBinary = null;
          if (!_eventsController.isClosed) {
            if (binary) {
              _eventsController.add(BinaryDataReceived(fullBytes));
            } else {
              _eventsController.add(
                TextDataReceived(utf8.decode(fullBytes, allowMalformed: true)),
              );
            }
          }
        }
        _pumpReceive();
        break;

      case kWinHttpEventWsCloseReceived:
        _recvInFlight = false;
        if (!_closed) {
          final reason = data == null
              ? ''
              : utf8.decode(data, allowMalformed: true);
          if (!_closeEventEmitted && !_eventsController.isClosed) {
            _closeEventEmitted = true;
            _eventsController.add(CloseReceived(arg1, reason));
          }
          if (!_localCloseSent) {
            _localCloseSent = true;
            winHttpWsClose(_session.sessionHandle, _wsId, arg1, nullptr, 0);
          } else {
            winHttpWsAbort(_session.sessionHandle, _wsId);
          }
        }
        break;

      case kWinHttpEventWsSendComplete:
        _sendInFlight = false;
        if (arg2 != 0) {
          _handleFatalError(arg2);
        } else {
          _pumpSend();
        }
        break;

      case kWinHttpEventWsError:
        _recvInFlight = false;
        _sendInFlight = false;
        _handleFatalError(arg1);
        break;

      case kWinHttpEventWsClosed:
        _finishClosed();
        break;
    }
  }

  void _handleFatalError(int errorCode) {
    if (_closed) return;
    if (!_closeEventEmitted &&
        !_localCloseSent &&
        !_eventsController.isClosed) {
      _closeEventEmitted = true;
      _eventsController.add(CloseReceived(1006, 'WinHTTP error $errorCode'));
    }
    _localCloseSent = true;
    winHttpWsAbort(_session.sessionHandle, _wsId);
  }

  void _finishClosed() {
    if (_closed) return;
    _closed = true;
    _sendQueue.clear();
    if (!_eventsController.isClosed) {
      unawaited(_eventsController.close());
    }
    if (!_closedCompleter.isCompleted) {
      _closedCompleter.complete();
    }
    if (_ownsSession) {
      _session.close(cancelActive: false);
    }
  }
}
