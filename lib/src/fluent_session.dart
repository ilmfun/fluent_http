// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'fluent_configuration.dart';
import 'fluent_exception.dart';
import 'native_winhttp_bindings.dart';

/// Internal callback target for an active native HTTP request or WebSocket.
typedef FluentEventHandler =
    void Function(int eventType, int arg1, int arg2, Uint8List? data);

/// Manages a single native `HINTERNET` async WinHTTP session, its
/// `NativeCallable.listener` dispatcher, and child operation routing.
final class FluentSessionManager {
  static int _nextTag = 1;
  static int _nextRequestId = 1;

  final FluentConfiguration configuration;
  final int _sessionTag;
  late final int sessionHandle;
  late final bool isHttp2Supported;
  late final bool isHttp3Supported;
  late final NativeCallable<WinHttpBridgeCallbackNative> _nativeCallback;

  final Map<int, FluentEventHandler> _handlers = {};
  bool _closed = false;
  bool _nativeClosed = false;

  FluentSessionManager(this.configuration) : _sessionTag = _nextTag++ {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'package:fluent_http is only supported on Windows.',
      );
    }
    _validateConfiguration(configuration);

    _nativeCallback = NativeCallable<WinHttpBridgeCallbackNative>.listener(
      _onNativeEvent,
    );
    // Do not keep the Dart isolate alive while idle (zero active operations).
    _nativeCallback.keepIsolateAlive = false;

    final handle = using((arena) {
      final cfg = arena<WinHttpSessionConfigNative>();
      final uaPtr = configuration.userAgent.toNativeUtf8(allocator: arena);
      cfg.ref.userAgent = uaPtr.cast<Char>();
      cfg.ref.proxyMode = switch (configuration.proxy.mode) {
        FluentProxyMode.automatic => kWinHttpProxyAutomatic,
        FluentProxyMode.direct => kWinHttpProxyDirect,
        FluentProxyMode.named => kWinHttpProxyNamed,
      };
      final proxyName = configuration.proxy.proxyName;
      cfg.ref.proxyName = proxyName != null && proxyName.isNotEmpty
          ? proxyName.toNativeUtf8(allocator: arena).cast<Char>()
          : nullptr;
      final proxyBypass = configuration.proxy.bypassList;
      cfg.ref.proxyBypass = proxyBypass != null && proxyBypass.isNotEmpty
          ? proxyBypass.toNativeUtf8(allocator: arena).cast<Char>()
          : nullptr;
      cfg.ref.enableHttp2 = configuration.enableHttp2 ? 1 : 0;
      cfg.ref.enableHttp3 = configuration.enableHttp3 ? 1 : 0;
      cfg.ref.enableDecompression = configuration.enableAutomaticDecompression
          ? 1
          : 0;
      cfg.ref.enableCookies = configuration.enableCookies ? 1 : 0;
      cfg.ref.enableTlsRevocation = configuration.enableTlsRevocationCheck
          ? 1
          : 0;
      cfg.ref.autoLogonPolicy = switch (configuration.autoLogonPolicy) {
        FluentAutoLogonPolicy.onlyIfBypassProxy => kWinHttpAutoLogonMedium,
        FluentAutoLogonPolicy.always => kWinHttpAutoLogonLow,
        FluentAutoLogonPolicy.never => kWinHttpAutoLogonHigh,
      };
      cfg.ref.resolveTimeoutMs = configuration.resolveTimeout.inMilliseconds;
      cfg.ref.connectTimeoutMs = configuration.connectTimeout.inMilliseconds;
      cfg.ref.sendTimeoutMs = configuration.sendTimeout.inMilliseconds;
      cfg.ref.receiveTimeoutMs = configuration.receiveTimeout.inMilliseconds;
      cfg.ref.maxConnectionsPerHost =
          configuration.maxConnectionsPerServer ?? 0;
      cfg.ref.readBufferSize = configuration.readBufferSize;

      final outProto = arena<Int32>();
      final outErr = arena<Uint32>();
      final h = winHttpSessionCreate(
        cfg,
        _sessionTag,
        _nativeCallback.nativeFunction,
        outProto,
        outErr,
      );
      if (h == 0) {
        final err = outErr.value;
        _nativeCallback.close();
        _nativeClosed = true;
        throw FluentHttpException(
          'Failed to initialize WinHTTP session',
          Uri(),
          errorCode: err,
        );
      }
      final flags = outProto.value;
      isHttp2Supported = (flags & 0x1) != 0;
      isHttp3Supported = (flags & 0x2) != 0;
      return h;
    });

    sessionHandle = handle;
  }

  static void _validateConfiguration(FluentConfiguration cfg) {
    if (cfg.resolveTimeout < Duration.zero) {
      throw ArgumentError.value(
        cfg.resolveTimeout,
        'resolveTimeout',
        'must be >= Duration.zero',
      );
    }
    if (cfg.connectTimeout < Duration.zero) {
      throw ArgumentError.value(
        cfg.connectTimeout,
        'connectTimeout',
        'must be >= Duration.zero',
      );
    }
    if (cfg.sendTimeout < Duration.zero) {
      throw ArgumentError.value(
        cfg.sendTimeout,
        'sendTimeout',
        'must be >= Duration.zero',
      );
    }
    if (cfg.receiveTimeout < Duration.zero) {
      throw ArgumentError.value(
        cfg.receiveTimeout,
        'receiveTimeout',
        'must be >= Duration.zero',
      );
    }
    final maxConns = cfg.maxConnectionsPerServer;
    if (maxConns != null && maxConns <= 0) {
      throw ArgumentError.value(
        maxConns,
        'maxConnectionsPerServer',
        'must be positive when provided',
      );
    }
    if (cfg.readBufferSize <= 0) {
      throw ArgumentError.value(
        cfg.readBufferSize,
        'readBufferSize',
        'must be positive',
      );
    }
    if (cfg.proxy.mode == FluentProxyMode.named &&
        (cfg.proxy.proxyName == null || cfg.proxy.proxyName!.trim().isEmpty)) {
      throw ArgumentError.value(
        cfg.proxy.proxyName,
        'proxy.proxyName',
        'must be non-empty when using FluentProxyMode.named',
      );
    }
  }

  bool get isClosed => _closed;

  int allocateOperationId() => _nextRequestId++;

  void registerHandler(int operationId, FluentEventHandler handler) {
    _handlers[operationId] = handler;
    _syncIsolateLiveness();
  }

  void unregisterHandler(int operationId) {
    _handlers.remove(operationId);
    _syncIsolateLiveness();
  }

  void _syncIsolateLiveness() {
    if (_nativeClosed) return;
    _nativeCallback.keepIsolateAlive = _handlers.isNotEmpty || _closed;
  }

  void _onNativeEvent(
    int sessionTag,
    int requestId,
    int eventType,
    int arg1,
    int arg2,
    Pointer<Uint8> dataPtr,
    int dataLen,
  ) {
    Uint8List? bytes;
    if (dataPtr != nullptr) {
      try {
        if (dataLen > 0) {
          bytes = Uint8List.fromList(dataPtr.asTypedList(dataLen));
        }
      } finally {
        winHttpBridgeFree(dataPtr);
      }
    }

    if (eventType == kWinHttpEventSessionClosed) {
      if (!_nativeClosed) {
        _nativeClosed = true;
        _nativeCallback.close();
      }
      return;
    }

    final handler = _handlers[requestId];
    if (handler != null) {
      handler(eventType, arg1, arg2, bytes);
    }

    if (eventType == kWinHttpEventRequestClosed ||
        eventType == kWinHttpEventWsClosed) {
      _handlers.remove(requestId);
      _syncIsolateLiveness();
    }
  }

  void close({bool cancelActive = false}) {
    if (_nativeClosed) return;
    if (_closed && !cancelActive) return;
    _closed = true;
    // Keep isolate alive briefly until C++ emits SESSION_CLOSED so the
    // NativeCallable is never torn down before the final event arrives.
    _nativeCallback.keepIsolateAlive = true;
    winHttpSessionClose(sessionHandle, cancelActive ? 1 : 0);
  }
}

FluentProtocol protocolFromBridgeCode(int code) => switch (code) {
  kWinHttpProtoHttp1_0 => FluentProtocol.http1_0,
  kWinHttpProtoHttp1_1 => FluentProtocol.http1_1,
  kWinHttpProtoHttp2 => FluentProtocol.http2,
  kWinHttpProtoHttp3 => FluentProtocol.http3,
  _ => FluentProtocol.unknown,
};
