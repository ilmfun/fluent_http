// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

@DefaultAsset('package:fluent_http/src/native_winhttp_bindings.dart')
library;

import 'dart:ffi';

// Proxy modes matching WinHttpBridgeProxyMode in src/winhttp_bridge.h.
const int kWinHttpProxyAutomatic = 0;
const int kWinHttpProxyDirect = 1;
const int kWinHttpProxyNamed = 2;

// Auto-logon policies matching WinHttpBridgeAutoLogon.
const int kWinHttpAutoLogonMedium = 0;
const int kWinHttpAutoLogonLow = 1;
const int kWinHttpAutoLogonHigh = 2;

// Protocol IDs matching WinHttpBridgeProtocol.
const int kWinHttpProtoUnknown = 0;
const int kWinHttpProtoHttp1_0 = 1;
const int kWinHttpProtoHttp1_1 = 2;
const int kWinHttpProtoHttp2 = 3;
const int kWinHttpProtoHttp3 = 4;

// Event IDs matching WinHttpBridgeEventType.
const int kWinHttpEventHeaders = 1;
const int kWinHttpEventData = 2;
const int kWinHttpEventComplete = 3;
const int kWinHttpEventReadyForWrite = 4;
const int kWinHttpEventError = 5;
const int kWinHttpEventRequestClosed = 6;
const int kWinHttpEventSessionClosed = 7;

const int kWinHttpEventWsOpened = 20;
const int kWinHttpEventWsData = 21;
const int kWinHttpEventWsCloseReceived = 22;
const int kWinHttpEventWsSendComplete = 23;
const int kWinHttpEventWsError = 24;
const int kWinHttpEventWsClosed = 25;

// Request flags bitmask.
const int kWinHttpReqFlagDisableDecompression = 0x1;
const int kWinHttpReqFlagIsHead = 0x2;

// Body modes.
const int kWinHttpBodyBuffered = 0;
const int kWinHttpBodyStreamKnownLength = 1;
const int kWinHttpBodyStreamChunked = 2;

typedef WinHttpBridgeCallbackNative =
    Void Function(
      Int64 sessionTag,
      Int64 requestId,
      Int32 eventType,
      Int64 arg1,
      Int64 arg2,
      Pointer<Uint8> data,
      Int32 dataLen,
    );

final class WinHttpSessionConfigNative extends Struct {
  external Pointer<Char> userAgent;

  @Int32()
  external int proxyMode;

  external Pointer<Char> proxyName;

  external Pointer<Char> proxyBypass;

  @Int32()
  external int enableHttp2;

  @Int32()
  external int enableHttp3;

  @Int32()
  external int enableDecompression;

  @Int32()
  external int enableCookies;

  @Int32()
  external int enableTlsRevocation;

  @Int32()
  external int autoLogonPolicy;

  @Int32()
  external int resolveTimeoutMs;

  @Int32()
  external int connectTimeoutMs;

  @Int32()
  external int sendTimeoutMs;

  @Int32()
  external int receiveTimeoutMs;

  @Int32()
  external int maxConnectionsPerHost;

  @Int32()
  external int readBufferSize;
}

@Native<
  Int64 Function(
    Pointer<WinHttpSessionConfigNative>,
    Int64,
    Pointer<NativeFunction<WinHttpBridgeCallbackNative>>,
    Pointer<Int32>,
    Pointer<Uint32>,
  )
>(symbol: 'winhttp_session_create')
external int winHttpSessionCreate(
  Pointer<WinHttpSessionConfigNative> config,
  int sessionTag,
  Pointer<NativeFunction<WinHttpBridgeCallbackNative>> callback,
  Pointer<Int32> outProtocolFlags,
  Pointer<Uint32> outError,
);

@Native<Void Function(Int64, Int32)>(symbol: 'winhttp_session_close')
external void winHttpSessionClose(int sessionHandle, int cancelActive);

@Native<
  Uint32 Function(
    Int64,
    Int64,
    Pointer<Char>,
    Pointer<Char>,
    Uint16,
    Int32,
    Pointer<Char>,
    Pointer<Char>,
    Int32,
    Int64,
    Pointer<Uint8>,
    Int32,
    Int32,
  )
>(symbol: 'winhttp_request_start')
external int winHttpRequestStart(
  int sessionHandle,
  int requestId,
  Pointer<Char> methodUtf8,
  Pointer<Char> hostUtf8,
  int port,
  int isHttps,
  Pointer<Char> pathAndQueryUtf8,
  Pointer<Char> headersUtf8,
  int bodyMode,
  int totalBodyLength,
  Pointer<Uint8> initialBody,
  int initialBodyLen,
  int requestFlags,
);

@Native<Uint32 Function(Int64, Int64, Pointer<Uint8>, Int32)>(
  symbol: 'winhttp_request_write_chunk',
)
external int winHttpRequestWriteChunk(
  int sessionHandle,
  int requestId,
  Pointer<Uint8> data,
  int len,
);

@Native<Uint32 Function(Int64, Int64)>(symbol: 'winhttp_request_finish_body')
external int winHttpRequestFinishBody(int sessionHandle, int requestId);

@Native<Uint32 Function(Int64, Int64)>(symbol: 'winhttp_request_read_next')
external int winHttpRequestReadNext(int sessionHandle, int requestId);

@Native<Void Function(Int64, Int64)>(symbol: 'winhttp_request_cancel')
external void winHttpRequestCancel(int sessionHandle, int requestId);

@Native<
  Uint32 Function(
    Int64,
    Int64,
    Pointer<Char>,
    Uint16,
    Int32,
    Pointer<Char>,
    Pointer<Char>,
  )
>(symbol: 'winhttp_ws_connect')
external int winHttpWsConnect(
  int sessionHandle,
  int wsId,
  Pointer<Char> hostUtf8,
  int port,
  int isWss,
  Pointer<Char> pathAndQueryUtf8,
  Pointer<Char> headersUtf8,
);

@Native<Uint32 Function(Int64, Int64, Int64, Int32, Pointer<Uint8>, Int32)>(
  symbol: 'winhttp_ws_send',
)
external int winHttpWsSend(
  int sessionHandle,
  int wsId,
  int sendId,
  int isBinary,
  Pointer<Uint8> data,
  int len,
);

@Native<Uint32 Function(Int64, Int64)>(symbol: 'winhttp_ws_receive_next')
external int winHttpWsReceiveNext(int sessionHandle, int wsId);

@Native<Uint32 Function(Int64, Int64, Uint16, Pointer<Char>, Int32)>(
  symbol: 'winhttp_ws_close',
)
external int winHttpWsClose(
  int sessionHandle,
  int wsId,
  int statusCode,
  Pointer<Char> reasonUtf8,
  int reasonLen,
);

@Native<Void Function(Int64, Int64)>(symbol: 'winhttp_ws_abort')
external void winHttpWsAbort(int sessionHandle, int wsId);

@Native<Void Function(Pointer<Uint8>)>(symbol: 'winhttp_bridge_free')
external void winHttpBridgeFree(Pointer<Uint8> ptr);
