// Copyright (c) 2026, CHERRY SOFTWARES LLC.
// Licensed under the MIT License. See LICENSE file for details.

#include "winhttp_bridge.h"

#include <windows.h>
#include <winhttp.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

// Compatibility definitions for older Windows SDKs.
#ifndef WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL
#define WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL 133
#endif
#ifndef WINHTTP_OPTION_HTTP_PROTOCOL_USED
#define WINHTTP_OPTION_HTTP_PROTOCOL_USED 134
#endif
#ifndef WINHTTP_PROTOCOL_FLAG_HTTP2
#define WINHTTP_PROTOCOL_FLAG_HTTP2 0x1
#endif
#ifndef WINHTTP_PROTOCOL_FLAG_HTTP3
#define WINHTTP_PROTOCOL_FLAG_HTTP3 0x2
#endif
#ifndef WINHTTP_OPTION_DECOMPRESSION
#define WINHTTP_OPTION_DECOMPRESSION 118
#endif
#ifndef WINHTTP_DECOMPRESSION_FLAG_GZIP
#define WINHTTP_DECOMPRESSION_FLAG_GZIP 0x00000001
#endif
#ifndef WINHTTP_DECOMPRESSION_FLAG_DEFLATE
#define WINHTTP_DECOMPRESSION_FLAG_DEFLATE 0x00000002
#endif
#ifndef WINHTTP_DECOMPRESSION_FLAG_ALL
#define WINHTTP_DECOMPRESSION_FLAG_ALL \
  (WINHTTP_DECOMPRESSION_FLAG_GZIP | WINHTTP_DECOMPRESSION_FLAG_DEFLATE)
#endif
#ifndef WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY
#define WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY 4
#endif
#ifndef WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET
#define WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET 114
#endif

namespace {

constexpr size_t kMaxCachedConnections = 64;
constexpr int32_t kDefaultReadBufferSize = 256 * 1024;
constexpr int32_t kMinReadBufferSize = 4 * 1024;
constexpr int32_t kMaxReadBufferSize = 4 * 1024 * 1024;
constexpr int32_t kWsReceiveBufferSize = 64 * 1024;

std::wstring Utf8ToWide(const char* utf8) {
  if (utf8 == nullptr || utf8[0] == '\0') return L"";
  const int wlen = ::MultiByteToWideChar(CP_UTF8, 0, utf8, -1, nullptr, 0);
  if (wlen <= 1) return L"";
  std::wstring out(static_cast<size_t>(wlen - 1), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8, -1, out.data(), wlen);
  return out;
}

std::string WideToUtf8(const wchar_t* wide, size_t wlen) {
  if (wide == nullptr || wlen == 0) return "";
  const int len = ::WideCharToMultiByte(
      CP_UTF8, 0, wide, static_cast<int>(wlen), nullptr, 0, nullptr, nullptr);
  if (len <= 0) return "";
  std::string out(static_cast<size_t>(len), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide, static_cast<int>(wlen), out.data(),
                        len, nullptr, nullptr);
  return out;
}

uint8_t* AllocCopyBytes(const void* src, size_t len) {
  if (src == nullptr || len == 0) return nullptr;
  auto* buf = static_cast<uint8_t*>(std::malloc(len));
  if (buf == nullptr) return nullptr;
  std::memcpy(buf, src, len);
  return buf;
}

uint8_t* AllocCopyString(const std::string& s, int32_t* out_len) {
  if (s.empty()) {
    if (out_len) *out_len = 0;
    return nullptr;
  }
  if (out_len) *out_len = static_cast<int32_t>(s.size());
  return AllocCopyBytes(s.data(), s.size());
}

struct WinHttpSession;
struct WinHttpRequestCtx;
struct WinHttpWsCtx;

// Ref-counted wrapper for a cached HINTERNET connection handle.
// Keeping a shared_ptr per active request ensures LRU eviction never closes
// hConnect while a child request is still active.
struct WinHttpConnEntry {
  HINTERNET h_connect = nullptr;
  std::shared_ptr<WinHttpSession> session;

  ~WinHttpConnEntry() {
    if (h_connect != nullptr) {
      ::WinHttpCloseHandle(h_connect);
      h_connect = nullptr;
    }
  }
};

struct WinHttpSession : public std::enable_shared_from_this<WinHttpSession> {
  int64_t handle_id = 0;
  int64_t session_tag = 0;
  WinHttpBridgeCallback callback = nullptr;
  HINTERNET h_session = nullptr;

  bool enable_decompression = true;
  bool enable_cookies = false;
  bool enable_tls_revocation = false;
  DWORD auto_logon_policy = WINHTTP_AUTOLOGON_SECURITY_LEVEL_MEDIUM;
  int32_t read_buffer_size = kDefaultReadBufferSize;
  DWORD protocol_flags = 0;

  std::mutex mu;
  bool closed = false;
  bool session_closed_emitted = false;
  int64_t active_ops = 0;

  // LRU cache of (host:port) -> WinHttpConnEntry for HTTP/2 & HTTP/3 reuse.
  std::list<std::string> conn_lru;
  std::unordered_map<
      std::string,
      std::pair<std::shared_ptr<WinHttpConnEntry>,
                std::list<std::string>::iterator>>
      conn_cache;

  // Active requests & WebSockets indexed by Dart-provided IDs.
  std::unordered_map<int64_t, std::shared_ptr<WinHttpRequestCtx>> requests;
  std::unordered_map<int64_t, std::shared_ptr<WinHttpWsCtx>> websockets;

  ~WinHttpSession() {
    if (h_session != nullptr) {
      ::WinHttpCloseHandle(h_session);
      h_session = nullptr;
    }
  }

  void Emit(int64_t req_id,
            int32_t event_type,
            int64_t arg1,
            int64_t arg2,
            uint8_t* data,
            int32_t data_len) {
    if (callback != nullptr) {
      callback(session_tag, req_id, event_type, arg1, arg2, data, data_len);
    } else if (data != nullptr) {
      std::free(data);
    }
  }

  std::shared_ptr<WinHttpConnEntry> GetOrCreateConnection(
      const std::string& host_utf8,
      uint16_t port,
      uint32_t* out_error) {
    std::string key = host_utf8;
    std::transform(key.begin(), key.end(), key.begin(), [](unsigned char c) {
      return static_cast<char>(c >= 'A' && c <= 'Z' ? c + 32 : c);
    });
    key.push_back(':');
    key += std::to_string(port);

    {
      std::lock_guard<std::mutex> lock(mu);
      if (closed || h_session == nullptr) {
        if (out_error) *out_error = ERROR_WINHTTP_OPERATION_CANCELLED;
        return nullptr;
      }
      auto it = conn_cache.find(key);
      if (it != conn_cache.end()) {
        conn_lru.splice(conn_lru.begin(), conn_lru, it->second.second);
        return it->second.first;
      }
    }

    std::string connect_host = host_utf8;
    if (connect_host.find(':') != std::string::npos &&
        (connect_host.empty() || connect_host.front() != '[')) {
      connect_host = "[" + connect_host + "]";
    }
    const std::wstring host_w = Utf8ToWide(connect_host.c_str());
    HINTERNET h_conn = ::WinHttpConnect(
        h_session, host_w.c_str(), static_cast<INTERNET_PORT>(port), 0);
    if (h_conn == nullptr) {
      if (out_error) *out_error = ::GetLastError();
      return nullptr;
    }

    auto entry = std::make_shared<WinHttpConnEntry>();
    entry->h_connect = h_conn;
    entry->session = shared_from_this();

    std::shared_ptr<WinHttpConnEntry> evicted;
    {
      std::lock_guard<std::mutex> lock(mu);
      if (closed) {
        // Session closed while connecting; entry destructor closes h_conn.
        if (out_error) *out_error = ERROR_WINHTTP_OPERATION_CANCELLED;
        return nullptr;
      }
      auto existing = conn_cache.find(key);
      if (existing != conn_cache.end()) {
        // Another thread beat us; use existing and let our entry destroy outside lock.
        conn_lru.splice(conn_lru.begin(), conn_lru, existing->second.second);
        evicted = std::move(entry);
        entry = existing->second.first;
      } else {
        conn_lru.push_front(key);
        conn_cache[key] = {entry, conn_lru.begin()};
        if (conn_cache.size() > kMaxCachedConnections) {
          const std::string oldest = conn_lru.back();
          conn_lru.pop_back();
          auto old_it = conn_cache.find(oldest);
          if (old_it != conn_cache.end()) {
            evicted = std::move(old_it->second.first);
            conn_cache.erase(old_it);
          }
        }
      }
    }
    // evicted (if any) releases outside mutex.
    return entry;
  }

