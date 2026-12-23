// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'package:http/http.dart';

/// Common WinHTTP / Win32 error codes returned by the native Windows stack.
///
/// Reference: Microsoft WinHTTP Error Messages (`winhttp.h`).
abstract final class WinHttpErrorCode {
  static const int outOfHandles = 12001;
  static const int timeout = 12002;
  static const int internalError = 12004;
  static const int invalidUrl = 12005;
  static const int unrecognizedScheme = 12006;
  static const int nameNotResolved = 12007;
  static const int invalidOption = 12009;
  static const int optionNotSettable = 12011;
  static const int shutdown = 12012;
  static const int loginFailure = 12015;
  static const int operationCancelled = 12017;
  static const int incorrectHandleType = 12018;
  static const int incorrectHandleState = 12019;
  static const int cannotConnect = 12029;
  static const int connectionError = 12030;
  static const int resendRequest = 12032;
  static const int secureCertDateInvalid = 12037;
  static const int secureCertCnInvalid = 12038;
  static const int secureInvalidCa = 12045;
  static const int secureCertRevFailed = 12057;
  static const int secureChannelError = 12157;
  static const int secureInvalidCert = 12169;
  static const int secureCertRevoked = 12170;
  static const int secureFailure = 12175;
  static const int clientAuthCertNeeded = 12044;
  static const int cannotCallBeforeOpen = 12100;
  static const int cannotCallBeforeSend = 12101;
  static const int cannotCallAfterSend = 12102;
  static const int cannotCallAfterOpen = 12103;
  static const int headerNotFound = 12150;
  static const int invalidServerResponse = 12152;
  static const int invalidHeader = 12153;
  static const int invalidQueryRequest = 12154;
  static const int headerAlreadyExists = 12155;
  static const int redirectFailed = 12156;
  static const int autoProxyServiceError = 12178;
  static const int unableToDownloadScript = 12167;
  static const int badAutoProxyScript = 12166;
  static const int chunkedEncodingHeaderSizeOverflow = 12183;
  static const int responseDrainOverflow = 12184;
  static const int clientCertNoPrivateKey = 12185;
  static const int clientCertNoAccessPrivateKey = 12186;
  static const int clientAuthCertNeededProxy = 12187;
  static const int secureFailureProxy = 12188;
  static const int protocolError = 12189;
  static const int clientH2Downgrade = 12190;
  static const int clientH3Downgrade = 12191;
}

/// Base exception thrown for `fluent_http` WinHTTP transport errors.
class FluentHttpException extends ClientException {
  /// Raw Win32 / WinHTTP error code (e.g. `12029` for `ERROR_WINHTTP_CANNOT_CONNECT`).
  final int errorCode;

  /// Symbolic WinHTTP constant name when known.
  final String? errorName;

  /// Optional `WINHTTP_ASYNC_RESULT.dwResult` API identifier.
  final int asyncApiId;

  /// Whether retrying the request immediately on a fresh socket or lower
  /// protocol tier may succeed.
  final bool isImmediatelyRetryable;

  FluentHttpException(
    super.message,
    Uri super.uri, {
    required this.errorCode,
    this.errorName,
    this.asyncApiId = 0,
    this.isImmediatelyRetryable = false,
  });

  @override
  String toString() {
    final name = errorName != null ? ' ($errorName)' : '';
    return 'FluentHttpException: $message [code=$errorCode$name], uri=$uri';
  }
}

/// Network-level failure reported by WinHTTP (DNS, TCP/QUIC connect, socket
/// reset, proxy failure, or timeout).
class FluentNetworkException extends FluentHttpException {
  /// True when DNS host resolution failed (`ERROR_WINHTTP_NAME_NOT_RESOLVED`).
  bool get isNameResolutionError =>
      errorCode == WinHttpErrorCode.nameNotResolved;

  /// True when proxy / PAC / WPAD resolution failed.
  bool get isProxyError =>
      errorCode == WinHttpErrorCode.autoProxyServiceError ||
      errorCode == WinHttpErrorCode.unableToDownloadScript ||
      errorCode == WinHttpErrorCode.badAutoProxyScript;

  FluentNetworkException(
    super.message,
    super.uri, {
    required super.errorCode,
    super.errorName,
    super.asyncApiId,
    super.isImmediatelyRetryable = true,
  });

  @override
  String toString() {
    final name = errorName != null ? ' ($errorName)' : '';
    return 'FluentNetworkException: $message [code=$errorCode$name], uri=$uri';
  }
}

/// Timeout error reported by WinHTTP (`ERROR_WINHTTP_TIMEOUT`).
class FluentTimeoutException extends FluentNetworkException {
  FluentTimeoutException(
    super.message,
    super.uri, {
    super.errorCode = WinHttpErrorCode.timeout,
    super.errorName = 'ERROR_WINHTTP_TIMEOUT',
    super.asyncApiId,
  }) : super(isImmediatelyRetryable: true);

