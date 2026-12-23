// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io' show ZLibDecoder;
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:ffi/ffi.dart';
import 'package:http/http.dart';
import 'package:http_profile/http_profile.dart';

import 'fluent_configuration.dart';
import 'fluent_exception.dart';
import 'fluent_session.dart';
import 'native_winhttp_bindings.dart';

final _digitRegex = RegExp(r'^\d+$');

/// Headers stripped on cross-origin redirects per RFC 9110 Section 15.4.
const _sensitiveRedirectHeaders = <String>{
  'authorization',
  'cookie',
  'cookie2',
  'host',
  'proxy-authorization',
};

/// Request body headers stripped when a redirect changes method to GET and
/// drops the request payload (RFC 9110 Section 15.4).
const _requestBodyHeaders = <String>{
  'content-encoding',
  'content-language',
  'content-length',
  'content-location',
  'content-type',
};

/// An HTTP response returned by [FluentClient], carrying the final URL after
/// redirects and the protocol negotiated by WinHTTP.
class FluentStreamedResponse extends StreamedResponse
    implements BaseResponseWithUrl {
  @override
  final Uri url;

  /// The HTTP protocol negotiated with the server (`http/1.1`, `h2`, `h3`).
  final FluentProtocol protocol;

  /// Standard ALPN protocol identifier string (for example `'h3'`, `'h2'`,
  /// `'http/1.1'`).
  String get negotiatedProtocol => protocol.alpnName;

  final int Function() _receivedByteCountReader;

  /// Number of response body bytes received from WinHTTP so far.
  int get receivedByteCount => _receivedByteCountReader();

  FluentStreamedResponse._(
    super.stream,
    super.statusCode, {
    required this.url,
    required this.protocol,
    required int Function() receivedByteCountReader,
    super.contentLength,
    super.request,
    super.headers,
    super.isRedirect,
    super.reasonPhrase,
  }) : _receivedByteCountReader = receivedByteCountReader;
}

/// A native Windows `package:http` [Client] backed by WinHTTP and Schannel.
///
/// Supports HTTP/1.1, HTTP/2 (Windows 10+), HTTP/3 over QUIC (Windows 11
/// 22H2+), automatic Windows proxy/PAC/WPAD resolution, native Schannel TLS,
/// automatic gzip/deflate decompression, streaming uploads/downloads with
/// backpressure, [Abortable] request cancellation, and Flutter DevTools
/// network profiling (`http_profile`).
///
/// ```dart
/// import 'package:fluent_http/fluent_http.dart';
///
/// Future<void> main() async {
///   final client = FluentClient.defaultConfiguration();
///   try {
///     final response = await client.get(Uri.https('example.com', '/'));
///     print('Status: ${response.statusCode}');
///   } finally {
///     client.close();
///   }
/// }
/// ```
class FluentClient extends BaseClient {
  final FluentSessionManager _session;

  FluentClient._(this._session);

  /// Creates a [FluentClient] using [FluentConfiguration.defaultConfiguration].
  factory FluentClient.defaultConfiguration() => FluentClient.fromConfiguration(
    const FluentConfiguration.defaultConfiguration(),
  );

  /// Creates a [FluentClient] with the given [configuration].
  factory FluentClient.fromConfiguration(FluentConfiguration configuration) {
    final session = FluentSessionManager(configuration);
    return FluentClient._(session);
  }

  /// Active configuration used by this client.
  FluentConfiguration get configuration => _session.configuration;

  /// Whether HTTP/2 was successfully enabled on the underlying WinHTTP session.
  bool get isHttp2Supported => _session.isHttp2Supported;

  /// Whether HTTP/3 (QUIC) was successfully enabled on the underlying WinHTTP
  /// session (requires Windows 11 22H2 or newer).
  bool get isHttp3Supported => _session.isHttp3Supported;

  /// Whether [close] has been called on this client.
  bool get isClosed => _session.isClosed;

  /// Closes this client and releases native WinHTTP handles.
  ///
  /// When [force] is `false` (default), active in-flight requests finish
  /// draining before the underlying WinHTTP session is closed. When [force] is
  /// `true`, active requests are cancelled immediately.
  ///
  /// Calling [close] multiple times is safe and idempotent.
  @override
  void close({bool force = false}) {
    _session.close(cancelActive: force);
  }