  void OnOpFinished();
};

// Global session registry mapping int64 handle -> shared_ptr<WinHttpSession>.
std::mutex g_sessions_mu;
std::unordered_map<int64_t, std::shared_ptr<WinHttpSession>> g_sessions;
std::atomic<int64_t> g_next_session_id{1};

std::shared_ptr<WinHttpSession> LookupSession(int64_t handle) {
  std::lock_guard<std::mutex> lock(g_sessions_mu);
  auto it = g_sessions.find(handle);
  return it == g_sessions.end() ? nullptr : it->second;
}

void UnregisterSession(int64_t handle) {
  std::lock_guard<std::mutex> lock(g_sessions_mu);
  g_sessions.erase(handle);
}

void WinHttpSession::OnOpFinished() {
  bool should_finalize = false;
  std::vector<std::shared_ptr<WinHttpConnEntry>> conns_to_drop;
  HINTERNET session_to_close = nullptr;

  {
    std::lock_guard<std::mutex> lock(mu);
    if (active_ops > 0) {
      active_ops--;
    }
    if (closed && active_ops == 0 && !session_closed_emitted) {
      session_closed_emitted = true;
      should_finalize = true;
      conns_to_drop.reserve(conn_cache.size());
      for (auto& kv : conn_cache) {
        conns_to_drop.push_back(std::move(kv.second.first));
      }
      conn_cache.clear();
      conn_lru.clear();
      session_to_close = h_session;
      h_session = nullptr;
    }
  }

  if (should_finalize) {
    // Close cached connections BEFORE closing hSession.
    conns_to_drop.clear();
    if (session_to_close != nullptr) {
      ::WinHttpCloseHandle(session_to_close);
    }
    UnregisterSession(handle_id);
    Emit(0, WINHTTP_BRIDGE_EVENT_SESSION_CLOSED, 0, 0, nullptr, 0);
  }
}

// ============================================================================
// HTTP Request Context
// ============================================================================

struct WinHttpRequestCtx {
  std::shared_ptr<WinHttpSession> session;
  std::shared_ptr<WinHttpConnEntry> conn;
  int64_t request_id = 0;

  // Heap-held self reference while WinHTTP owns the callback context.
  // Cleared strictly inside WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING.
  std::shared_ptr<WinHttpRequestCtx> callback_pin;

  std::mutex mu;
  HINTERNET h_request = nullptr;
  bool cancelled = false;
  bool close_initiated = false;
  bool finished = false;
  bool headers_received = false;
  bool is_head = false;
  int32_t body_mode = 0;  // 0=buffered, 1=stream known, 2=stream chunked
  bool final_chunk_sent = false;
  bool read_in_flight = false;
  bool write_in_flight = false;
  int64_t total_received_bytes = 0;

  std::vector<uint8_t> initial_body;
  std::vector<uint8_t> write_buf;
  std::vector<uint8_t> read_buf;

  void InitiateClose() {
    HINTERNET to_close = nullptr;
    {
      std::lock_guard<std::mutex> lock(mu);
      if (close_initiated) return;
      close_initiated = true;
      to_close = h_request;
      h_request = nullptr;
    }
    if (to_close != nullptr) {
      ::WinHttpCloseHandle(to_close);
    }
  }

  void Cancel() {
    HINTERNET to_close = nullptr;
    {
      std::lock_guard<std::mutex> lock(mu);
      cancelled = true;
      if (!close_initiated) {
        close_initiated = true;
        to_close = h_request;
        h_request = nullptr;
      }
    }
    if (to_close != nullptr) {
      ::WinHttpCloseHandle(to_close);
    }
  }

