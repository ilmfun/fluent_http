# fluent_http

Native Windows **HTTP/1.1, HTTP/2, HTTP/3 (QUIC), and WebSocket** client for Dart and Flutter, powered by Windows' built-in **WinHTTP** and **Schannel** stack.

Built as a drop-in Windows companion to [`cronet_http`](https://pub.dev/packages/cronet_http) (Android) and [`cupertino_http`](https://pub.dev/packages/cupertino_http) (iOS & macOS), implementing `package:http`'s `Client` (including `Abortable` requests and DevTools `http_profile` telemetry) and `package:web_socket`'s `WebSocket`.

## Features

- **HTTP/2 & HTTP/3 (QUIC) natively on Windows:** Enables `WINHTTP_PROTOCOL_FLAG_HTTP2` on Windows 10+ and `WINHTTP_PROTOCOL_FLAG_HTTP3` on Windows 11 22H2+ with automatic, silent fallback on older Windows builds.
- **Native Schannel TLS & Windows Certificate Store:** Trusts Windows' OS root authorities, dynamic CTL/AIA updates, and corporate/enterprise CAs automatically.
- **Automatic Windows Proxy, PAC & WPAD:** Uses `WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY` with configurable Windows Integrated Authentication (NTLM / Negotiate / Kerberos) or explicit/direct proxy overrides.
- **Zero UI-Thread Blocking:** Asynchronous `WINHTTP_FLAG_ASYNC` threadpool I/O via Dart FFI Build Hooks (`code_assets`) on both **Windows x64** and **Windows ARM64** — works in both Flutter apps and pure Dart CLI tools.
- **Backpressure-Aware Streaming:** Pull-based response streaming (`WinHttpQueryDataAvailable` + `WinHttpReadData`) and streaming request uploads (`WinHttpWriteData`, including chunked transfer encoding for unknown-length streams).
- **Full `Abortable` & RFC 9110 Compliance:** Immediate native handle cancellation on abort/timeout, cross-origin sensitive header stripping (`Authorization`, `Cookie`, `Host`, `Proxy-Authorization`) on redirects, transparent `gzip`/`deflate` decompression, and DevTools Network Inspector profiling.
- **Native `FluentWebSocket`:** Implements `package:web_socket`'s `WebSocket` interface over WinHTTP WebSocket APIs with proxy, cookie, and Schannel TLS support.

## Installation

```yaml
dependencies:
  http: ^1.5.0
  fluent_http: ^0.2.0
```

`fluent_http` compiles its native bridge (`fluent_http_native.dll`) automatically via Dart Build Hooks **only when targeting Windows**, so it can safely remain in `dependencies:` of cross-platform Flutter apps targeting Android, iOS, macOS, and Linux.

## Usage

### Basic HTTP/2 & HTTP/3 Requests

```dart
import 'package:fluent_http/fluent_http.dart';
import 'package:http/http.dart' as http;

Future<void> main() async {
  final client = FluentClient.defaultConfiguration();
  try {
    final response = await client.send(
      http.Request('GET', Uri.https('example.com', '/')),
    );
    print('Status: ${response.statusCode}, Protocol: ${response.negotiatedProtocol}');
    print(await response.stream.bytesToString());
  } finally {
    client.close();
  }
}
```

### Cross-Platform Pattern (with `cronet_http` and `cupertino_http`)

```dart
import 'dart:io';
import 'package:fluent_http/fluent_http.dart';
import 'package:http/http.dart';
import 'package:http/io_client.dart';

Client createPlatformHttpClient() {
  if (Platform.isWindows) {
    return FluentClient.fromConfiguration(
      const FluentConfiguration(
        enableHttp2: true,
        enableHttp3: true,
        connectTimeout: Duration(seconds: 15),
        receiveTimeout: Duration(seconds: 30),
        maxConnectionsPerServer: 12,
      ),
    );
  }
  // Use CronetClient on Android, CupertinoClient on iOS/macOS, IOClient on Linux.
  return IOClient(HttpClient());
}
```

### Aborting In-Flight Requests

```dart
import 'dart:async';
import 'package:fluent_http/fluent_http.dart';
import 'package:http/http.dart' as http;

final client = FluentClient.defaultConfiguration();
final abort = Completer<void>();

final request = http.AbortableRequest(
  'GET',
  Uri.https('example.com', '/large-file'),
  abortTrigger: abort.future,
);

// Cancel immediately at any time:
abort.complete();
```

### Structured Error Handling

```dart
import 'package:fluent_http/fluent_http.dart';

try {
  await client.get(Uri.https('example.com', '/api'));
} on FluentTimeoutException catch (e) {
  print('Timed out (${e.errorCode}): ${e.message}');
} on FluentTlsException catch (e) {
  print('Schannel TLS error (${e.errorName}): ${e.message}');
} on FluentProtocolException catch (e) {
  if (e.isQuicError) {
    // Retry using FluentConfiguration.http2Only() on UDP-restricted networks.
  }
} on FluentNetworkException catch (e) {
  if (e.isNameResolutionError) {
    print('DNS resolution failed (${WinHttpErrorCode.nameNotResolved})');
  }
}
```

### Native Windows WebSocket (`FluentWebSocket`)

```dart
import 'package:fluent_http/fluent_http.dart';
import 'package:web_socket/web_socket.dart';

final socket = await FluentWebSocket.connect(
  Uri.parse('wss://echo.websocket.events'),
);

socket.events.listen((event) {
  switch (event) {
    case TextDataReceived(:final text):
      print('Received: $text');
    case BinaryDataReceived(:final data):
      print('Received ${data.length} bytes');
    case CloseReceived(:final code, :final reason):
      print('Closed: $code $reason');
  }
});

socket.sendText('hello from fluent_http');
await socket.close(1000, 'done');
```

## License & Disclaimer

Licensed under the [MIT License](LICENSE). Copyright (c) 2026 CHERRY SOFTWARES LLC. Published under `gilos.org`.

*Not affiliated with or endorsed by Microsoft Corporation. Windows, Fluent, and WinHTTP are trademarks of Microsoft Corporation.*
