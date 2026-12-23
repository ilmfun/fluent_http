// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

/// Native Windows HTTP/1.1, HTTP/2, HTTP/3 (QUIC), and WebSocket client for
/// Dart and Flutter powered by Windows' WinHTTP and Schannel APIs.
///
/// Designed as a drop-in Windows counterpart to `package:cronet_http` (Android)
/// and `package:cupertino_http` (iOS & macOS), implementing `package:http`'s
/// [Client] (including [Abortable] cancellation and `http_profile` DevTools
/// profiling) and `package:web_socket`'s [WebSocket].
///
/// ## Quick Start
///
/// ```dart
/// import 'dart:io';
/// import 'package:http/http.dart';
/// import 'package:http/io_client.dart';
/// import 'package:fluent_http/fluent_http.dart';
///
/// Client createHttpClient() {
///   if (Platform.isWindows) {
///     return WinHttpClient.defaultConfiguration();
///   }
///   return IOClient(HttpClient());
/// }
/// ```
library;

import 'package:http/http.dart';
import 'package:web_socket/web_socket.dart';

export 'src/winhttp_client.dart' show WinHttpClient, WinHttpStreamedResponse;
export 'src/winhttp_configuration.dart'
    show
        WinHttpAutoLogonPolicy,
        WinHttpConfiguration,
        WinHttpProtocol,
        WinHttpProxyConfiguration,
        WinHttpProxyMode;
export 'src/winhttp_exception.dart'
    show
        WinHttpErrorCode,
        WinHttpException,
        WinHttpNetworkException,
        WinHttpProtocolException,
        WinHttpTimeoutException,
        WinHttpTlsException;
export 'src/winhttp_web_socket.dart'
    show WinHttpWebSocket, WinHttpWebSocketException;