  void FailAndClose(uint32_t win32_err, int64_t api_id) {
    bool emit_err = false;
    {
      std::lock_guard<std::mutex> lock(mu);
      if (!finished && !cancelled) {
        finished = true;
        emit_err = true;
      }
    }
    if (emit_err) {
      session->Emit(request_id, WINHTTP_BRIDGE_EVENT_ERROR,
                    static_cast<int64_t>(win32_err), api_id, nullptr, 0);
    }
    InitiateClose();
  }
};

int32_t DetectNegotiatedProtocol(HINTERNET h_request) {
  DWORD proto = 0;
  DWORD proto_size = sizeof(proto);
  if (::WinHttpQueryOption(h_request, WINHTTP_OPTION_HTTP_PROTOCOL_USED,
                           &proto, &proto_size)) {
    if ((proto & WINHTTP_PROTOCOL_FLAG_HTTP3) != 0) {
      return WINHTTP_BRIDGE_PROTO_HTTP3;
    }
    if ((proto & WINHTTP_PROTOCOL_FLAG_HTTP2) != 0) {
      return WINHTTP_BRIDGE_PROTO_HTTP2;
    }
  }

  wchar_t ver[32] = {};
  DWORD ver_size = sizeof(ver);
  if (::WinHttpQueryHeaders(h_request, WINHTTP_QUERY_VERSION,
                            WINHTTP_HEADER_NAME_BY_INDEX, ver, &ver_size,
                            WINHTTP_NO_HEADER_INDEX)) {
    if (::wcsstr(ver, L"1.0") != nullptr) {
      return WINHTTP_BRIDGE_PROTO_HTTP1_0;
    }
    if (::wcsstr(ver, L"1.1") != nullptr) {
      return WINHTTP_BRIDGE_PROTO_HTTP1_1;
    }
    if (::wcsstr(ver, L"2") != nullptr) {
      return WINHTTP_BRIDGE_PROTO_HTTP2;
    }
    if (::wcsstr(ver, L"3") != nullptr) {
      return WINHTTP_BRIDGE_PROTO_HTTP3;
    }
  }
  return WINHTTP_BRIDGE_PROTO_HTTP1_1;
}

void CALLBACK HttpRequestCallback(HINTERNET h_internet,
                                  DWORD_PTR dw_context,
                                  DWORD dw_status,
                                  LPVOID lpv_status_info,
                                  DWORD dw_status_info_len) {
  if (dw_context == 0) return;
  auto* raw_ctx = reinterpret_cast<WinHttpRequestCtx*>(dw_context);
  auto ctx = raw_ctx->callback_pin;
  if (!ctx) return;

  switch (dw_status) {
    case WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: {
      int32_t mode = 0;
      HINTERNET h_req = nullptr;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->initial_body.clear();
        ctx->initial_body.shrink_to_fit();
        if (ctx->cancelled || ctx->h_request == nullptr) return;
        mode = ctx->body_mode;
        h_req = ctx->h_request;
      }
      if (mode == 0) {
        if (!::WinHttpReceiveResponse(h_req, nullptr)) {
          ctx->FailAndClose(::GetLastError(), 0);
        }
      } else {
        ctx->session->Emit(ctx->request_id,
                           WINHTTP_BRIDGE_EVENT_READY_FOR_WRITE, 0, 0, nullptr,
                           0);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE: {
      DWORD written = 0;
      if (lpv_status_info != nullptr && dw_status_info_len >= sizeof(DWORD)) {
        written = *reinterpret_cast<DWORD*>(lpv_status_info);
      }
      bool is_final_chunk = false;
      HINTERNET h_req = nullptr;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->write_in_flight = false;
        if (ctx->cancelled || ctx->h_request == nullptr) return;
        is_final_chunk = ctx->final_chunk_sent;
        h_req = ctx->h_request;
      }
      if (is_final_chunk) {
        if (!::WinHttpReceiveResponse(h_req, nullptr)) {
          ctx->FailAndClose(::GetLastError(), 0);
        }
      } else {
        ctx->session->Emit(ctx->request_id,
                           WINHTTP_BRIDGE_EVENT_READY_FOR_WRITE,
                           static_cast<int64_t>(written), 0, nullptr, 0);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE: {
      HINTERNET h_req = nullptr;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (ctx->cancelled || ctx->h_request == nullptr) return;
        ctx->headers_received = true;
        h_req = ctx->h_request;
      }

      DWORD status_code = 0;
      DWORD status_size = sizeof(status_code);
      if (!::WinHttpQueryHeaders(
              h_req, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
              WINHTTP_HEADER_NAME_BY_INDEX, &status_code, &status_size,
              WINHTTP_NO_HEADER_INDEX)) {
        ctx->FailAndClose(::GetLastError(), 0);
        return;
      }

      const int32_t protocol = DetectNegotiatedProtocol(h_req);

      DWORD raw_bytes = 0;
      ::WinHttpQueryHeaders(h_req, WINHTTP_QUERY_RAW_HEADERS_CRLF,
                            WINHTTP_HEADER_NAME_BY_INDEX,
                            WINHTTP_NO_OUTPUT_BUFFER, &raw_bytes,
                            WINHTTP_NO_HEADER_INDEX);
      std::string headers_utf8;
      if (::GetLastError() == ERROR_INSUFFICIENT_BUFFER && raw_bytes > 0) {
        std::vector<wchar_t> wbuf(raw_bytes / sizeof(wchar_t) + 1, L'\0');
        if (::WinHttpQueryHeaders(h_req, WINHTTP_QUERY_RAW_HEADERS_CRLF,
                                  WINHTTP_HEADER_NAME_BY_INDEX, wbuf.data(),
                                  &raw_bytes, WINHTTP_NO_HEADER_INDEX)) {
          const size_t wchar_count = raw_bytes / sizeof(wchar_t);
          headers_utf8 = WideToUtf8(wbuf.data(), wchar_count);
        }
      }

      int32_t out_len = 0;
      uint8_t* heap_headers = AllocCopyString(headers_utf8, &out_len);
      ctx->session->Emit(ctx->request_id, WINHTTP_BRIDGE_EVENT_HEADERS,
                         static_cast<int64_t>(status_code),
                         static_cast<int64_t>(protocol), heap_headers, out_len);
      break;
    }

    case WINHTTP_CALLBACK_STATUS_DATA_AVAILABLE: {
      DWORD avail = 0;
      if (lpv_status_info != nullptr && dw_status_info_len >= sizeof(DWORD)) {
        avail = *reinterpret_cast<DWORD*>(lpv_status_info);
      }
      HINTERNET h_req = nullptr;
      uint8_t* buf_ptr = nullptr;
      DWORD to_read = 0;
      int64_t total_received = 0;
      bool emit_complete = false;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (ctx->cancelled || ctx->finished || ctx->h_request == nullptr) {
          ctx->read_in_flight = false;
          return;
        }
        if (avail == 0) {
          ctx->read_in_flight = false;
          ctx->finished = true;
          total_received = ctx->total_received_bytes;
          emit_complete = true;
        } else {
          h_req = ctx->h_request;
          buf_ptr = ctx->read_buf.data();
          to_read =
              std::min<DWORD>(avail, static_cast<DWORD>(ctx->read_buf.size()));
        }
      }

      if (emit_complete) {
        ctx->session->Emit(ctx->request_id, WINHTTP_BRIDGE_EVENT_COMPLETE,
                           total_received, 0, nullptr, 0);
        ctx->InitiateClose();
        return;
      }

      if (!::WinHttpReadData(h_req, buf_ptr, to_read, nullptr)) {
        const DWORD err = ::GetLastError();
        {
          std::lock_guard<std::mutex> lock(ctx->mu);
          ctx->read_in_flight = false;
        }
        ctx->FailAndClose(err, 0);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_READ_COMPLETE: {
      const DWORD bytes_read = dw_status_info_len;
      uint8_t* chunk_copy = nullptr;
      int64_t total_received = 0;
      bool should_emit_data = false;
      bool should_emit_complete = false;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->read_in_flight = false;
        if (ctx->cancelled || ctx->finished) return;
        if (bytes_read > 0 && lpv_status_info != nullptr) {
          chunk_copy = AllocCopyBytes(lpv_status_info, bytes_read);
          ctx->total_received_bytes += static_cast<int64_t>(bytes_read);
          total_received = ctx->total_received_bytes;
          should_emit_data = true;
        } else {
          ctx->finished = true;
          total_received = ctx->total_received_bytes;
          should_emit_complete = true;
        }
      }

      if (should_emit_data) {
        if (chunk_copy == nullptr) {
          ctx->FailAndClose(ERROR_OUTOFMEMORY, 0);
          return;
        }
        ctx->session->Emit(ctx->request_id, WINHTTP_BRIDGE_EVENT_DATA,
                           total_received, 0, chunk_copy,
                           static_cast<int32_t>(bytes_read));
      } else if (should_emit_complete) {
        ctx->session->Emit(ctx->request_id, WINHTTP_BRIDGE_EVENT_COMPLETE,
                           total_received, 0, nullptr, 0);
        ctx->InitiateClose();
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_REQUEST_ERROR: {
      uint32_t err_code = ERROR_WINHTTP_INTERNAL_ERROR;
      int64_t api_id = 0;
      if (lpv_status_info != nullptr &&
          dw_status_info_len >= sizeof(WINHTTP_ASYNC_RESULT)) {
        const auto* res =
            reinterpret_cast<const WINHTTP_ASYNC_RESULT*>(lpv_status_info);
        err_code = static_cast<uint32_t>(res->dwError);
        api_id = static_cast<int64_t>(res->dwResult);
      }
      ctx->FailAndClose(err_code, api_id);
      break;
    }

    case WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING: {
      auto session = ctx->session;
      const int64_t req_id = ctx->request_id;
      {
        std::lock_guard<std::mutex> lock(session->mu);
        session->requests.erase(req_id);
      }
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->h_request = nullptr;
        ctx->close_initiated = true;
      }
      session->Emit(req_id, WINHTTP_BRIDGE_EVENT_REQUEST_CLOSED, 0, 0, nullptr,
                    0);
      // Release WinHTTP's self-pin AFTER emitting closed and BEFORE finishing
      // session op count (local |ctx| keeps it alive through end of function).
      ctx->callback_pin.reset();
      ctx->conn.reset();
      session->OnOpFinished();
      break;
    }

    default:
      break;
  }
}

// ============================================================================
// WebSocket Context
// ============================================================================

struct WinHttpWsCtx {
  std::shared_ptr<WinHttpSession> session;
  std::shared_ptr<WinHttpConnEntry> conn;
  int64_t ws_id = 0;

  std::shared_ptr<WinHttpWsCtx> callback_pin;

  std::mutex mu;
  HINTERNET h_request = nullptr;  // pre-upgrade HTTP request handle
  HINTERNET h_ws = nullptr;       // upgraded WebSocket handle
  int pending_handle_closes = 0;  // exact count of open WinHTTP handles with this dw_context
  bool upgraded = false;
  bool cancelled = false;
  bool close_initiated = false;
  bool recv_in_flight = false;
  bool send_in_flight = false;
  bool local_shutdown_requested = false;
  bool shutdown_complete = false;
  bool peer_close_received = false;
  int64_t pending_send_id = 0;

  std::vector<uint8_t> send_buf;
  std::vector<uint8_t> recv_buf;
  std::vector<char> close_reason_buf;

  void CloseAllHandles() {
    HINTERNET req = nullptr;
    HINTERNET ws = nullptr;
    {
      std::lock_guard<std::mutex> lock(mu);
      cancelled = true;
      if (close_initiated) return;
      close_initiated = true;
      req = h_request;
      h_request = nullptr;
      ws = h_ws;
      h_ws = nullptr;
    }
    if (req != nullptr) {
      ::WinHttpCloseHandle(req);
    }
    if (ws != nullptr) {
      ::WinHttpCloseHandle(ws);
    }
  }

  void FailAndClose(uint32_t err_code, int64_t api_id) {
    bool should_emit = false;
    {
      std::lock_guard<std::mutex> lock(mu);
      if (!cancelled) {
        should_emit = true;
      }
    }
    if (should_emit) {
      session->Emit(ws_id, WINHTTP_BRIDGE_EVENT_WS_ERROR,
                    static_cast<int64_t>(err_code), api_id, nullptr, 0);
    }
    CloseAllHandles();
  }
};

void CALLBACK WsCallback(HINTERNET h_internet,
                         DWORD_PTR dw_context,
                         DWORD dw_status,
                         LPVOID lpv_status_info,
                         DWORD dw_status_info_len) {
  if (dw_context == 0) return;
  auto* raw_ctx = reinterpret_cast<WinHttpWsCtx*>(dw_context);
  auto ctx = raw_ctx->callback_pin;
  if (!ctx) return;

  switch (dw_status) {
    case WINHTTP_CALLBACK_STATUS_SENDREQUEST_COMPLETE: {
      HINTERNET h_req = nullptr;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (ctx->cancelled || ctx->h_request == nullptr) return;
        h_req = ctx->h_request;
      }
      if (!::WinHttpReceiveResponse(h_req, nullptr)) {
        ctx->FailAndClose(::GetLastError(), 0);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_HEADERS_AVAILABLE: {
      HINTERNET h_req = nullptr;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (ctx->cancelled || ctx->h_request == nullptr) return;
        h_req = ctx->h_request;
      }

      DWORD status_code = 0;
      DWORD status_size = sizeof(status_code);
      if (!::WinHttpQueryHeaders(
              h_req, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
              WINHTTP_HEADER_NAME_BY_INDEX, &status_code, &status_size,
              WINHTTP_NO_HEADER_INDEX)) {
        ctx->FailAndClose(::GetLastError(), 0);
        return;
      }
      if (status_code != 101) {
        ctx->FailAndClose(ERROR_WINHTTP_INVALID_SERVER_RESPONSE, status_code);
        return;
      }

      // Query negotiated Sec-WebSocket-Protocol if present.
      std::string protocol_utf8;
      DWORD proto_bytes = 0;
      ::WinHttpQueryHeaders(h_req, WINHTTP_QUERY_CUSTOM,
                            L"Sec-WebSocket-Protocol",
                            WINHTTP_NO_OUTPUT_BUFFER, &proto_bytes,
                            WINHTTP_NO_HEADER_INDEX);
      if (::GetLastError() == ERROR_INSUFFICIENT_BUFFER && proto_bytes > 0) {
        std::vector<wchar_t> pbuf(proto_bytes / sizeof(wchar_t) + 1, L'\0');
        if (::WinHttpQueryHeaders(h_req, WINHTTP_QUERY_CUSTOM,
                                  L"Sec-WebSocket-Protocol", pbuf.data(),
                                  &proto_bytes, WINHTTP_NO_HEADER_INDEX)) {
          protocol_utf8 = WideToUtf8(pbuf.data(), proto_bytes / sizeof(wchar_t));
        }
      }

      HINTERNET h_ws = ::WinHttpWebSocketCompleteUpgrade(h_req, dw_context);
      if (h_ws == nullptr) {
        ctx->FailAndClose(::GetLastError(), 0);
        return;
      }

      HINTERNET req_to_close = nullptr;
      HINTERNET ws_to_close_if_cancelled = nullptr;
      bool was_cancelled = false;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->pending_handle_closes++;  // h_ws now also carries dw_context
        req_to_close = ctx->h_request;
        ctx->h_request = nullptr;
        if (ctx->cancelled) {
          was_cancelled = true;
          ws_to_close_if_cancelled = h_ws;
        } else {
          ctx->h_ws = h_ws;
          ctx->upgraded = true;
        }
      }

      if (req_to_close != nullptr) {
        ::WinHttpCloseHandle(req_to_close);
      }
      if (ws_to_close_if_cancelled != nullptr) {
        ::WinHttpCloseHandle(ws_to_close_if_cancelled);
      }
      if (was_cancelled) {
        return;
      }

      int32_t out_len = 0;
      uint8_t* proto_copy = AllocCopyString(protocol_utf8, &out_len);
      ctx->session->Emit(ctx->ws_id, WINHTTP_BRIDGE_EVENT_WS_OPENED, 0, 0,
                         proto_copy, out_len);
      break;
    }

    case WINHTTP_CALLBACK_STATUS_READ_COMPLETE: {
      if (lpv_status_info == nullptr ||
          dw_status_info_len < sizeof(WINHTTP_WEB_SOCKET_STATUS)) {
        return;
      }
      const auto* ws_status =
          reinterpret_cast<const WINHTTP_WEB_SOCKET_STATUS*>(lpv_status_info);
      const DWORD bytes = ws_status->dwBytesTransferred;
      const WINHTTP_WEB_SOCKET_BUFFER_TYPE buf_type = ws_status->eBufferType;

      HINTERNET h_ws = nullptr;
      uint8_t* payload = nullptr;
      bool was_local_shutdown = false;
      bool close_handles_now = false;
      bool drain_next_frame = false;
      uint8_t* drain_ptr = nullptr;
      DWORD drain_len = 0;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->recv_in_flight = false;
        if (ctx->cancelled) return;
        h_ws = ctx->h_ws;
        was_local_shutdown = ctx->local_shutdown_requested;
        if (buf_type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE) {
          ctx->peer_close_received = true;
          if (ctx->local_shutdown_requested && ctx->shutdown_complete) {
            close_handles_now = true;
          }
        } else if (ctx->local_shutdown_requested) {
          // Local shutdown already sent; discard remaining in-flight frames
          // until the server's close frame arrives (RFC 6455 §7.1.2).
          if (h_ws != nullptr && !ctx->recv_in_flight) {
            ctx->recv_in_flight = true;
            drain_next_frame = true;
            drain_ptr = ctx->recv_buf.data();
            drain_len = static_cast<DWORD>(ctx->recv_buf.size());
          }
        } else if (bytes > 0 && bytes <= ctx->recv_buf.size()) {
          payload = AllocCopyBytes(ctx->recv_buf.data(), bytes);
        }
      }

      if (buf_type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE) {
        if (was_local_shutdown) {
          if (close_handles_now) {
            ctx->CloseAllHandles();
          }
          break;
        }
        USHORT close_code = 1005;
        char reason_buf[128] = {};
        DWORD reason_len = 0;
        if (h_ws != nullptr) {
          ::WinHttpWebSocketQueryCloseStatus(h_ws, &close_code, reason_buf,
                                             sizeof(reason_buf), &reason_len);
        }
        uint8_t* reason_copy =
            reason_len > 0 ? AllocCopyBytes(reason_buf, reason_len) : nullptr;
        ctx->session->Emit(ctx->ws_id, WINHTTP_BRIDGE_EVENT_WS_CLOSE_RECEIVED,
                           static_cast<int64_t>(close_code), 0, reason_copy,
                           static_cast<int32_t>(reason_len));
        break;
      }

      if (drain_next_frame) {
        const DWORD drain_rc = ::WinHttpWebSocketReceive(
            h_ws, drain_ptr, drain_len, nullptr, nullptr);
        if (drain_rc != NO_ERROR) {
          ctx->CloseAllHandles();
        }
        break;
      }

      int64_t mapped_type = -1;
      switch (buf_type) {
        case WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE:
          mapped_type = 0;
          break;
        case WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE:
          mapped_type = 1;
          break;
        case WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE:
          mapped_type = 2;
          break;
        case WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE:
          mapped_type = 3;
          break;
        default:
          break;
      }
      if (mapped_type >= 0) {
        ctx->session->Emit(ctx->ws_id, WINHTTP_BRIDGE_EVENT_WS_DATA,
                           mapped_type, 0, payload, static_cast<int32_t>(bytes));
      } else if (payload != nullptr) {
        std::free(payload);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_WRITE_COMPLETE: {
      int64_t send_id = 0;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->send_in_flight = false;
        send_id = ctx->pending_send_id;
        ctx->pending_send_id = 0;
        ctx->send_buf.clear();
      }
      if (send_id != 0) {
        ctx->session->Emit(ctx->ws_id, WINHTTP_BRIDGE_EVENT_WS_SEND_COMPLETE,
                           send_id, 0, nullptr, 0);
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_SHUTDOWN_COMPLETE: {
      bool should_close = false;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        ctx->shutdown_complete = true;
        if (ctx->peer_close_received || !ctx->recv_in_flight) {
          should_close = true;
        }
      }
      if (should_close) {
        ctx->CloseAllHandles();
      }
      break;
    }

    case WINHTTP_CALLBACK_STATUS_CLOSE_COMPLETE: {
      ctx->CloseAllHandles();
      break;
    }

    case WINHTTP_CALLBACK_STATUS_REQUEST_ERROR: {
      uint32_t err_code = ERROR_WINHTTP_INTERNAL_ERROR;
      int64_t api_id = 0;
      if (lpv_status_info != nullptr &&
          dw_status_info_len >= sizeof(WINHTTP_ASYNC_RESULT)) {
        const auto* res =
            reinterpret_cast<const WINHTTP_ASYNC_RESULT*>(lpv_status_info);
        err_code = static_cast<uint32_t>(res->dwError);
        api_id = static_cast<int64_t>(res->dwResult);
      }
      int64_t send_id = 0;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (ctx->send_in_flight) {
          ctx->send_in_flight = false;
          send_id = ctx->pending_send_id;
          ctx->pending_send_id = 0;
        }
      }
      if (send_id != 0) {
        ctx->session->Emit(ctx->ws_id, WINHTTP_BRIDGE_EVENT_WS_SEND_COMPLETE,
                           send_id, static_cast<int64_t>(err_code), nullptr, 0);
      }
      ctx->FailAndClose(err_code, api_id);
      break;
    }

    case WINHTTP_CALLBACK_STATUS_HANDLE_CLOSING: {
      // Both the temporary pre-upgrade h_request and the upgraded h_ws carry
      // dw_context; finalize only once every handle referencing ctx has closed.
      bool is_final_close = false;
      {
        std::lock_guard<std::mutex> lock(ctx->mu);
        if (h_internet == ctx->h_request) {
          ctx->h_request = nullptr;
        }
        if (h_internet == ctx->h_ws) {
          ctx->h_ws = nullptr;
        }
        if (ctx->pending_handle_closes > 0) {
          ctx->pending_handle_closes--;
        }
        if (ctx->pending_handle_closes == 0) {
          ctx->close_initiated = true;
          is_final_close = true;
        }
      }
      if (!is_final_close) return;

      auto session = ctx->session;
      const int64_t ws_id = ctx->ws_id;
      {
        std::lock_guard<std::mutex> lock(session->mu);
        session->websockets.erase(ws_id);
      }
      session->Emit(ws_id, WINHTTP_BRIDGE_EVENT_WS_CLOSED, 0, 0, nullptr, 0);
      ctx->callback_pin.reset();
      ctx->conn.reset();
      session->OnOpFinished();
      break;
    }

    default:
      break;
  }
}

void ApplyRequestHeaders(HINTERNET h_request, const char* headers_utf8) {
  if (headers_utf8 == nullptr || headers_utf8[0] == '\0') return;
  const std::string raw(headers_utf8);
  size_t pos = 0;
  while (pos < raw.size()) {
    size_t line_end = raw.find("\r\n", pos);
    if (line_end == std::string::npos) {
      line_end = raw.size();
    }
    const std::string line = raw.substr(pos, line_end - pos);
    pos = (line_end + 2 <= raw.size()) ? line_end + 2 : raw.size();
    if (line.empty()) continue;

    // Replace existing default headers (User-Agent, Host, Content-Length,
    // Accept-Encoding, Connection) cleanly; append other headers (preserving
    // multi-value headers).
    DWORD flags = WINHTTP_ADDREQ_FLAG_ADD;
    const size_t colon = line.find(':');
    if (colon != std::string::npos) {
      std::string name = line.substr(0, colon);
      std::transform(name.begin(), name.end(), name.begin(),
                     [](unsigned char c) {
                       return static_cast<char>(c >= 'A' && c <= 'Z' ? c + 32
                                                                     : c);
                     });
      if (name == "user-agent" || name == "host" || name == "content-length" ||
          name == "accept-encoding" || name == "connection") {
        flags = WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE;
      }
    }
    const std::wstring wline = Utf8ToWide(line.c_str());
    if (!wline.empty()) {
      ::WinHttpAddRequestHeaders(h_request, wline.c_str(),
                                 static_cast<DWORD>(wline.size()), flags);
    }
  }
}

}  // namespace

extern "C" {

WINHTTP_BRIDGE_API int64_t winhttp_session_create(
    const WinHttpSessionConfig* config,
    int64_t session_tag,
    WinHttpBridgeCallback callback,
    int32_t* out_protocol_flags,
    uint32_t* out_error) {
  if (out_error) *out_error = 0;
  if (out_protocol_flags) *out_protocol_flags = 0;
  if (config == nullptr || callback == nullptr) {
    if (out_error) *out_error = ERROR_INVALID_PARAMETER;
    return 0;
  }

  const std::wstring ua_w =
      (config->user_agent != nullptr && config->user_agent[0] != '\0')
          ? Utf8ToWide(config->user_agent)
          : L"Dart/fluent_http";

  DWORD access_type = WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY;
  std::wstring proxy_w;
  std::wstring bypass_w;
  LPCWSTR p_proxy = WINHTTP_NO_PROXY_NAME;
  LPCWSTR p_bypass = WINHTTP_NO_PROXY_BYPASS;

  if (config->proxy_mode == WINHTTP_BRIDGE_PROXY_DIRECT) {
    access_type = WINHTTP_ACCESS_TYPE_NO_PROXY;
  } else if (config->proxy_mode == WINHTTP_BRIDGE_PROXY_NAMED &&
             config->proxy_name != nullptr && config->proxy_name[0] != '\0') {
    access_type = WINHTTP_ACCESS_TYPE_NAMED_PROXY;
    proxy_w = Utf8ToWide(config->proxy_name);
    p_proxy = proxy_w.c_str();
    if (config->proxy_bypass != nullptr && config->proxy_bypass[0] != '\0') {
      bypass_w = Utf8ToWide(config->proxy_bypass);
      p_bypass = bypass_w.c_str();
    }
  }

  HINTERNET h_session = ::WinHttpOpen(ua_w.c_str(), access_type, p_proxy,
                                      p_bypass, WINHTTP_FLAG_ASYNC);
  if (h_session == nullptr &&
      access_type == WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY) {
    // Fallback for restricted Windows SKUs where AUTOMATIC_PROXY is absent.
    h_session = ::WinHttpOpen(ua_w.c_str(), WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                              WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS,
                              WINHTTP_FLAG_ASYNC);
  }
  if (h_session == nullptr) {
    if (out_error) *out_error = ::GetLastError();
    return 0;
  }

  // Configure timeouts.
  ::WinHttpSetTimeouts(
      h_session,
      config->resolve_timeout_ms >= 0 ? config->resolve_timeout_ms : 15000,
      config->connect_timeout_ms >= 0 ? config->connect_timeout_ms : 15000,
      config->send_timeout_ms >= 0 ? config->send_timeout_ms : 30000,
      config->receive_timeout_ms >= 0 ? config->receive_timeout_ms : 30000);

  // Configure HTTP/2 and HTTP/3 (gracefully downgrading H3 on Windows 10).
  DWORD negotiated_proto_flags = 0;
  DWORD requested_proto_flags = 0;
  if (config->enable_http2 != 0) {
    requested_proto_flags |= WINHTTP_PROTOCOL_FLAG_HTTP2;
  }
  if (config->enable_http3 != 0) {
    requested_proto_flags |= WINHTTP_PROTOCOL_FLAG_HTTP3;
  }
  if (requested_proto_flags != 0) {
    if (::WinHttpSetOption(h_session, WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL,
                           &requested_proto_flags,
                           sizeof(requested_proto_flags))) {
      negotiated_proto_flags = requested_proto_flags;
    } else if (config->enable_http2 != 0) {
      DWORD h2_only = WINHTTP_PROTOCOL_FLAG_HTTP2;
      if (::WinHttpSetOption(h_session, WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL,
                             &h2_only, sizeof(h2_only))) {
        negotiated_proto_flags = h2_only;
      }
    }
  }

  // Configure automatic gzip decompression natively at session level.
  // Note: WinHTTP's WINHTTP_DECOMPRESSION_FLAG_DEFLATE only supports raw RFC
  // 1951 deflate and fails with E_ABORT (0x80004004) on standard RFC 9110
  // zlib-wrapped deflate responses, so deflate is handled in Dart if received.
  if (config->enable_decompression != 0) {
    DWORD decomp = WINHTTP_DECOMPRESSION_FLAG_GZIP;
    ::WinHttpSetOption(h_session, WINHTTP_OPTION_DECOMPRESSION, &decomp,
                       sizeof(decomp));
  }

  // Configure max concurrent connections per origin if requested.
  if (config->max_connections_per_host > 0) {
    DWORD max_conns = static_cast<DWORD>(config->max_connections_per_host);
    ::WinHttpSetOption(h_session, WINHTTP_OPTION_MAX_CONNS_PER_SERVER,
                       &max_conns, sizeof(max_conns));
  }

  // Always disable WinHTTP internal redirects (handled cleanly in Dart for
  // full RFC 9110 & package:http conformance).
  DWORD redirect_policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
  ::WinHttpSetOption(h_session, WINHTTP_OPTION_REDIRECT_POLICY,
                     &redirect_policy, sizeof(redirect_policy));

  auto session = std::make_shared<WinHttpSession>();
  session->handle_id = g_next_session_id.fetch_add(1);
  session->session_tag = session_tag;
  session->callback = callback;
  session->h_session = h_session;
  session->enable_decompression = (config->enable_decompression != 0);
  session->enable_cookies = (config->enable_cookies != 0);
  session->enable_tls_revocation = (config->enable_tls_revocation != 0);
  session->protocol_flags = negotiated_proto_flags;
  switch (config->auto_logon_policy) {
    case WINHTTP_BRIDGE_AUTOLOGON_LOW:
      session->auto_logon_policy = WINHTTP_AUTOLOGON_SECURITY_LEVEL_LOW;
      break;
    case WINHTTP_BRIDGE_AUTOLOGON_HIGH:
      session->auto_logon_policy = WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH;
      break;
    default:
      session->auto_logon_policy = WINHTTP_AUTOLOGON_SECURITY_LEVEL_MEDIUM;
      break;
  }
  const int32_t buf_sz =
      config->read_buffer_size > 0
          ? std::clamp(config->read_buffer_size, kMinReadBufferSize,
                       kMaxReadBufferSize)
          : kDefaultReadBufferSize;
  session->read_buffer_size = buf_sz;

  {
    std::lock_guard<std::mutex> lock(g_sessions_mu);
    g_sessions[session->handle_id] = session;
  }

  if (out_protocol_flags) {
    *out_protocol_flags = static_cast<int32_t>(negotiated_proto_flags);
  }
  return session->handle_id;
}

WINHTTP_BRIDGE_API void winhttp_session_close(int64_t session_handle,
                                              int32_t cancel_active) {
  auto session = LookupSession(session_handle);
  if (!session) return;

  std::vector<std::shared_ptr<WinHttpRequestCtx>> active_reqs;
  std::vector<std::shared_ptr<WinHttpWsCtx>> active_wss;
  std::vector<std::shared_ptr<WinHttpConnEntry>> conns_to_drop;
  HINTERNET session_to_close = nullptr;
  bool emit_closed_now = false;

  {
    std::lock_guard<std::mutex> lock(session->mu);
    if (session->session_closed_emitted) return;
    if (session->closed && cancel_active == 0) return;
    session->closed = true;
    if (cancel_active != 0) {
      active_reqs.reserve(session->requests.size());
      for (auto& kv : session->requests) {
        active_reqs.push_back(kv.second);
      }
      active_wss.reserve(session->websockets.size());
      for (auto& kv : session->websockets) {
        active_wss.push_back(kv.second);
      }
    }
    if (session->active_ops == 0 && !session->session_closed_emitted) {
      session->session_closed_emitted = true;
      emit_closed_now = true;
      conns_to_drop.reserve(session->conn_cache.size());
      for (auto& kv : session->conn_cache) {
        conns_to_drop.push_back(std::move(kv.second.first));
      }
      session->conn_cache.clear();
      session->conn_lru.clear();
      session_to_close = session->h_session;
      session->h_session = nullptr;
    }
  }

  for (auto& req : active_reqs) {
    req->Cancel();
  }
  for (auto& ws : active_wss) {
    ws->CloseAllHandles();
  }

  if (emit_closed_now) {
    conns_to_drop.clear();
    if (session_to_close != nullptr) {
      ::WinHttpCloseHandle(session_to_close);
    }
    UnregisterSession(session->handle_id);
    session->Emit(0, WINHTTP_BRIDGE_EVENT_SESSION_CLOSED, 0, 0, nullptr, 0);
  }
}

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
    int32_t request_flags) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  uint32_t conn_err = 0;
  auto conn = session->GetOrCreateConnection(
      host_utf8 ? std::string(host_utf8) : std::string(), port, &conn_err);
  if (!conn) {
    return conn_err != 0 ? conn_err : ERROR_WINHTTP_CANNOT_CONNECT;
  }