  HttpClientRequestProfile? _createProfile(BaseRequest request) =>
      HttpClientRequestProfile.profile(
        requestStartTime: DateTime.now(),
        requestMethod: request.method,
        requestUri: request.url.toString(),
      );

  @override
  Future<FluentStreamedResponse> send(BaseRequest request) async {
    if (_session.isClosed) {
      throw ClientException(
        'HTTP request failed. Client is already closed.',
        request.url,
      );
    }

    final initialUrl = request.url;
    _validateUrl(initialUrl);
    _validateHeaders(request.headers, initialUrl);

    // Track Abortable cancellation before doing any I/O.
    final abortCtrl = _AbortController();
    if (request case Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.whenComplete(abortCtrl.trigger));
      // Yield a single microtask so an already-completed abortTrigger is
      // observed before opening any socket or hitting the origin server.
      await Future<void>.microtask(() {});
      if (abortCtrl.isAborted) {
        throw RequestAbortedException(initialUrl);
      }
    }

    final rawStream = request.finalize();
    if (abortCtrl.isAborted) {
      throw RequestAbortedException(initialUrl);
    }

    final profile = _createProfile(request);
    profile?.connectionInfo = {
      'package': 'package:fluent_http',
      'client': 'FluentClient',
      'configuration': configuration.toString(),
      'http2Enabled': isHttp2Supported,
      'http3Enabled': isHttp3Supported,
    };
    profile?.requestData
      ?..contentLength = request.contentLength
      ..followRedirects = request.followRedirects
      ..headersCommaValues = request.headers
      ..maxRedirects = request.maxRedirects;

    // Classify body handling:
    // - Request: already in-memory bytes (fast buffered send + supports 307/308 redirects).
    // - Streamed / Multipart with known or unknown length: peek first non-empty
    //   chunk so empty GET/HEAD bodies never trigger streaming upload.
    Uint8List? bufferedBody;
    Stream<List<int>>? streamingBody;
    int? streamTotalLength;

    if (request is Request) {
      bufferedBody = request.bodyBytes;
      if (bufferedBody.isNotEmpty) {
        profile?.requestData.bodySink.add(bufferedBody);
      }
    } else if (request.contentLength == 0) {
      // Explicitly zero-length body: drain quickly and send bodyless.
      await rawStream.drain<void>();
      bufferedBody = Uint8List(0);
    } else {
      final (hasData, restStream) = await _peekHasData(rawStream);
      if (abortCtrl.isAborted) {
        unawaited(restStream.drain<void>().catchError((_) {}));
        unawaited(profile?.requestData.closeWithError('Request aborted'));
        throw RequestAbortedException(initialUrl);
      }
      if (!hasData) {
        bufferedBody = Uint8List(0);
      } else {
        streamingBody = restStream;
        streamTotalLength = request.contentLength;
      }
    }

    var currentUrl = initialUrl;
    var currentMethod = request.method;
    var currentHeaders = Map<String, String>.of(request.headers);
    var currentBufferedBody = bufferedBody;
    var currentStreamingBody = streamingBody;
    var currentStreamTotalLength = streamTotalLength;
    var numRedirects = 0;
    var resendAttempts = 0;
    final maxRedirects = request.followRedirects ? request.maxRedirects : 0;