  @override
  String toString() =>
      'FluentTimeoutException: $message [code=$errorCode], uri=$uri';
}

/// TLS / Schannel certificate or handshake failure reported by WinHTTP.
class FluentTlsException extends FluentHttpException {
  FluentTlsException(
    super.message,
    super.uri, {
    required super.errorCode,
    super.errorName,
    super.asyncApiId,
  }) : super(isImmediatelyRetryable: false);

  @override
  String toString() {
    final name = errorName != null ? ' ($errorName)' : '';
    return 'FluentTlsException: $message [code=$errorCode$name], uri=$uri';
  }
}

/// HTTP/2 or HTTP/3 (QUIC) protocol-level failure reported by WinHTTP.
class FluentProtocolException extends FluentHttpException {
  /// True when the error relates to HTTP/3 or QUIC downgrade/handshake.
  bool get isQuicError => errorCode == WinHttpErrorCode.clientH3Downgrade;

  /// True when the error relates to HTTP/2 framing/downgrade.
  bool get isHttp2Error =>
      errorCode == WinHttpErrorCode.clientH2Downgrade ||
      errorCode == WinHttpErrorCode.protocolError;

  FluentProtocolException(
    super.message,
    super.uri, {
    required super.errorCode,
    super.errorName,
    super.asyncApiId,
  }) : super(isImmediatelyRetryable: true);

  @override
  String toString() {
    final name = errorName != null ? ' ($errorName)' : '';
    return 'FluentProtocolException: $message [code=$errorCode$name], uri=$uri';
  }
}

/// Maps a Win32 / WinHTTP error code to a structured [FluentHttpException]
/// subclass (or [RequestAbortedException] when cancelled).
ClientException mapWinHttpError(
  int errorCode,
  Uri uri, {
  int asyncApiId = 0,
  bool wasAborted = false,
}) {
  if (wasAborted || errorCode == WinHttpErrorCode.operationCancelled) {
    return RequestAbortedException(uri);
  }

  final (name, description) = _describeWinHttpError(errorCode);

  switch (errorCode) {
    case WinHttpErrorCode.timeout:
      return FluentTimeoutException(
        description,
        uri,
        errorCode: errorCode,
        errorName: name,
        asyncApiId: asyncApiId,
      );

    case WinHttpErrorCode.nameNotResolved:
    case WinHttpErrorCode.cannotConnect:
    case WinHttpErrorCode.connectionError:
    case WinHttpErrorCode.resendRequest:
    case WinHttpErrorCode.autoProxyServiceError:
    case WinHttpErrorCode.unableToDownloadScript:
    case WinHttpErrorCode.badAutoProxyScript:
      return FluentNetworkException(
        description,
        uri,
        errorCode: errorCode,
        errorName: name,
        asyncApiId: asyncApiId,
        isImmediatelyRetryable: true,
      );

    case WinHttpErrorCode.secureFailure:
    case WinHttpErrorCode.secureChannelError:
    case WinHttpErrorCode.secureCertDateInvalid:
    case WinHttpErrorCode.secureCertCnInvalid:
    case WinHttpErrorCode.secureInvalidCa:
    case WinHttpErrorCode.secureInvalidCert:
    case WinHttpErrorCode.secureCertRevoked:
    case WinHttpErrorCode.secureCertRevFailed:
    case WinHttpErrorCode.secureFailureProxy:
      return FluentTlsException(
        description,
        uri,
        errorCode: errorCode,
        errorName: name,
        asyncApiId: asyncApiId,
      );

    case WinHttpErrorCode.protocolError:
    case WinHttpErrorCode.clientH2Downgrade:
    case WinHttpErrorCode.clientH3Downgrade:
      return FluentProtocolException(
        description,
        uri,
        errorCode: errorCode,
        errorName: name,
        asyncApiId: asyncApiId,
      );

    default:
      return FluentHttpException(
        description,
        uri,
        errorCode: errorCode,
        errorName: name,
        asyncApiId: asyncApiId,
        isImmediatelyRetryable:
            errorCode == WinHttpErrorCode.invalidServerResponse,
      );
  }
}