  const std::wstring method_w =
      (method_utf8 != nullptr && method_utf8[0] != '\0')
          ? Utf8ToWide(method_utf8)
          : L"GET";
  const std::wstring path_w =
      (path_and_query_utf8 != nullptr && path_and_query_utf8[0] != '\0')
          ? Utf8ToWide(path_and_query_utf8)
          : L"/";

  DWORD open_flags = WINHTTP_FLAG_ESCAPE_DISABLE;
  if (is_https != 0) {
    open_flags |= WINHTTP_FLAG_SECURE;
  }

  HINTERNET h_req = ::WinHttpOpenRequest(
      conn->h_connect, method_w.c_str(), path_w.c_str(), nullptr,
      WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, open_flags);
  if (h_req == nullptr) {
    return ::GetLastError();
  }

  // Per-request redirect disable (belt & suspenders).
  DWORD redirect_policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
  ::WinHttpSetOption(h_req, WINHTTP_OPTION_REDIRECT_POLICY, &redirect_policy,
                     sizeof(redirect_policy));

  // Auto-logon policy for corporate proxies.
  DWORD logon_policy = session->auto_logon_policy;
  ::WinHttpSetOption(h_req, WINHTTP_OPTION_AUTOLOGON_POLICY, &logon_policy,
                     sizeof(logon_policy));