    while (true) {
      if (abortCtrl.isAborted) {
        unawaited(profile?.requestData.closeWithError('Request aborted'));
        throw RequestAbortedException(initialUrl);
      }

      final _SingleAttemptResult attempt;
      try {
        attempt = await _executeSingleRequest(
          request: request,
          url: currentUrl,
          method: currentMethod,
          headers: currentHeaders,
          bufferedBody: currentBufferedBody,
          streamingBody: currentStreamingBody,
          streamTotalLength: currentStreamTotalLength,
          abortCtrl: abortCtrl,
          profile: profile,
        );
      } on FluentNetworkException catch (e) {
        // WinHTTP signals ERROR_WINHTTP_RESEND_REQUEST (12032) after proxy
        // auth challenges (NTLM/Negotiate) or stale HTTP/2 GOAWAY resets.
        if (e.errorCode == WinHttpErrorCode.resendRequest &&
            currentStreamingBody == null &&
            resendAttempts < 2 &&
            !abortCtrl.isAborted &&
            !_session.isClosed) {
          resendAttempts++;
          continue;
        }
        rethrow;
      }

      final isRedirectStatus = _isRedirectStatus(attempt.statusCode);
      final locationHeader = attempt.headers['location'];

      if (isRedirectStatus && locationHeader != null) {
        if (!request.followRedirects) {
          unawaited(profile?.requestData.close());
          profile?.responseData
            ?..contentLength = attempt.contentLength
            ..headersCommaValues = attempt.headers
            ..isRedirect = true
            ..reasonPhrase = attempt.reasonPhrase
            ..startTime = DateTime.now()
            ..statusCode = attempt.statusCode;
          return FluentStreamedResponse._(
            attempt.stream,
            attempt.statusCode,
            url: currentUrl,
            protocol: attempt.protocol,
            receivedByteCountReader: attempt.receivedByteCountReader,
            contentLength: attempt.contentLength,
            request: request,
            headers: attempt.headers,
            isRedirect: true,
            reasonPhrase: attempt.reasonPhrase,
          );
        }

        // Cancel & discard the redirect response body immediately.
        attempt.abortForRedirect();

        numRedirects++;
        if (numRedirects > maxRedirects) {
          final err = ClientException('Redirect limit exceeded', initialUrl);
          unawaited(profile?.requestData.closeWithError(err.toString()));
          throw err;
        }

        final Uri nextUrl;
        try {
          nextUrl = currentUrl.resolveUri(Uri.parse(locationHeader.trim()));
        } on FormatException catch (e) {
          final err = ClientException(
            'Invalid redirect Location header [$locationHeader]: ${e.message}',
            initialUrl,
          );
          unawaited(profile?.requestData.closeWithError(err.toString()));
          throw err;
        }
        _validateUrl(nextUrl, errorUri: initialUrl);

        final previousUrl = currentUrl;
        final upperMethod = currentMethod.toUpperCase();
        var dropBody = false;
        if (attempt.statusCode == 303 &&
            upperMethod != 'GET' &&
            upperMethod != 'HEAD') {
          currentMethod = 'GET';
          dropBody = true;
        } else if ((attempt.statusCode == 301 || attempt.statusCode == 302) &&
            upperMethod == 'POST') {
          currentMethod = 'GET';
          dropBody = true;
        }

        if (dropBody) {
          currentBufferedBody = Uint8List(0);
          currentStreamingBody = null;
          currentStreamTotalLength = null;
          currentHeaders.removeWhere(
            (k, _) => _requestBodyHeaders.contains(k.toLowerCase()),
          );
        } else if (currentStreamingBody != null) {
          // A streamed upload cannot be replayed on 307/308 after consumption.
          final err = ClientException(
            'Cannot follow ${attempt.statusCode} redirect for streamed request body',
            initialUrl,
          );
          unawaited(profile?.requestData.closeWithError(err.toString()));
          throw err;
        }

        if (!_isSameOrigin(previousUrl, nextUrl)) {
          currentHeaders.removeWhere(
            (k, _) => _sensitiveRedirectHeaders.contains(k.toLowerCase()),
          );
        }

        profile?.responseData.addRedirect(
          HttpProfileRedirectData(
            statusCode: attempt.statusCode,
            method: currentMethod,
            location: nextUrl.toString(),
          ),
        );

        currentUrl = nextUrl;
        continue;
      }

      // Final response (not a followed redirect).
      final hasExplicitAcceptEncoding = currentHeaders.keys.any(
        (k) => k.toLowerCase() == 'accept-encoding',
      );
      var finalStream = attempt.stream;
      var finalHeaders = attempt.headers;
      var finalContentLength = attempt.contentLength;
      if (configuration.enableAutomaticDecompression &&
          !hasExplicitAcceptEncoding &&
          finalHeaders['content-encoding']?.trim().toLowerCase() == 'deflate') {
        finalStream = _decodeDeflateStream(finalStream);
        finalHeaders = Map<String, String>.of(finalHeaders)
          ..remove('content-encoding')
          ..remove('content-length');
        finalContentLength = null;
      }

      unawaited(profile?.requestData.close());
      profile?.responseData
        ?..contentLength = finalContentLength
        ..headersCommaValues = finalHeaders
        ..isRedirect = false
        ..reasonPhrase = attempt.reasonPhrase
        ..startTime = DateTime.now()
        ..statusCode = attempt.statusCode;

      return FluentStreamedResponse._(
        finalStream,
        attempt.statusCode,
        url: currentUrl,
        protocol: attempt.protocol,
        receivedByteCountReader: attempt.receivedByteCountReader,
        contentLength: finalContentLength,
        request: request,
        headers: finalHeaders,
        isRedirect: false,
        reasonPhrase: attempt.reasonPhrase,
      );
    }
  }

  Future<_SingleAttemptResult> _executeSingleRequest({
    required BaseRequest request,
    required Uri url,
    required String method,
    required Map<String, String> headers,
    required Uint8List? bufferedBody,
    required Stream<List<int>>? streamingBody,
    required int? streamTotalLength,
    required _AbortController abortCtrl,
    required HttpClientRequestProfile? profile,
  }) async {
    final opId = _session.allocateOperationId();
    final headersCompleter = Completer<_SingleAttemptResult>();
    final closedCompleter = Completer<void>();

    var done = false;
    var bodyDone = false;
    var receivedBytes = 0;
    var readPending = false;
    var streamListening = false;
    var streamPaused = false;
    var abortedLocally = false;
    var responseStatusCode = 0;
    int? expectedContentLength;
    final isHead = method.toUpperCase() == 'HEAD';

    Completer<void>? writeReadyCompleter;

    late final StreamController<Uint8List> bodyController;

    void requestNextRead() {
      if (done || bodyDone || readPending || !streamListening || streamPaused) {
        return;
      }
      readPending = true;
      final rc = winHttpRequestReadNext(_session.sessionHandle, opId);
      if (rc != 0) {
        readPending = false;
        final err = mapWinHttpError(rc, url, wasAborted: abortedLocally);
        if (!bodyDone) {
          bodyDone = true;
          done = true;
          bodyController.addError(err);
          unawaited(bodyController.close());
          unawaited(profile?.responseData.closeWithError(err.toString()));
        }
      }
    }

    bodyController = StreamController<Uint8List>(
      onListen: () {
        streamListening = true;
        streamPaused = false;
        requestNextRead();
      },
      onPause: () {
        streamPaused = true;
      },
      onResume: () {
        streamPaused = false;
        requestNextRead();
      },
      onCancel: () async {
        if (!done && !bodyDone) {
          done = true;
          bodyDone = true;
          abortedLocally = true;
          winHttpRequestCancel(_session.sessionHandle, opId);
          unawaited(profile?.responseData.close());
        }
        await closedCompleter.future;
      },
    );

    void failRequest(Object error) {
      if (done) return;
      done = true;
      bodyDone = true;
      if (writeReadyCompleter != null && !writeReadyCompleter!.isCompleted) {
        writeReadyCompleter!.completeError(error);
      }
      if (!headersCompleter.isCompleted) {
        headersCompleter.completeError(error);
        unawaited(bodyController.close());
        unawaited(profile?.requestData.closeWithError(error.toString()));
      } else {
        bodyController.addError(error);
        unawaited(bodyController.close());
        unawaited(profile?.responseData.closeWithError(error.toString()));
      }
    }

    void onAbort() {
      if (done) return;
      abortedLocally = true;
      winHttpRequestCancel(_session.sessionHandle, opId);
      failRequest(RequestAbortedException(request.url));
    }

    abortCtrl.setHandler(onAbort);

    _session.registerHandler(opId, (eventType, arg1, arg2, data) {
      switch (eventType) {
        case kWinHttpEventReadyForWrite:
          final waiter = writeReadyCompleter;
          writeReadyCompleter = null;
          if (waiter != null && !waiter.isCompleted) {
            waiter.complete();
          }
          break;

        case kWinHttpEventHeaders:
          if (done || headersCompleter.isCompleted) return;
          final rawHeadersStr = data == null
              ? ''
              : utf8.decode(data, allowMalformed: true);
          final parsed = _parseRawResponseHeaders(rawHeadersStr, arg1, url);
          if (parsed.error != null) {
            winHttpRequestCancel(_session.sessionHandle, opId);
            failRequest(parsed.error!);
            return;
          }
          responseStatusCode = arg1;
          expectedContentLength = parsed.contentLength;
          headersCompleter.complete(
            _SingleAttemptResult(
              statusCode: arg1,
              reasonPhrase: parsed.reasonPhrase,
              headers: parsed.headers,
              contentLength: parsed.contentLength,
              protocol: protocolFromBridgeCode(arg2),
              stream: bodyController.stream,
              receivedByteCountReader: () => receivedBytes,
              abortForRedirect: () {
                if (!done) {
                  done = true;
                  bodyDone = true;
                  abortedLocally = true;
                  abortCtrl.clearHandler(onAbort);
                  winHttpRequestCancel(_session.sessionHandle, opId);
                  unawaited(bodyController.close());
                }
              },
            ),
          );
          break;

        case kWinHttpEventData:
          readPending = false;
          if (done || bodyDone) return;
          receivedBytes = arg1;
          if (data != null && data.isNotEmpty) {
            bodyController.add(data);
            profile?.responseData.bodySink.add(data);
          }
          requestNextRead();
          break;

        case kWinHttpEventComplete:
          readPending = false;
          receivedBytes = arg1;
          if (!bodyDone) {
            abortCtrl.clearHandler(onAbort);
            final hasNoBodyStatus =
                responseStatusCode == 204 ||
                responseStatusCode == 304 ||
                (responseStatusCode >= 100 && responseStatusCode < 200);
            if (!isHead &&
                !hasNoBodyStatus &&
                expectedContentLength != null &&
                receivedBytes < expectedContentLength!) {
              failRequest(
                ClientException(
                  'Connection closed before full body was received '
                  '(expected $expectedContentLength bytes, got $receivedBytes).',
                  request.url,
                ),
              );
              return;
            }
            done = true;
            bodyDone = true;
            unawaited(bodyController.close());
            unawaited(profile?.responseData.close());
          }
          break;

        case kWinHttpEventError:
          readPending = false;
          abortCtrl.clearHandler(onAbort);
          final err = mapWinHttpError(
            arg1,
            request.url,
            asyncApiId: arg2,
            wasAborted: abortedLocally || abortCtrl.isAborted,
          );
          failRequest(err);
          break;

        case kWinHttpEventRequestClosed:
          abortCtrl.clearHandler(onAbort);
          if (!closedCompleter.isCompleted) {
            closedCompleter.complete();
          }
          if (!done) {
            final err = mapWinHttpError(
              WinHttpErrorCode.operationCancelled,
              request.url,
              wasAborted: abortedLocally || abortCtrl.isAborted,
            );
            failRequest(err);
          }
          break;
      }
    });

    final hasExplicitAcceptEncoding = headers.keys.any(
      (k) => k.toLowerCase() == 'accept-encoding',
    );
    var reqFlags = 0;
    if (hasExplicitAcceptEncoding) {
      reqFlags |= kWinHttpReqFlagDisableDecompression;
    }
    if (isHead) {
      reqFlags |= kWinHttpReqFlagIsHead;
    }

    final isStreaming = streamingBody != null;
    final int bodyMode;
    final int totalBodyLen;
    if (!isStreaming) {
      bodyMode = kWinHttpBodyBuffered;
      totalBodyLen = bufferedBody?.length ?? 0;
    } else if (streamTotalLength != null && streamTotalLength >= 0) {
      bodyMode = kWinHttpBodyStreamKnownLength;
      totalBodyLen = streamTotalLength;
    } else {
      bodyMode = kWinHttpBodyStreamChunked;
      totalBodyLen = -1;
    }

    final effectiveHeaders = _formatRequestHeaders(headers);
    final pathAndQuery = _buildPathAndQuery(url);
    final isHttps = url.scheme.toLowerCase() == 'https';
    final port = url.hasPort ? url.port : (isHttps ? 443 : 80);

    // Prepare write-ready completer before invoking native start for streaming.
    if (isStreaming) {
      writeReadyCompleter = Completer<void>();
    }

    final startErr = using((arena) {
      final methodPtr = method.toNativeUtf8(allocator: arena).cast<Char>();
      final hostPtr = url.host.toNativeUtf8(allocator: arena).cast<Char>();
      final pathPtr = pathAndQuery.toNativeUtf8(allocator: arena).cast<Char>();
      final headersPtr = effectiveHeaders.isNotEmpty
          ? effectiveHeaders.toNativeUtf8(allocator: arena).cast<Char>()
          : nullptr;

      Pointer<Uint8> bodyPtr = nullptr;
      var bodyLen = 0;
      if (!isStreaming && bufferedBody != null && bufferedBody.isNotEmpty) {
        bodyLen = bufferedBody.length;
        bodyPtr = arena<Uint8>(bodyLen);
        bodyPtr.asTypedList(bodyLen).setAll(0, bufferedBody);
      }

      return winHttpRequestStart(
        _session.sessionHandle,
        opId,
        methodPtr,
        hostPtr,
        port,
        isHttps ? 1 : 0,
        pathPtr,
        headersPtr,
        bodyMode,
        totalBodyLen,
        bodyPtr,
        bodyLen,
        reqFlags,
      );
    });

    if (startErr != 0) {
      _session.unregisterHandler(opId);
      abortCtrl.clearHandler(onAbort);
      unawaited(bodyController.close());
      final err = mapWinHttpError(
        startErr,
        request.url,
        wasAborted: abortedLocally || abortCtrl.isAborted,
      );
      unawaited(profile?.requestData.closeWithError(err.toString()));
      throw err;
    }

    // Pump streaming request upload chunks with native backpressure.
    if (isStreaming) {
      unawaited(() async {
        try {
          await writeReadyCompleter!.future;
          final queue = StreamQueue(streamingBody);
          try {
            while (!done && await queue.hasNext) {
              final rawChunk = await queue.next;
              if (done) break;
              if (rawChunk.isEmpty) continue;
              final chunkBytes = rawChunk is Uint8List
                  ? rawChunk
                  : Uint8List.fromList(rawChunk);
              profile?.requestData.bodySink.add(chunkBytes);

              final nextWriteWait = Completer<void>();
              writeReadyCompleter = nextWriteWait;
              final writeErr = using((arena) {
                final ptr = arena<Uint8>(chunkBytes.length);
                ptr.asTypedList(chunkBytes.length).setAll(0, chunkBytes);
                return winHttpRequestWriteChunk(
                  _session.sessionHandle,
                  opId,
                  ptr,
                  chunkBytes.length,
                );
              });
              if (writeErr != 0) {
                if (!nextWriteWait.isCompleted) {
                  nextWriteWait.completeError(
                    mapWinHttpError(writeErr, request.url),
                  );
                }
                failRequest(mapWinHttpError(writeErr, request.url));
                return;
              }
              await nextWriteWait.future;
            }
          } finally {
            unawaited(queue.cancel(immediate: true)?.catchError((_) {}));
          }

          if (!done) {
            final finErr = winHttpRequestFinishBody(
              _session.sessionHandle,
              opId,
            );
            if (finErr != 0) {
              failRequest(mapWinHttpError(finErr, request.url));
            }
          }
        } catch (e) {
          if (!done) {
            winHttpRequestCancel(_session.sessionHandle, opId);
            failRequest(
              e is ClientException
                  ? e
                  : ClientException(
                      'Request body stream error: $e',
                      request.url,
                    ),
            );
          }
        }
      }());
    }

    return headersCompleter.future;
  }

  static Stream<Uint8List> _decodeDeflateStream(
    Stream<Uint8List> source,
  ) async* {
    // Support both RFC 1950 zlib-wrapped deflate (RFC 9110 standard) and
    // raw RFC 1951 deflate streams sent by legacy servers.
    final queue = StreamQueue<Uint8List>(source);
    var transferred = false;
    try {
      while (await queue.hasNext && (await queue.peek).isEmpty) {
        await queue.next;
      }
      if (!await queue.hasNext) return;
      final first = await queue.peek;
      final isZlibHeader =
          first.length >= 2 &&
          (first[0] & 0x0F) == 8 &&
          (((first[0] << 8) | first[1]) % 31 == 0);
      final decoder = ZLibDecoder(raw: !isZlibHeader);
      transferred = true;
      await for (final chunk in decoder.bind(queue.rest)) {
        yield chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
      }
    } finally {
      if (!transferred) {
        unawaited(queue.cancel(immediate: true)?.catchError((_) {}));
      }
    }
  }

  static Future<(bool, Stream<List<int>>)> _peekHasData(
    Stream<List<int>> stream,
  ) async {
    final queue = StreamQueue(stream);
    while (await queue.hasNext && (await queue.peek).isEmpty) {
      await queue.next;
    }
    return (await queue.hasNext, queue.rest);
  }

  static void _validateUrl(Uri url, {Uri? errorUri}) {
    final scheme = url.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw ClientException(
        'Unsupported URL scheme "${url.scheme}" (expected http or https).',
        errorUri ?? url,
      );
    }
    if (url.host.isEmpty) {
      throw ClientException('URL host cannot be empty.', errorUri ?? url);
    }
  }

  static void _validateHeaders(Map<String, String> headers, Uri uri) {
    for (final entry in headers.entries) {
      if (entry.key.trim().isEmpty || entry.key.contains(':')) {
        throw ClientException('Invalid HTTP header name "${entry.key}".', uri);
      }
      if (entry.key.contains('\r') || entry.key.contains('\n')) {
        throw ClientException('Invalid header name containing CR/LF.', uri);
      }
      if (entry.value.contains('\r') || entry.value.contains('\n')) {
        throw ClientException(
          'Invalid header value for "${entry.key}" containing CR/LF.',
          uri,
        );
      }
    }
  }

  static String _formatRequestHeaders(Map<String, String> headers) {
    if (headers.isEmpty) return '';
    final buf = StringBuffer();
    headers.forEach((key, value) {
      buf
        ..write(key)
        ..write(': ')
        ..write(value)
        ..write('\r\n');
    });
    return buf.toString();
  }

  static String _buildPathAndQuery(Uri url) {
    final path = url.path.isEmpty ? '/' : url.path;
    return url.hasQuery ? '$path?${url.query}' : path;
  }

  static bool _isRedirectStatus(int code) =>
      code == 301 || code == 302 || code == 303 || code == 307 || code == 308;

  static bool _isSameOrigin(Uri from, Uri to) {
    final fromScheme = from.scheme.toLowerCase();
    final toScheme = to.scheme.toLowerCase();
    final fromPort = from.hasPort
        ? from.port
        : (fromScheme == 'https' ? 443 : 80);
    final toPort = to.hasPort ? to.port : (toScheme == 'https' ? 443 : 80);
    return fromScheme == toScheme &&
        from.host.toLowerCase() == to.host.toLowerCase() &&
        fromPort == toPort;
  }

  static _ParsedHeaders _parseRawResponseHeaders(
    String raw,
    int statusCode,
    Uri uri,
  ) {
    final lines = raw.split('\r\n');
    String? reasonPhrase;
    if (lines.isNotEmpty) {
      final statusLine = lines.first.trim();
      final firstSpace = statusLine.indexOf(' ');
      if (firstSpace > 0) {
        final afterVersion = statusLine.substring(firstSpace + 1).trimLeft();
        final secondSpace = afterVersion.indexOf(' ');
        if (secondSpace > 0) {
          final phrase = afterVersion.substring(secondSpace + 1).trim();
          if (phrase.isNotEmpty) {
            reasonPhrase = phrase;
          }
        }
      }
    }
    reasonPhrase ??= _defaultReasonPhrase(statusCode);

    final headers = <String, String>{};
    for (var i = 1; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) continue;
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final name = line.substring(0, colon).trim().toLowerCase();
      final value = _normalizeHeaderLws(line.substring(colon + 1).trim());
      if (name.isEmpty) continue;
      final existing = headers[name];
      if (existing == null) {
        headers[name] = value;
      } else {
        headers[name] = '$existing, $value';
      }
    }

    int? contentLength;
    final rawCl = headers['content-length'];
    if (rawCl != null) {
      final parsedCl = int.tryParse(rawCl);
      if (!_digitRegex.hasMatch(rawCl) || parsedCl == null) {
        return _ParsedHeaders(
          headers: headers,
          reasonPhrase: reasonPhrase,
          contentLength: null,
          error: ClientException(
            'Invalid content-length header [$rawCl].',
            uri,
          ),
        );
      }
      contentLength = parsedCl;
    }

    return _ParsedHeaders(
      headers: headers,
      reasonPhrase: reasonPhrase,
      contentLength: contentLength,
    );
  }

  /// Collapses unfolded obs-fold linear whitespace (tabs/multiple spaces
  /// outside double-quoted strings) to a single space per RFC 7230 §3.2.4.
  static String _normalizeHeaderLws(String value) {
    if (!value.contains('\t') && !value.contains('  ')) return value;
    final out = StringBuffer();
    var inQuotes = false;
    var escaped = false;
    var pendingSpace = false;
    for (var i = 0; i < value.length; i++) {
      final ch = value.codeUnitAt(i);
      if (inQuotes) {
        out.writeCharCode(ch);
        if (escaped) {
          escaped = false;
        } else if (ch == 0x5C) {
          escaped = true;
        } else if (ch == 0x22) {
          inQuotes = false;
        }
        continue;
      }
      if (ch == 0x20 || ch == 0x09) {
        pendingSpace = true;
        continue;
      }
      if (pendingSpace) {
        out.writeCharCode(0x20);
        pendingSpace = false;
      }
      if (ch == 0x22) {
        inQuotes = true;
      }
      out.writeCharCode(ch);
    }
    return out.toString();
  }

  static String? _defaultReasonPhrase(int statusCode) => switch (statusCode) {
    100 => 'Continue',
    101 => 'Switching Protocols',
    200 => 'OK',
    201 => 'Created',
    202 => 'Accepted',
    203 => 'Non-Authoritative Information',
    204 => 'No Content',
    205 => 'Reset Content',
    206 => 'Partial Content',
    300 => 'Multiple Choices',
    301 => 'Moved Permanently',
    302 => 'Found',
    303 => 'See Other',
    304 => 'Not Modified',
    305 => 'Use Proxy',
    307 => 'Temporary Redirect',
    308 => 'Permanent Redirect',
    400 => 'Bad Request',
    401 => 'Unauthorized',
    402 => 'Payment Required',
    403 => 'Forbidden',
    404 => 'Not Found',
    405 => 'Method Not Allowed',
    406 => 'Not Acceptable',
    407 => 'Proxy Authentication Required',
    408 => 'Request Time-out',
    409 => 'Conflict',
    410 => 'Gone',
    411 => 'Length Required',
    412 => 'Precondition Failed',
    413 => 'Request Entity Too Large',
    414 => 'Request-URI Too Long',
    415 => 'Unsupported Media Type',
    416 => 'Requested range not satisfiable',
    417 => 'Expectation Failed',
    429 => 'Too Many Requests',
    500 => 'Internal Server Error',
    501 => 'Not Implemented',
    502 => 'Bad Gateway',
    503 => 'Service Unavailable',
    504 => 'Gateway Time-out',
    505 => 'HTTP Version not supported',
    _ => null,
  };
}