(String?, String) _describeWinHttpError(int code) => switch (code) {
  WinHttpErrorCode.outOfHandles => (
    'ERROR_WINHTTP_OUT_OF_HANDLES',
    'WinHTTP out of handles',
  ),
  WinHttpErrorCode.timeout => (
    'ERROR_WINHTTP_TIMEOUT',
    'The request timed out',
  ),
  WinHttpErrorCode.internalError => (
    'ERROR_WINHTTP_INTERNAL_ERROR',
    'WinHTTP internal error',
  ),
  WinHttpErrorCode.invalidUrl => ('ERROR_WINHTTP_INVALID_URL', 'Invalid URL'),
  WinHttpErrorCode.unrecognizedScheme => (
    'ERROR_WINHTTP_UNRECOGNIZED_SCHEME',
    'Unrecognized URL scheme',
  ),
  WinHttpErrorCode.nameNotResolved => (
    'ERROR_WINHTTP_NAME_NOT_RESOLVED',
    'The server name or address could not be resolved',
  ),
  WinHttpErrorCode.shutdown => (
    'ERROR_WINHTTP_SHUTDOWN',
    'WinHTTP session is shutting down',
  ),
  WinHttpErrorCode.loginFailure => (
    'ERROR_WINHTTP_LOGIN_FAILURE',
    'Authentication failed',
  ),
  WinHttpErrorCode.operationCancelled => (
    'ERROR_WINHTTP_OPERATION_CANCELLED',
    'The operation was cancelled',
  ),
  WinHttpErrorCode.cannotConnect => (
    'ERROR_WINHTTP_CANNOT_CONNECT',
    'Cannot connect to server',
  ),
  WinHttpErrorCode.connectionError => (
    'ERROR_WINHTTP_CONNECTION_ERROR',
    'The connection with the server was reset or terminated abnormally',
  ),
  WinHttpErrorCode.resendRequest => (
    'ERROR_WINHTTP_RESEND_REQUEST',
    'The request must be resent',
  ),
  WinHttpErrorCode.secureCertDateInvalid => (
    'ERROR_WINHTTP_SECURE_CERT_DATE_INVALID',
    'Server TLS certificate is expired or not yet valid',
  ),
  WinHttpErrorCode.secureCertCnInvalid => (
    'ERROR_WINHTTP_SECURE_CERT_CN_INVALID',
    'Server TLS certificate hostname mismatch',
  ),
  WinHttpErrorCode.secureInvalidCa => (
    'ERROR_WINHTTP_SECURE_INVALID_CA',
    'Server TLS certificate was issued by an untrusted certificate authority',
  ),
  WinHttpErrorCode.secureCertRevFailed => (
    'ERROR_WINHTTP_SECURE_CERT_REV_FAILED',
    'TLS certificate revocation check could not be completed',
  ),
  WinHttpErrorCode.secureChannelError => (
    'ERROR_WINHTTP_SECURE_CHANNEL_ERROR',
    'TLS secure channel error',
  ),
  WinHttpErrorCode.secureInvalidCert => (
    'ERROR_WINHTTP_SECURE_INVALID_CERT',
    'Server TLS certificate is invalid',
  ),
  WinHttpErrorCode.secureCertRevoked => (
    'ERROR_WINHTTP_SECURE_CERT_REVOKED',
    'Server TLS certificate has been revoked',
  ),
  WinHttpErrorCode.secureFailure => (
    'ERROR_WINHTTP_SECURE_FAILURE',
    'TLS certificate verification or handshake failed',
  ),
  WinHttpErrorCode.invalidServerResponse => (
    'ERROR_WINHTTP_INVALID_SERVER_RESPONSE',
    'The server returned an invalid or unrecognized HTTP response',
  ),
  WinHttpErrorCode.invalidHeader => (
    'ERROR_WINHTTP_INVALID_HEADER',
    'Invalid HTTP header',
  ),
  WinHttpErrorCode.autoProxyServiceError => (
    'ERROR_WINHTTP_AUTODETECTION_FAILED',
    'Automatic proxy detection failed',
  ),
  WinHttpErrorCode.unableToDownloadScript => (
    'ERROR_WINHTTP_UNABLE_TO_DOWNLOAD_SCRIPT',
    'Unable to download proxy auto-configuration (PAC) script',
  ),
  WinHttpErrorCode.badAutoProxyScript => (
    'ERROR_WINHTTP_BAD_AUTO_PROXY_SCRIPT',
    'Invalid proxy auto-configuration (PAC) script',
  ),
  WinHttpErrorCode.protocolError => (
    'ERROR_WINHTTP_PROTOCOL_ERROR',
    'HTTP/2 or HTTP/3 protocol error',
  ),
  WinHttpErrorCode.clientH2Downgrade => (
    'ERROR_WINHTTP_CLIENT_H2_DOWNGRADE',
    'Server requested HTTP/2 downgrade',
  ),
  WinHttpErrorCode.clientH3Downgrade => (
    'ERROR_WINHTTP_CLIENT_H3_DOWNGRADE',
    'HTTP/3 (QUIC) connection requires fallback',
  ),
  _ => (null, 'WinHTTP error ($code)'),
};