  // Stateless cookie isolation unless explicitly opted in.
  if (!session->enable_cookies) {
    DWORD disable_cookies = WINHTTP_DISABLE_COOKIES;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_DISABLE_FEATURE, &disable_cookies,
                       sizeof(disable_cookies));
  }

  // Optional TLS revocation check.
  if (is_https != 0 && session->enable_tls_revocation) {
    DWORD enable_revocation = WINHTTP_ENABLE_SSL_REVOCATION;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_ENABLE_FEATURE, &enable_revocation,
                       sizeof(enable_revocation));
  }

  // If caller explicitly passed Accept-Encoding, disable automatic WinHTTP
  // decompression on this request so raw response bytes & headers stay intact.
  if ((request_flags & 0x1) != 0 && session->enable_decompression) {
    DWORD no_decomp = 0;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_DECOMPRESSION, &no_decomp,
                       sizeof(no_decomp));
  }

  // Unknown-length streaming requests (body_mode == 2) use HTTP/1.1
  // Transfer-Encoding: chunked so they work deterministically on both HTTP
  // and HTTPS without violating RFC 9113 (HTTP/2 forbids Transfer-Encoding).
  if (body_mode == 2 && session->protocol_flags != 0) {
    DWORD h1_only = 0;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, &h1_only,
                       sizeof(h1_only));
  }

  ApplyRequestHeaders(h_req, headers_utf8);

  if (body_mode == 2) {
    const wchar_t* chunked_hdr = L"Transfer-Encoding: chunked";
    ::WinHttpAddRequestHeaders(
        h_req, chunked_hdr, static_cast<DWORD>(::wcslen(chunked_hdr)),
        WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE);
  } else if (body_mode == 1 && total_body_length > 0xFFFFFFFFLL) {
    // WinHttpSendRequest's dwTotalLength is 32-bit; for >4GB uploads set
    // Content-Length explicitly and pass WINHTTP_IGNORE_REQUEST_TOTAL_LENGTH.
    const std::wstring cl_hdr =
        L"Content-Length: " + std::to_wstring(total_body_length);
    ::WinHttpAddRequestHeaders(
        h_req, cl_hdr.c_str(), static_cast<DWORD>(cl_hdr.size()),
        WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE);
  }

  auto ctx = std::make_shared<WinHttpRequestCtx>();
  ctx->session = session;
  ctx->conn = conn;
  ctx->request_id = request_id;
  ctx->h_request = h_req;
  ctx->body_mode = body_mode;
  ctx->is_head = ((request_flags & 0x2) != 0);
  ctx->read_buf.resize(static_cast<size_t>(session->read_buffer_size));

  if (body_mode == 0 && initial_body != nullptr && initial_body_len > 0) {
    ctx->initial_body.assign(initial_body, initial_body + initial_body_len);
  }

  {
    std::lock_guard<std::mutex> lock(session->mu);
    if (session->closed) {
      ::WinHttpCloseHandle(h_req);
      return ERROR_WINHTTP_OPERATION_CANCELLED;
    }
    session->active_ops++;
    session->requests[request_id] = ctx;
  }

  // Pin ctx for the lifetime of the WinHTTP handle until HANDLE_CLOSING.
  ctx->callback_pin = ctx;
  if (::WinHttpSetStatusCallback(h_req, &HttpRequestCallback,
                                 WINHTTP_CALLBACK_FLAG_ALL_COMPLETIONS |
                                     WINHTTP_CALLBACK_FLAG_HANDLES,
                                 0) == WINHTTP_INVALID_STATUS_CALLBACK) {
    const DWORD err = ::GetLastError();
    ctx->callback_pin.reset();
    {
      std::lock_guard<std::mutex> lock(session->mu);
      session->requests.erase(request_id);
    }
    ::WinHttpCloseHandle(h_req);
    session->OnOpFinished();
    return err;
  }

  LPVOID opt_data = WINHTTP_NO_REQUEST_DATA;
  DWORD opt_len = 0;
  DWORD total_len_dw = 0;

  if (body_mode == 0) {
    if (!ctx->initial_body.empty()) {
      opt_data = ctx->initial_body.data();
      opt_len = static_cast<DWORD>(ctx->initial_body.size());
      total_len_dw = opt_len;
    } else {
      total_len_dw = 0;
    }
  } else if (body_mode == 1) {
    if (total_body_length >= 0 && total_body_length <= 0xFFFFFFFFLL) {
      total_len_dw = static_cast<DWORD>(total_body_length);
    } else {
      total_len_dw = WINHTTP_IGNORE_REQUEST_TOTAL_LENGTH;
    }
  } else {
    total_len_dw = WINHTTP_IGNORE_REQUEST_TOTAL_LENGTH;
  }

  if (!::WinHttpSendRequest(h_req, WINHTTP_NO_ADDITIONAL_HEADERS, 0, opt_data,
                            opt_len, total_len_dw,
                            reinterpret_cast<DWORD_PTR>(ctx.get()))) {
    const DWORD err = ::GetLastError();
    // Mark cancelled so HANDLE_CLOSING cleans up cleanly without emitting
    // duplicate error events (caller receives synchronous error return).
    ctx->Cancel();
    return err;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_request_write_chunk(int64_t session_handle,
                                                        int64_t request_id,
                                                        const uint8_t* data,
                                                        int32_t len) {
  if (len <= 0 || data == nullptr) return 0;
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpRequestCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->requests.find(request_id);
    if (it == session->requests.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_req = nullptr;
  const uint8_t* write_ptr = nullptr;
  DWORD write_len = 0;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->h_request == nullptr) {
      return ERROR_WINHTTP_OPERATION_CANCELLED;
    }
    if (ctx->write_in_flight) {
      return ERROR_INVALID_OPERATION;
    }
    if (ctx->body_mode == 2) {
      // RFC 9112 chunked encoding: "<hex-size>\r\n<payload>\r\n"
      char prefix[32];
      const int plen = std::snprintf(prefix, sizeof(prefix), "%X\r\n",
                                     static_cast<unsigned int>(len));
      ctx->write_buf.clear();
      ctx->write_buf.reserve(static_cast<size_t>(plen) +
                             static_cast<size_t>(len) + 2);
      ctx->write_buf.insert(ctx->write_buf.end(), prefix, prefix + plen);
      ctx->write_buf.insert(ctx->write_buf.end(), data, data + len);
      ctx->write_buf.push_back('\r');
      ctx->write_buf.push_back('\n');
    } else {
      ctx->write_buf.assign(data, data + len);
    }
    ctx->write_in_flight = true;
    h_req = ctx->h_request;
    write_ptr = ctx->write_buf.data();
    write_len = static_cast<DWORD>(ctx->write_buf.size());
  }

  if (!::WinHttpWriteData(h_req, write_ptr, write_len, nullptr)) {
    const DWORD err = ::GetLastError();
    {
      std::lock_guard<std::mutex> lock(ctx->mu);
      ctx->write_in_flight = false;
    }
    ctx->FailAndClose(err, 0);
    return err;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_request_finish_body(int64_t session_handle,
                                                        int64_t request_id) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpRequestCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->requests.find(request_id);
    if (it == session->requests.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_req = nullptr;
  bool send_final_chunk = false;
  const uint8_t* final_chunk_ptr = nullptr;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->h_request == nullptr) {
      return ERROR_WINHTTP_OPERATION_CANCELLED;
    }
    h_req = ctx->h_request;
    if (ctx->body_mode == 2) {
      send_final_chunk = true;
      ctx->final_chunk_sent = true;
      ctx->write_in_flight = true;
      static constexpr char kLastChunk[] = "0\r\n\r\n";
      ctx->write_buf.assign(kLastChunk, kLastChunk + 5);
      final_chunk_ptr = ctx->write_buf.data();
    }
  }

  if (send_final_chunk) {
    if (!::WinHttpWriteData(h_req, const_cast<uint8_t*>(final_chunk_ptr), 5,
                            nullptr)) {
      const DWORD err = ::GetLastError();
      ctx->FailAndClose(err, 0);
      return err;
    }
    return 0;
  }

  if (!::WinHttpReceiveResponse(h_req, nullptr)) {
    const DWORD err = ::GetLastError();
    ctx->FailAndClose(err, 0);
    return err;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_request_read_next(int64_t session_handle,
                                                      int64_t request_id) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpRequestCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->requests.find(request_id);
    if (it == session->requests.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_req = nullptr;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->finished || ctx->h_request == nullptr) {
      return 0;
    }
    if (ctx->read_in_flight) {
      return 0;
    }
    ctx->read_in_flight = true;
    h_req = ctx->h_request;
  }

  // Query available bytes first so WinHTTP wakes up immediately on the first
  // available chunk (including tiny SSE/line frames) instead of blocking to
  // fill the entire 256 KiB read buffer.
  if (!::WinHttpQueryDataAvailable(h_req, nullptr)) {
    const DWORD err = ::GetLastError();
    {
      std::lock_guard<std::mutex> lock(ctx->mu);
      ctx->read_in_flight = false;
    }
    ctx->FailAndClose(err, 0);
    return err;
  }
  return 0;
}

