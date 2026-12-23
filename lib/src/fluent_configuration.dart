// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

/// HTTP protocol version negotiated by WinHTTP for a response.
enum FluentProtocol {
  /// Protocol could not be determined.
  unknown('unknown'),

  /// HTTP/1.0.
  http1_0('http/1.0'),

  /// HTTP/1.1.
  http1_1('http/1.1'),

  /// HTTP/2 over TLS (RFC 9113).
  http2('h2'),

  /// HTTP/3 over QUIC (RFC 9114, Windows 11 22H2+).
  http3('h3');

  /// Standard ALPN / protocol identifier string (for example `'h3'`, `'h2'`,
  /// `'http/1.1'`).
  final String alpnName;

  const FluentProtocol(this.alpnName);
}

/// Strategy used by WinHTTP to resolve HTTP/HTTPS proxies.
enum FluentProxyMode {
  /// Uses Windows' native automatic proxy detection
  /// (`WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY`), seamlessly honoring WinINet
  /// manual proxy settings, PAC scripts, and WPAD.
  automatic,

  /// Connects directly to all origins, bypassing system proxy settings.
  direct,

  /// Routes traffic through an explicit proxy server string (for example
  /// `'127.0.0.1:8080'` or `'http=proxy:8080;https=proxy:8443'`).
  named,
}

/// Proxy configuration for [FluentConfiguration].
final class FluentProxyConfiguration {
  /// How WinHTTP resolves proxies for outgoing connections.
  final FluentProxyMode mode;

  /// Explicit proxy string used when [mode] is [FluentProxyMode.named].
  final String? proxyName;

  /// Semicolon-separated proxy bypass list used when [mode] is
  /// [FluentProxyMode.named] (for example `'<local>;*.internal.corp'`).
  final String? bypassList;

  /// Uses Windows' automatic OS proxy / PAC / WPAD configuration.
  const FluentProxyConfiguration.automatic()
    : mode = FluentProxyMode.automatic,
      proxyName = null,
      bypassList = null;

  /// Connects directly without using any proxy.
  const FluentProxyConfiguration.direct()
    : mode = FluentProxyMode.direct,
      proxyName = null,
      bypassList = null;

  /// Connects through a named proxy server with an optional bypass list.
  const FluentProxyConfiguration.named(String proxy, {String? bypass})
    : mode = FluentProxyMode.named,
      proxyName = proxy,
      bypassList = bypass;

  @override
  String toString() => switch (mode) {
    FluentProxyMode.automatic => 'FluentProxyConfiguration.automatic()',
    FluentProxyMode.direct => 'FluentProxyConfiguration.direct()',
    FluentProxyMode.named =>
      'FluentProxyConfiguration.named($proxyName, bypass: $bypassList)',
  };
}

/// Controls when WinHTTP automatically sends Windows Integrated Authentication
/// (NTLM / Negotiate / Kerberos) credentials to authenticating proxies or
/// intranet servers.
enum FluentAutoLogonPolicy {
  /// Sends default Windows credentials only for intranet / proxy-bypass hosts
  /// (`WINHTTP_AUTOLOGON_SECURITY_LEVEL_MEDIUM`, recommended default).
  onlyIfBypassProxy,

  /// Sends default Windows credentials whenever challenged
  /// (`WINHTTP_AUTOLOGON_SECURITY_LEVEL_LOW`).
  always,

  /// Never automatically sends Windows credentials
  /// (`WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH`).
  never,
}

/// Configuration for a [FluentClient] or [FluentWebSocket] session.
///
/// Mirrors the ergonomics of `URLSessionConfiguration` (`cupertino_http`) and
/// `CronetEngine.build` (`cronet_http`) while exposing Windows-native WinHTTP
/// and Schannel capabilities.
final class FluentConfiguration {
  /// Default `User-Agent` header sent when a request does not specify one.
  final String userAgent;

  /// Enables HTTP/2 (RFC 9113) on Windows 10 and newer.
  final bool enableHttp2;

  /// Enables HTTP/3 over QUIC (RFC 9114) on Windows 11 22H2 and newer.
  ///
  /// On Windows 10 or older builds where WinHTTP does not support HTTP/3,
  /// WinHTTP automatically and silently falls back to HTTP/2 (when
  /// [enableHttp2] is `true`) or HTTP/1.1.
  final bool enableHttp3;

  /// Enables transparent `gzip` and `deflate` response decompression.
  ///
  /// When enabled and a request does not supply an explicit `Accept-Encoding`
  /// header, WinHTTP advertises and decompresses `gzip` natively via
  /// `WINHTTP_OPTION_DECOMPRESSION` (stripping `Content-Encoding` and
  /// compressed `Content-Length`). If a server responds with
  /// `Content-Encoding: deflate` (RFC 1950 zlib or RFC 1951 raw), it is
  /// transparently decoded as well.
  final bool enableAutomaticDecompression;

  /// Whether WinHTTP maintains a session cookie jar across requests.
  ///
  /// Defaults to `false` to preserve standard stateless `package:http`
  /// semantics (matching `IOClient` and `CronetClient`). Explicit `Cookie`
  /// headers set on individual requests are always sent regardless.
  final bool enableCookies;

  /// Enables online TLS certificate revocation checking (CRL / OCSP) in
  /// Schannel (`WINHTTP_ENABLE_SSL_REVOCATION`).
  ///
  /// Defaults to `false` for fast handshakes and resilience on restrictive
  /// networks where CRL/OCSP endpoints may be blocked.
  final bool enableTlsRevocationCheck;

  /// Proxy resolution configuration.
  final FluentProxyConfiguration proxy;

  /// Policy for automatic Windows Integrated Authentication (NTLM/Negotiate).
  final FluentAutoLogonPolicy autoLogonPolicy;