final class _ParsedHeaders {
  final Map<String, String> headers;
  final String? reasonPhrase;
  final int? contentLength;
  final ClientException? error;

  const _ParsedHeaders({
    required this.headers,
    required this.reasonPhrase,
    required this.contentLength,
    this.error,
  });
}

final class _SingleAttemptResult {
  final int statusCode;
  final String? reasonPhrase;
  final Map<String, String> headers;
  final int? contentLength;
  final FluentProtocol protocol;
  final Stream<Uint8List> stream;
  final int Function() receivedByteCountReader;
  final void Function() abortForRedirect;

  const _SingleAttemptResult({
    required this.statusCode,
    required this.reasonPhrase,
    required this.headers,
    required this.contentLength,
    required this.protocol,
    required this.stream,
    required this.receivedByteCountReader,
    required this.abortForRedirect,
  });
}

final class _AbortController {
  bool _isAborted = false;
  void Function()? _handler;

  bool get isAborted => _isAborted;

  void setHandler(void Function() handler) {
    if (_isAborted) {
      handler();
    } else {
      _handler = handler;
    }
  }

  void clearHandler(void Function() handler) {
    if (identical(_handler, handler)) {
      _handler = null;
    }
  }

  void trigger() {
    if (_isAborted) return;
    _isAborted = true;
    final h = _handler;
    _handler = null;
    h?.call();
  }
}
