## 0.1.0

- Initial release of `fluent_http`, a native Windows HTTP/1.1, HTTP/2, HTTP/3 (QUIC), and WebSocket client for Dart and Flutter powered by WinHTTP and Schannel.
- Implemented `WinHttpClient` (`package:http` `Client` + `Abortable`) with asynchronous non-blocking WinHTTP I/O, pull-based response backpressure, streaming uploads/downloads, HTTP/2 & HTTP/3 protocol negotiation, automatic gzip/deflate decompression, automatic Windows proxy/PAC/WPAD support, RFC 9110 cross-origin redirect sanitization, and `http_profile` DevTools integration.
- Implemented `WinHttpWebSocket` (`package:web_socket` `WebSocket`) using native WinHTTP WebSocket upgrade and framing.
- Added structured `WinHttpException` hierarchy (`WinHttpNetworkException`, `WinHttpTimeoutException`, `WinHttpTlsException`, `WinHttpProtocolException`) with Win32 error classification.