  /// Timeout for DNS name resolution. [Duration.zero] means infinite.
  final Duration resolveTimeout;

  /// Timeout for establishing a TCP/QUIC connection. [Duration.zero] means
  /// infinite.
  final Duration connectTimeout;

  /// Timeout for sending a request or upload chunk. [Duration.zero] means
  /// infinite.
  final Duration sendTimeout;

  /// Timeout for receiving response headers or body chunks. [Duration.zero]
  /// means infinite.
  final Duration receiveTimeout;

  /// Maximum concurrent connections per origin server
  /// (`WINHTTP_OPTION_MAX_CONNS_PER_SERVER`). When `null`, Windows' default
  /// limit is used.
  final int? maxConnectionsPerServer;

  /// Buffer size in bytes used for each asynchronous `WinHttpReadData` pull.
  ///
  /// Clamped natively between 4 KiB and 4 MiB. Defaults to 256 KiB for high
  /// throughput on broadband and low syscall overhead.
  final int readBufferSize;

  /// Creates a custom [FluentConfiguration] for WinHTTP and Schannel.
  const FluentConfiguration({
    this.userAgent = 'Dart/fluent_http',
    this.enableHttp2 = true,
    this.enableHttp3 = true,
    this.enableAutomaticDecompression = true,
    this.enableCookies = false,
    this.enableTlsRevocationCheck = false,
    this.proxy = const FluentProxyConfiguration.automatic(),
    this.autoLogonPolicy = FluentAutoLogonPolicy.onlyIfBypassProxy,
    this.resolveTimeout = const Duration(seconds: 15),
    this.connectTimeout = const Duration(seconds: 15),
    this.sendTimeout = const Duration(seconds: 30),
    this.receiveTimeout = const Duration(seconds: 30),
    this.maxConnectionsPerServer,
    this.readBufferSize = 256 * 1024,
  }) : assert(
         maxConnectionsPerServer == null || maxConnectionsPerServer > 0,
         'maxConnectionsPerServer must be positive when provided',
       ),
       assert(readBufferSize > 0, 'readBufferSize must be positive');

  /// Standard configuration with HTTP/2 + HTTP/3 (auto-downgrading on Win10),
  /// automatic Windows proxy/PAC/WPAD resolution, and automatic response
  /// decompression.
  const FluentConfiguration.defaultConfiguration() : this();

  /// TCP-only HTTP/2 configuration with HTTP/3 (QUIC) disabled.
  ///
  /// Ideal as an automatic failover tier on networks or mobile hotspots that
  /// throttle or drop UDP/443 traffic.
  const FluentConfiguration.http2Only({
    String userAgent = 'Dart/fluent_http',
    bool enableAutomaticDecompression = true,
    FluentProxyConfiguration proxy = const FluentProxyConfiguration.automatic(),
    Duration resolveTimeout = const Duration(seconds: 15),
    Duration connectTimeout = const Duration(seconds: 15),
    Duration sendTimeout = const Duration(seconds: 30),
    Duration receiveTimeout = const Duration(seconds: 30),
    int? maxConnectionsPerServer,
  }) : this(
         userAgent: userAgent,
         enableHttp2: true,
         enableHttp3: false,
         enableAutomaticDecompression: enableAutomaticDecompression,
         proxy: proxy,
         resolveTimeout: resolveTimeout,
         connectTimeout: connectTimeout,
         sendTimeout: sendTimeout,
         receiveTimeout: receiveTimeout,
         maxConnectionsPerServer: maxConnectionsPerServer,
       );

  /// Returns a copy of this configuration with the specified fields overridden.
  FluentConfiguration copyWith({
    String? userAgent,
    bool? enableHttp2,
    bool? enableHttp3,
    bool? enableAutomaticDecompression,
    bool? enableCookies,
    bool? enableTlsRevocationCheck,
    FluentProxyConfiguration? proxy,
    FluentAutoLogonPolicy? autoLogonPolicy,
    Duration? resolveTimeout,
    Duration? connectTimeout,
    Duration? sendTimeout,
    Duration? receiveTimeout,
    int? maxConnectionsPerServer,
    int? readBufferSize,
  }) {
    return FluentConfiguration(
      userAgent: userAgent ?? this.userAgent,
      enableHttp2: enableHttp2 ?? this.enableHttp2,
      enableHttp3: enableHttp3 ?? this.enableHttp3,
      enableAutomaticDecompression:
          enableAutomaticDecompression ?? this.enableAutomaticDecompression,
      enableCookies: enableCookies ?? this.enableCookies,
      enableTlsRevocationCheck:
          enableTlsRevocationCheck ?? this.enableTlsRevocationCheck,
      proxy: proxy ?? this.proxy,
      autoLogonPolicy: autoLogonPolicy ?? this.autoLogonPolicy,
      resolveTimeout: resolveTimeout ?? this.resolveTimeout,
      connectTimeout: connectTimeout ?? this.connectTimeout,
      sendTimeout: sendTimeout ?? this.sendTimeout,
      receiveTimeout: receiveTimeout ?? this.receiveTimeout,
      maxConnectionsPerServer:
          maxConnectionsPerServer ?? this.maxConnectionsPerServer,
      readBufferSize: readBufferSize ?? this.readBufferSize,
    );
  }

  @override
  String toString() =>
      'FluentConfiguration('
      'http2: $enableHttp2, '
      'http3: $enableHttp3, '
      'decompression: $enableAutomaticDecompression, '
      'proxy: $proxy, '
      'connectTimeout: ${connectTimeout.inMilliseconds}ms, '
      'receiveTimeout: ${receiveTimeout.inMilliseconds}ms)';
}
