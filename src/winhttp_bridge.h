// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

#ifndef WINHTTP_BRIDGE_H_
#define WINHTTP_BRIDGE_H_

#include <stdint.h>

#ifdef _WIN32
#define WINHTTP_BRIDGE_API __declspec(dllexport)
#else
#define WINHTTP_BRIDGE_API
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Proxy modes for winhttp_session_create.
enum WinHttpBridgeProxyMode {
  WINHTTP_BRIDGE_PROXY_AUTOMATIC = 0,
  WINHTTP_BRIDGE_PROXY_DIRECT = 1,
  WINHTTP_BRIDGE_PROXY_NAMED = 2,
};

// Auto-logon policies matching WINHTTP_AUTOLOGON_SECURITY_LEVEL_*.
enum WinHttpBridgeAutoLogon {
  WINHTTP_BRIDGE_AUTOLOGON_MEDIUM = 0,
  WINHTTP_BRIDGE_AUTOLOGON_LOW = 1,
  WINHTTP_BRIDGE_AUTOLOGON_HIGH = 2,
};

// Negotiated protocol identifiers reported on headers arrival.
enum WinHttpBridgeProtocol {
  WINHTTP_BRIDGE_PROTO_UNKNOWN = 0,
  WINHTTP_BRIDGE_PROTO_HTTP1_0 = 1,
  WINHTTP_BRIDGE_PROTO_HTTP1_1 = 2,
  WINHTTP_BRIDGE_PROTO_HTTP2 = 3,
  WINHTTP_BRIDGE_PROTO_HTTP3 = 4,
};

// Asynchronous event types emitted from WinHTTP callbacks to Dart.
enum WinHttpBridgeEventType {
  // HTTP request events:
  // arg1 = status_code, arg2 = protocol (WinHttpBridgeProtocol),
  // data = UTF-8 raw headers block (caller must free via winhttp_bridge_free),
  // data_len = byte length of headers.
  WINHTTP_BRIDGE_EVENT_HEADERS = 1,

  // Response body chunk ready:
  // arg1 = total_received_bytes_so_far, arg2 = 0,
  // data = heap buffer of chunk bytes (caller must free via winhttp_bridge_free),
  // data_len = byte length of chunk.
  WINHTTP_BRIDGE_EVENT_DATA = 2,

  // Response body completed cleanly (EOF):
  // arg1 = total_received_bytes, arg2 = 0, data = NULL, data_len = 0.
  WINHTTP_BRIDGE_EVENT_COMPLETE = 3,

  // Request ready for next upload chunk (streaming body):
  // arg1 = bytes_written_in_prev_chunk, arg2 = 0, data = NULL, data_len = 0.
  WINHTTP_BRIDGE_EVENT_READY_FOR_WRITE = 4,

  // Request failed with Win32 / WinHTTP error:
  // arg1 = win32_error_code, arg2 = async_api_id (API_* from WINHTTP_ASYNC_RESULT),
  // data = NULL, data_len = 0.
  WINHTTP_BRIDGE_EVENT_ERROR = 5,

  // Request handle has completely closed (HANDLE_CLOSING). No further events
  // will ever be emitted for this request_id.
  WINHTTP_BRIDGE_EVENT_REQUEST_CLOSED = 6,

  // Session has completely closed and all child handles are closed. Safe to
  // close the Dart NativeCallable.listener after receiving this event.
  WINHTTP_BRIDGE_EVENT_SESSION_CLOSED = 7,

  // WebSocket events:
  // Upgrade succeeded: arg1 = 0, arg2 = 0,
  // data = UTF-8 negotiated subprotocol (or NULL), data_len = byte length.
  WINHTTP_BRIDGE_EVENT_WS_OPENED = 20,

  // WebSocket message fragment/complete frame received:
  // arg1 = buffer_type (0=utf8_msg, 1=utf8_frag, 2=bin_msg, 3=bin_frag),
  // arg2 = 0, data = payload bytes (caller frees), data_len = byte length.
  WINHTTP_BRIDGE_EVENT_WS_DATA = 21,

  // WebSocket remote close frame received:
  // arg1 = close_status_code, arg2 = 0,
  // data = UTF-8 close reason (or NULL, caller frees), data_len = byte length.
  WINHTTP_BRIDGE_EVENT_WS_CLOSE_RECEIVED = 22,

  // WebSocket send completed:
  // arg1 = send_id, arg2 = win32_error (0 on success).
  WINHTTP_BRIDGE_EVENT_WS_SEND_COMPLETE = 23,

  // WebSocket error:
  // arg1 = win32_error_code, arg2 = async_api_id.
  WINHTTP_BRIDGE_EVENT_WS_ERROR = 24,

  // WebSocket handle closed cleanly (HANDLE_CLOSING).
  WINHTTP_BRIDGE_EVENT_WS_CLOSED = 25,
};

// Callback signature invoked via Dart NativeCallable.listener from WinHTTP
// threadpool threads.
typedef void (*WinHttpBridgeCallback)(
    int64_t session_tag,
    int64_t request_id,
    int32_t event_type,
    int64_t arg1,
    int64_t arg2,
    uint8_t* data,
    int32_t data_len);

