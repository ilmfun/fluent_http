## 0.2.0

- **Breaking — Cohesive `Fluent*` public API:** Renamed public Dart types and source files to align cleanly with the `fluent_http` package name (mirroring `CupertinoClient`/`CupertinoWebSocket` and `CronetClient`):
  - `WinHttpClient` -> `FluentClient`, `WinHttpStreamedResponse` -> `FluentStreamedResponse`
  - `WinHttpConfiguration` -> `FluentConfiguration`, `WinHttpProtocol` -> `FluentProtocol`, `WinHttpProxyMode` -> `FluentProxyMode`, `WinHttpProxyConfiguration` -> `FluentProxyConfiguration`, `WinHttpAutoLogonPolicy` -> `FluentAutoLogonPolicy`
  - `WinHttpException` -> `FluentHttpException`, `WinHttpNetworkException` -> `FluentNetworkException`, `WinHttpTimeoutException` -> `FluentTimeoutException`, `WinHttpTlsException` -> `FluentTlsException`, `WinHttpProtocolException` -> `FluentProtocolException`
  - `WinHttpWebSocket` -> `FluentWebSocket`, `WinHttpWebSocketException` -> `FluentWebSocketException`
  - Kept `WinHttpErrorCode` for raw Win32 `ERROR_WINHTTP_*` error constants from `winhttp.h`.
- **Native safety & parity fixes:**
  - Persisted the WebSocket close-reason buffer inside the native context for the full lifetime of asynchronous `WinHttpWebSocketClose`.
  - Applied `enableCookies` and `enableTlsRevocationCheck` consistently to WebSocket upgrade handshakes as well as HTTP requests.
  - Added strict validation for empty/invalid HTTP & WebSocket header names, WebSocket CRLF header injection, WebSocket subprotocol tokens, negative timeouts, and empty named proxy strings.
- Updated `pubspec.yaml` topics to include `winhttp` alongside `http`, `network`, `windows`, and `http3`.

## 0.1.0

- Initial release of `fluent_http`, a native Windows HTTP/1.1, HTTP/2, HTTP/3 (QUIC), and WebSocket client for Dart and Flutter powered by WinHTTP and Schannel.
- Implemented asynchronous non-blocking WinHTTP I/O, pull-based response backpressure, streaming uploads/downloads, HTTP/2 & HTTP/3 protocol negotiation, automatic gzip/deflate decompression, automatic Windows proxy/PAC/WPAD support, RFC 9110 cross-origin redirect sanitization, `http_profile` DevTools integration, and native WinHTTP WebSocket support.