WINHTTP_BRIDGE_API void winhttp_request_cancel(int64_t session_handle,
                                               int64_t request_id) {
  auto session = LookupSession(session_handle);
  if (!session) return;

  std::shared_ptr<WinHttpRequestCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->requests.find(request_id);
    if (it == session->requests.end()) return;
    ctx = it->second;
  }
  ctx->Cancel();
}

// ============================================================================
// WebSocket FFI Entrypoints
// ============================================================================

WINHTTP_BRIDGE_API uint32_t winhttp_ws_connect(int64_t session_handle,
                                               int64_t ws_id,
                                               const char* host_utf8,
                                               uint16_t port,
                                               int32_t is_wss,
                                               const char* path_and_query_utf8,
                                               const char* headers_utf8) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  uint32_t conn_err = 0;
  auto conn = session->GetOrCreateConnection(
      host_utf8 ? std::string(host_utf8) : std::string(), port, &conn_err);
  if (!conn) {
    return conn_err != 0 ? conn_err : ERROR_WINHTTP_CANNOT_CONNECT;
  }

  const std::wstring path_w =
      (path_and_query_utf8 != nullptr && path_and_query_utf8[0] != '\0')
          ? Utf8ToWide(path_and_query_utf8)
          : L"/";
  DWORD open_flags = WINHTTP_FLAG_ESCAPE_DISABLE;
  if (is_wss != 0) {
    open_flags |= WINHTTP_FLAG_SECURE;
  }

  HINTERNET h_req = ::WinHttpOpenRequest(
      conn->h_connect, L"GET", path_w.c_str(), nullptr, WINHTTP_NO_REFERER,
      WINHTTP_DEFAULT_ACCEPT_TYPES, open_flags);
  if (h_req == nullptr) {
    return ::GetLastError();
  }

  // RFC 6455 WebSocket upgrade runs over HTTP/1.1.
  DWORD h1_only = 0;
  ::WinHttpSetOption(h_req, WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, &h1_only,
                     sizeof(h1_only));

  DWORD redirect_policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
  ::WinHttpSetOption(h_req, WINHTTP_OPTION_REDIRECT_POLICY, &redirect_policy,
                     sizeof(redirect_policy));

  DWORD logon_policy = session->auto_logon_policy;
  ::WinHttpSetOption(h_req, WINHTTP_OPTION_AUTOLOGON_POLICY, &logon_policy,
                     sizeof(logon_policy));

  if (!session->enable_cookies) {
    DWORD disable_cookies = WINHTTP_DISABLE_COOKIES;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_DISABLE_FEATURE, &disable_cookies,
                       sizeof(disable_cookies));
  }

  if (is_wss != 0 && session->enable_tls_revocation) {
    DWORD enable_revocation = WINHTTP_ENABLE_SSL_REVOCATION;
    ::WinHttpSetOption(h_req, WINHTTP_OPTION_ENABLE_FEATURE, &enable_revocation,
                       sizeof(enable_revocation));
  }

  if (!::WinHttpSetOption(h_req, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, nullptr,
                          0)) {
    const DWORD err = ::GetLastError();
    ::WinHttpCloseHandle(h_req);
    return err;
  }

  ApplyRequestHeaders(h_req, headers_utf8);

  auto ctx = std::make_shared<WinHttpWsCtx>();
  ctx->session = session;
  ctx->conn = conn;
  ctx->ws_id = ws_id;
  ctx->h_request = h_req;
  ctx->recv_buf.resize(kWsReceiveBufferSize);

  {
    std::lock_guard<std::mutex> lock(session->mu);
    if (session->closed) {
      ::WinHttpCloseHandle(h_req);
      return ERROR_WINHTTP_OPERATION_CANCELLED;
    }
    session->active_ops++;
    session->websockets[ws_id] = ctx;
  }

  ctx->callback_pin = ctx;
  ctx->pending_handle_closes = 1;
  if (::WinHttpSetStatusCallback(h_req, &WsCallback,
                                 WINHTTP_CALLBACK_FLAG_ALL_COMPLETIONS |
                                     WINHTTP_CALLBACK_FLAG_HANDLES,
                                 0) == WINHTTP_INVALID_STATUS_CALLBACK) {
    const DWORD err = ::GetLastError();
    ctx->callback_pin.reset();
    {
      std::lock_guard<std::mutex> lock(session->mu);
      session->websockets.erase(ws_id);
    }
    ::WinHttpCloseHandle(h_req);
    session->OnOpFinished();
    return err;
  }

  if (!::WinHttpSendRequest(h_req, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
                            WINHTTP_NO_REQUEST_DATA, 0, 0,
                            reinterpret_cast<DWORD_PTR>(ctx.get()))) {
    const DWORD err = ::GetLastError();
    ctx->CloseAllHandles();
    return err;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_ws_send(int64_t session_handle,
                                            int64_t ws_id,
                                            int64_t send_id,
                                            int32_t is_binary,
                                            const uint8_t* data,
                                            int32_t len) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpWsCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->websockets.find(ws_id);
    if (it == session->websockets.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_ws = nullptr;
  PVOID ptr = nullptr;
  DWORD send_len = 0;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->h_ws == nullptr) {
      return ERROR_WINHTTP_OPERATION_CANCELLED;
    }
    if (ctx->send_in_flight) {
      return ERROR_INVALID_OPERATION;
    }
    ctx->send_in_flight = true;
    ctx->pending_send_id = send_id;
    if (data != nullptr && len > 0) {
      ctx->send_buf.assign(data, data + len);
      ptr = ctx->send_buf.data();
      send_len = static_cast<DWORD>(ctx->send_buf.size());
    } else {
      ctx->send_buf.clear();
      ptr = nullptr;
      send_len = 0;
    }
    h_ws = ctx->h_ws;
  }

  const WINHTTP_WEB_SOCKET_BUFFER_TYPE btype =
      is_binary != 0 ? WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE
                     : WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE;
  const DWORD rc = ::WinHttpWebSocketSend(h_ws, btype, ptr, send_len);
  if (rc != NO_ERROR) {
    {
      std::lock_guard<std::mutex> lock(ctx->mu);
      ctx->send_in_flight = false;
      ctx->pending_send_id = 0;
    }
    return rc;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_ws_receive_next(int64_t session_handle,
                                                    int64_t ws_id) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpWsCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->websockets.find(ws_id);
    if (it == session->websockets.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_ws = nullptr;
  uint8_t* ptr = nullptr;
  DWORD buf_len = 0;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->h_ws == nullptr || ctx->recv_in_flight) {
      return 0;
    }
    ctx->recv_in_flight = true;
    h_ws = ctx->h_ws;
    ptr = ctx->recv_buf.data();
    buf_len = static_cast<DWORD>(ctx->recv_buf.size());
  }

  const DWORD rc =
      ::WinHttpWebSocketReceive(h_ws, ptr, buf_len, nullptr, nullptr);
  if (rc != NO_ERROR) {
    {
      std::lock_guard<std::mutex> lock(ctx->mu);
      ctx->recv_in_flight = false;
    }
    ctx->FailAndClose(rc, 0);
    return rc;
  }
  return 0;
}