typedef struct WinHttpSessionConfig {
  const char* user_agent;           // UTF-8, nullable
  int32_t proxy_mode;               // WinHttpBridgeProxyMode
  const char* proxy_name;           // UTF-8, nullable (used for NAMED)
  const char* proxy_bypass;         // UTF-8, nullable (used for NAMED)
  int32_t enable_http2;             // 0 or 1
  int32_t enable_http3;             // 0 or 1
  int32_t enable_decompression;     // 0 or 1
  int32_t enable_cookies;           // 0 or 1
  int32_t enable_tls_revocation;    // 0 or 1
  int32_t auto_logon_policy;        // WinHttpBridgeAutoLogon
  int32_t resolve_timeout_ms;       // >= 0 (0 = infinite)
  int32_t connect_timeout_ms;       // >= 0
  int32_t send_timeout_ms;          // >= 0
  int32_t receive_timeout_ms;       // >= 0
  int32_t max_connections_per_host; // <= 0 uses OS default
  int32_t read_buffer_size;         // bytes per WinHttpReadData (e.g. 262144)
} WinHttpSessionConfig;

// Creates an async WinHTTP session. Returns opaque handle (> 0) or 0 on failure.
// On failure, *out_error receives GetLastError().
// *out_protocol_flags receives negotiated session flags (bit 0 = H2, bit 1 = H3).
WINHTTP_BRIDGE_API int64_t winhttp_session_create(
    const WinHttpSessionConfig* config,
    int64_t session_tag,
    WinHttpBridgeCallback callback,
    int32_t* out_protocol_flags,
    uint32_t* out_error);

// Marks the session closed. If cancel_active != 0, cancels any active requests.
// Once all child handles finish closing, emits WINHTTP_BRIDGE_EVENT_SESSION_CLOSED.
WINHTTP_BRIDGE_API void winhttp_session_close(
    int64_t session_handle,
    int32_t cancel_active);

// Starts an async HTTP request. Returns 0 on success or Win32 error code on
// immediate failure (in which case no callbacks are emitted for request_id).
//
// headers_utf8: CRLF-separated header lines ("Name: Value\r\n..."), nullable.
// body_mode:
//   0 = buffered body (initial_body / initial_body_len sent directly, no streaming)
//   1 = streaming body with known Content-Length (total_body_length >= 0)
//   2 = streaming body with unknown length (HTTP/1.1 Transfer-Encoding: chunked)
// request_flags:
//   bit 0 (0x1) = disable_decompression (e.g. caller explicitly passed Accept-Encoding)
//   bit 1 (0x2) = is_head_request
WINHTTP_BRIDGE_API uint32_t winhttp_request_start(
    int64_t session_handle,
    int64_t request_id,
    const char* method_utf8,
    const char* host_utf8,
    uint16_t port,
    int32_t is_https,
    const char* path_and_query_utf8,
    const char* headers_utf8,
    int32_t body_mode,
    int64_t total_body_length,
    const uint8_t* initial_body,
    int32_t initial_body_len,
    int32_t request_flags);

// Writes the next chunk for a streaming request body (body_mode 1 or 2).
// Returns 0 on async start or Win32 error code on immediate failure.
WINHTTP_BRIDGE_API uint32_t winhttp_request_write_chunk(
    int64_t session_handle,
    int64_t request_id,
    const uint8_t* data,
    int32_t len);

// Finishes a streaming request body (writing final chunk if chunked) and begins
// receiving the HTTP response. Returns 0 on success or Win32 error code.
WINHTTP_BRIDGE_API uint32_t winhttp_request_finish_body(
    int64_t session_handle,
    int64_t request_id);

// Pulls the next response body chunk (backpressure-driven).
// Returns 0 on async start or Win32 error code.
WINHTTP_BRIDGE_API uint32_t winhttp_request_read_next(
    int64_t session_handle,
    int64_t request_id);

// Aborts/cancels an in-flight HTTP request immediately. Safe to call at any time
// (idempotent).
WINHTTP_BRIDGE_API void winhttp_request_cancel(
    int64_t session_handle,
    int64_t request_id);

// Connects a native WinHTTP WebSocket asynchronously.
// Returns 0 on async start or Win32 error code on immediate failure.
WINHTTP_BRIDGE_API uint32_t winhttp_ws_connect(
    int64_t session_handle,
    int64_t ws_id,
    const char* host_utf8,
    uint16_t port,
    int32_t is_wss,
    const char* path_and_query_utf8,
    const char* headers_utf8);

// Sends a WebSocket message asynchronously.
// is_binary: 0 = UTF-8 text message, 1 = binary message.
// Returns 0 on async start or Win32 error code.
WINHTTP_BRIDGE_API uint32_t winhttp_ws_send(
    int64_t session_handle,
    int64_t ws_id,
    int64_t send_id,
    int32_t is_binary,
    const uint8_t* data,
    int32_t len);

// Pulls the next WebSocket frame asynchronously (backpressure-driven).
WINHTTP_BRIDGE_API uint32_t winhttp_ws_receive_next(
    int64_t session_handle,
    int64_t ws_id);

// Initiates a graceful WebSocket close handshake asynchronously.
WINHTTP_BRIDGE_API uint32_t winhttp_ws_close(
    int64_t session_handle,
    int64_t ws_id,
    uint16_t status_code,
    const char* reason_utf8,
    int32_t reason_len);

// Immediately aborts and closes a WebSocket handle.
WINHTTP_BRIDGE_API void winhttp_ws_abort(
    int64_t session_handle,
    int64_t ws_id);

// Frees a heap buffer passed via WinHttpBridgeCallback.
WINHTTP_BRIDGE_API void winhttp_bridge_free(uint8_t* ptr);

#ifdef __cplusplus
}
#endif

#endif  // WINHTTP_BRIDGE_H_
