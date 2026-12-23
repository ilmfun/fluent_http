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
/// import 'package:fluent_http/fluent_http.dart';
/// import 'package:http/http.dart';
/// import 'package:http/io_client.dart';
///
/// Client createHttpClient() {
///   if (Platform.isWindows) {
///     return FluentClient.defaultConfiguration();
///   }
///   return IOClient(HttpClient());
/// }
/// ```
library;

import 'package:http/http.dart';
import 'package:web_socket/web_socket.dart';

export 'src/fluent_client.dart' show FluentClient, FluentStreamedResponse;
export 'src/fluent_configuration.dart'
    show
        FluentAutoLogonPolicy,
        FluentConfiguration,
        FluentProtocol,
        FluentProxyConfiguration,
        FluentProxyMode;
export 'src/fluent_exception.dart'
    show
        FluentHttpException,
        FluentNetworkException,
        FluentProtocolException,
        FluentTimeoutException,
        FluentTlsException,
        WinHttpErrorCode;
export 'src/fluent_web_socket.dart'
    show FluentWebSocket, FluentWebSocketException;