WINHTTP_BRIDGE_API uint32_t winhttp_ws_close(int64_t session_handle,
                                             int64_t ws_id,
                                             uint16_t status_code,
                                             const char* reason_utf8,
                                             int32_t reason_len) {
  auto session = LookupSession(session_handle);
  if (!session) return ERROR_INVALID_HANDLE;

  std::shared_ptr<WinHttpWsCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->websockets.find(ws_id);
    if (it == session->websockets.end()) return ERROR_INVALID_HANDLE;
    ctx = it->second;
  }

  HINTERNET h_ws = nullptr;
  char* reason_ptr = nullptr;
  bool use_shutdown = false;
  const DWORD safe_len =
      (reason_utf8 != nullptr && reason_len > 0)
          ? static_cast<DWORD>(std::min<int32_t>(reason_len, 123))
          : 0;
  {
    std::lock_guard<std::mutex> lock(ctx->mu);
    if (ctx->cancelled || ctx->h_ws == nullptr) return 0;
    h_ws = ctx->h_ws;
    ctx->local_shutdown_requested = true;
    // WinHttpWebSocketClose cannot run concurrently with an active
    // WinHttpWebSocketReceive (returns ERROR_INVALID_OPERATION) and would wait
    // for a second close frame if the peer already sent one. Use
    // WinHttpWebSocketShutdown in both cases; use WinHttpWebSocketClose only
    // when neither a receive nor a peer close has occurred.
    use_shutdown = ctx->recv_in_flight || ctx->peer_close_received;
    if (safe_len > 0) {
      // Both WinHttpWebSocketShutdown and WinHttpWebSocketClose are async;
      // persist the reason buffer inside ctx until HANDLE_CLOSING.
      ctx->close_reason_buf.assign(reason_utf8, reason_utf8 + safe_len);
      reason_ptr = ctx->close_reason_buf.data();
    } else {
      ctx->close_reason_buf.clear();
    }
  }

  const DWORD rc =
      use_shutdown
          ? ::WinHttpWebSocketShutdown(h_ws, status_code, reason_ptr, safe_len)
          : ::WinHttpWebSocketClose(h_ws, status_code, reason_ptr, safe_len);
  if (rc != NO_ERROR) {
    ctx->CloseAllHandles();
    return rc;
  }
  return 0;
}

WINHTTP_BRIDGE_API void winhttp_ws_abort(int64_t session_handle,
                                         int64_t ws_id) {
  auto session = LookupSession(session_handle);
  if (!session) return;

  std::shared_ptr<WinHttpWsCtx> ctx;
  {
    std::lock_guard<std::mutex> lock(session->mu);
    auto it = session->websockets.find(ws_id);
    if (it == session->websockets.end()) return;
    ctx = it->second;
  }
  ctx->CloseAllHandles();
}

WINHTTP_BRIDGE_API void winhttp_bridge_free(uint8_t* ptr) {
  if (ptr != nullptr) {
    std::free(ptr);
  }
}

}  // extern "C"
