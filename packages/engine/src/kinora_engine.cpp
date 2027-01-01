// Kinora engine: one libtorrent session plus a small HTTP range server that
// streams any file of any torrent while it downloads. See kinora_engine.h.
//
// Threads
// - alert thread: drains libtorrent alerts, keeps a cached JSON status per
//   torrent and a per-piece "have" bitfield, wakes stream readers.
// - accept thread + one thread per HTTP connection (bounded): a connection
//   keeps a small window of piece deadlines on the first piece missing past
//   the read position, has the blocks the player waits for fetched first
//   (steer_blocks, on libtorrent's thread), and reads them from disk as they
//   land, before their piece is whole.
#include "kinora_engine.h"

#if defined(_WIN32)
#include <winsock2.h>  // before windows.h
#include <ws2tcpip.h>
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#include <sys/stat.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <memory>
#include <mutex>
#include <random>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/bdecode.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/fingerprint.hpp>
#include <libtorrent/ip_filter.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/posix_disk_io.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/socket.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>
// Block steering (see steer_blocks) works on the network thread's own objects.
#include <libtorrent/aux_/peer_connection.hpp>
#include <libtorrent/aux_/piece_picker.hpp>
#include <libtorrent/aux_/session_interface.hpp>
#include <libtorrent/aux_/torrent.hpp>

#include <boost/asio/post.hpp>

#if defined(_WIN32)
// Sockets are kept as int: Windows socket handles fit in 32 bits, and
// INVALID_SOCKET becomes -1 like a failed POSIX call.
#define KN_SOCK(fd) static_cast<SOCKET>(fd)
#else
static_assert(sizeof(off_t) == 8, "kinora_engine needs a 64-bit off_t (_FILE_OFFSET_BITS=64)");
#define KN_SOCK(fd) (fd)
#endif

#if defined(__APPLE__) || defined(_WIN32)
#define KN_SEND_FLAGS 0
#else
#define KN_SEND_FLAGS MSG_NOSIGNAL
#endif

namespace lt = libtorrent;
using namespace std::chrono_literals;
using steady = std::chrono::steady_clock;

namespace {

// --------------------------------------------------------------- platform --
// Sockets and files the same way on POSIX and Windows. Paths are UTF-8.

#if defined(_WIN32)
std::wstring widen(const std::string& s) {
  if (s.empty()) return {};
  int n = ::MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring w(static_cast<std::size_t>(n), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), &w[0], n);
  return w;
}
#define KN_PATH(p) widen(p).c_str()
#else
#define KN_PATH(p) (p)
#endif

// A call cut short by a signal, to retry (Winsock has none).
bool interrupted() {
#if defined(_WIN32)
  return false;
#else
  return errno == EINTR;
#endif
}

std::int64_t sock_send(int fd, const char* data, std::size_t len) {
#if defined(_WIN32)
  return ::send(KN_SOCK(fd), data, static_cast<int>(std::min<std::size_t>(len, 1u << 30)), 0);
#else
  return ::send(fd, data, len, KN_SEND_FLAGS);
#endif
}

// Sends what fits now, without waiting for room for the rest (Winsock has no
// such flag: a small piece, after sock_writable, goes straight through).
std::int64_t sock_send_some(int fd, const char* data, std::size_t len) {
#if defined(_WIN32)
  return sock_send(fd, data, std::min<std::size_t>(len, 16 * 1024));
#else
  return ::send(fd, data, len, KN_SEND_FLAGS | MSG_DONTWAIT);
#endif
}

// sock_send_some found no room.
bool would_block() {
#if defined(_WIN32)
  return false;
#else
  return errno == EAGAIN || errno == EWOULDBLOCK;
#endif
}

std::int64_t sock_recv(int fd, char* buf, std::size_t len) {
#if defined(_WIN32)
  return ::recv(KN_SOCK(fd), buf, static_cast<int>(len), 0);
#else
  return ::recv(fd, buf, len, 0);
#endif
}

void sock_close(int fd) {
#if defined(_WIN32)
  ::closesocket(KN_SOCK(fd));
#else
  ::close(fd);
#endif
}

void sock_shutdown(int fd) {
#if defined(_WIN32)
  ::shutdown(KN_SOCK(fd), SD_BOTH);
#else
  ::shutdown(fd, SHUT_RDWR);
#endif
}

void sock_option(int fd, int level, int name, int value) {
  ::setsockopt(KN_SOCK(fd), level, name, reinterpret_cast<const char*>(&value), sizeof(value));
}

void sock_timeouts(int fd, int recv_seconds, int send_seconds) {
#if defined(_WIN32)
  DWORD r = static_cast<DWORD>(recv_seconds) * 1000, w = static_cast<DWORD>(send_seconds) * 1000;
#else
  timeval r{recv_seconds, 0}, w{send_seconds, 0};
#endif
  ::setsockopt(KN_SOCK(fd), SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&r), sizeof(r));
  ::setsockopt(KN_SOCK(fd), SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&w), sizeof(w));
}

// Waits up to `ms` for `fd` to be readable: data, a connection or a hang-up.
int sock_wait(int fd, int ms) {
#if defined(_WIN32)
  WSAPOLLFD p{KN_SOCK(fd), POLLRDNORM, 0};
  return ::WSAPoll(&p, 1, ms);
#else
  pollfd p{fd, POLLIN, 0};
  return ::poll(&p, 1, ms);
#endif
}

// Waits up to `ms` until `fd` takes more data.
bool sock_writable(int fd, int ms) {
#if defined(_WIN32)
  WSAPOLLFD p{KN_SOCK(fd), POLLWRNORM, 0};
  return ::WSAPoll(&p, 1, ms) != 0;
#else
  pollfd p{fd, POLLOUT, 0};
  return ::poll(&p, 1, ms) != 0;
#endif
}

int file_open(const std::string& path) {
#if defined(_WIN32)
  // Shared for writing and deleting: libtorrent is still filling the file.
  HANDLE h = ::CreateFileW(widen(path).c_str(), GENERIC_READ,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
                           OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (h == INVALID_HANDLE_VALUE) return -1;
  int fd = ::_open_osfhandle(reinterpret_cast<intptr_t>(h), _O_RDONLY);
  if (fd < 0) ::CloseHandle(h);
  return fd;
#else
  return ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
#endif
}

std::int64_t file_read(int fd, char* buf, std::size_t len, std::int64_t pos) {
#if defined(_WIN32)
  OVERLAPPED o{};
  o.Offset = static_cast<DWORD>(pos & 0xffffffff);
  o.OffsetHigh = static_cast<DWORD>(pos >> 32);
  DWORD got = 0;
  HANDLE h = reinterpret_cast<HANDLE>(::_get_osfhandle(fd));
  if (!::ReadFile(h, buf, static_cast<DWORD>(len), &got, &o)) {
    return ::GetLastError() == ERROR_HANDLE_EOF ? 0 : -1;
  }
  return got;
#else
  return ::pread(fd, buf, len, static_cast<off_t>(pos));
#endif
}

void file_close(int fd) {
#if defined(_WIN32)
  ::_close(fd);
#else
  ::close(fd);
#endif
}

// Size of the file at `path`, or -1 when it isn't there.
std::int64_t file_size(const std::string& path) {
#if defined(_WIN32)
  struct _stat64 st {};
  return ::_wstat64(widen(path).c_str(), &st) == 0 ? st.st_size : -1;
#else
  struct stat st {};
  return ::stat(path.c_str(), &st) == 0 ? st.st_size : -1;
#endif
}

std::string last_error() {
#if defined(_WIN32)
  return "error " + std::to_string(::GetLastError());
#else
  return std::strerror(errno);
#endif
}

// Replaces `to` with `from` (std::rename won't overwrite on Windows).
bool replace_file(const std::string& from, const std::string& to) {
#if defined(_WIN32)
  return ::MoveFileExW(widen(from).c_str(), widen(to).c_str(), MOVEFILE_REPLACE_EXISTING) != 0;
#else
  return std::rename(from.c_str(), to.c_str()) == 0;
#endif
}

// ------------------------------------------------------------------ state --

constexpr const char* kEngineVersion = "0.1.0";
constexpr int kMaxClients = 24;
constexpr std::size_t kMaxEvents = 2000;
constexpr std::int64_t kMinReadahead = 24ll << 20;
constexpr std::int64_t kMaxReadahead = 384ll << 20;
// Asked for first, together, from the first missing piece on. Kept small:
// libtorrent takes equally urgent pieces in no order, so a wide stretch fills
// up everywhere but where the player waits.
constexpr std::int64_t kUrgent = 4ll << 20;
// What comes after it, when something earlier in the file is missing (a
// resume): this much soon, the rest of the read-ahead later. Both before the
// default 4, and below the 7 of urgent pieces.
constexpr std::int64_t kNext = 8ll << 20;
constexpr lt::download_priority_t kSoon{6};
constexpr lt::download_priority_t kLater{5};
// The blocks a waiting player gets first, from the byte it waits for on.
constexpr std::int64_t kSteer = 2ll << 20;

// ---------------------------------------------------------------- helpers --

char* dup_string(const std::string& s) {
  char* out = static_cast<char*>(std::malloc(s.size() + 1));
  if (out == nullptr) return nullptr;
  std::memcpy(out, s.data(), s.size());
  out[s.size()] = '\0';
  return out;
}

std::string hex_of(const lt::sha1_hash& h) {
  static const char* digits = "0123456789abcdef";
  std::string out;
  out.reserve(40);
  for (char c : h) {
    auto b = static_cast<unsigned char>(c);
    out.push_back(digits[b >> 4]);
    out.push_back(digits[b & 15]);
  }
  return out;
}

// 128 bits from the OS generator; tokens guard routes reachable on the LAN.
std::string random_token() {
  static std::mutex mu;
  static std::random_device rd;
  std::lock_guard<std::mutex> lk(mu);
  char buf[33];
  std::snprintf(buf, sizeof(buf), "%08x%08x%08x%08x", rd(), rd(), rd(), rd());
  return std::string(buf, 32);
}

std::string json_escape(lt::string_view in) {
  std::string out;
  out.reserve(in.size() + 2);
  out.push_back('"');
  for (char c : in) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (static_cast<unsigned char>(c) < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", c);
          out += buf;
        } else {
          out.push_back(c);
        }
    }
  }
  out.push_back('"');
  return out;
}

std::string error_json(const std::string& message) {
  return "{\"error\":" + json_escape(message) + "}";
}

// Percent-encodes a file name for use as the last URL segment.
std::string url_leaf(const std::string& path) {
  auto slash = path.find_last_of("/\\");
  std::string leaf = slash == std::string::npos ? path : path.substr(slash + 1);
  static const char* digits = "0123456789ABCDEF";
  std::string out;
  for (unsigned char c : leaf) {
    if (std::isalnum(c) || c == '-' || c == '_' || c == '.' || c == '~') {
      out.push_back(static_cast<char>(c));
    } else {
      out.push_back('%');
      out.push_back(digits[c >> 4]);
      out.push_back(digits[c & 15]);
    }
  }
  return out.empty() ? std::string("file") : out;
}

std::string lower(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

std::string mime_for(const std::string& path) {
  auto dot = path.find_last_of('.');
  std::string ext = dot == std::string::npos ? "" : lower(path.substr(dot + 1));
  static const std::map<std::string, std::string> table = {
      {"mkv", "video/x-matroska"}, {"mk3d", "video/x-matroska"},
      {"mp4", "video/mp4"},        {"m4v", "video/mp4"},
      {"mov", "video/quicktime"},  {"webm", "video/webm"},
      {"avi", "video/x-msvideo"},  {"ts", "video/mp2t"},
      {"m2ts", "video/mp2t"},      {"mts", "video/mp2t"},
      {"wmv", "video/x-ms-wmv"},   {"flv", "video/x-flv"},
      {"mpg", "video/mpeg"},       {"mpeg", "video/mpeg"},
      {"mp3", "audio/mpeg"},       {"flac", "audio/flac"},
      {"m4a", "audio/mp4"},        {"srt", "text/srt"},
      {"vtt", "text/vtt"},         {"ass", "text/x-ssa"},
      {"ssa", "text/x-ssa"},       {"jpg", "image/jpeg"},
      {"png", "image/png"},
  };
  auto it = table.find(ext);
  return it == table.end() ? std::string("application/octet-stream") : it->second;
}

// Where an iPhone app's folder ends ("…/Data/Application/<36-char id>"),
// or npos for paths that aren't in one.
std::size_t container_end(const std::string& p) {
  for (const char* marker : {"/Data/Application/", "\\Data\\Application\\"}) {
    std::size_t i = p.find(marker);
    if (i == std::string::npos) continue;
    std::size_t end = i + std::strlen(marker) + 36;
    return end <= p.size() ? end : std::string::npos;
  }
  return std::string::npos;
}

// iOS gives the app's folder a new path after an update, files and all: a
// path saved before points at the old one, which the app may no longer
// touch ("Operation not permitted"). Returns [saved] in [now]'s folder.
std::string follow_container(const std::string& saved, const std::string& now) {
  std::size_t a = container_end(saved), b = container_end(now);
  if (a == std::string::npos || b == std::string::npos) return saved;
  if (a == b && saved.compare(0, a, now, 0, b) == 0) return saved;
  return now.substr(0, b) + saved.substr(a);
}

bool read_file(const std::string& path, std::vector<char>& out) {
  std::ifstream in(KN_PATH(path), std::ios::binary);
  if (!in) return false;
  out.assign(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
  return true;
}

bool write_file_atomic(const std::string& path, const std::vector<char>& data) {
  std::string tmp = path + ".tmp";
  {
    std::ofstream out(KN_PATH(tmp), std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(data.data(), static_cast<std::streamsize>(data.size()));
    if (!out) return false;
  }
  return replace_file(tmp, path);
}

lt::bdecode_node decode(const uint8_t* data, int32_t len, lt::error_code& ec) {
  if (data == nullptr || len <= 0) {
    ec = lt::bdecode_errors::make_error_code(lt::bdecode_errors::unexpected_eof);
    return {};
  }
  return lt::bdecode({reinterpret_cast<const char*>(data), len}, ec);
}

std::string str_of(const lt::bdecode_node& d, const char* key, const char* def = "") {
  return std::string(d.dict_find_string_value(key, def));
}

std::int64_t int_of(const lt::bdecode_node& d, const char* key, std::int64_t def) {
  return d.dict_find_int_value(key, def);
}

const char* state_name(lt::torrent_status::state_t s) {
  switch (s) {
    case lt::torrent_status::checking_files: return "checking";
    case lt::torrent_status::downloading_metadata: return "metadata";
    case lt::torrent_status::downloading: return "downloading";
    case lt::torrent_status::finished: return "finished";
    case lt::torrent_status::seeding: return "seeding";
    case lt::torrent_status::checking_resume_data: return "checking";
    default: return "unknown";
  }
}

// ---------------------------------------------------------------- model ----

struct Torrent {
  lt::torrent_handle handle;
  std::string ih;
  std::shared_ptr<const lt::torrent_info> ti;
  std::vector<std::uint8_t> have;
  int piece_len = 0;
  int num_pieces = 0;
  std::string status_json;
  // Bumped when a connection drops its deadlines, so the others re-assert.
  std::uint32_t window_epoch = 0;
  // Re-checks after its saved state didn't match the files (see
  // recheck_stale), and when the last one started.
  int rechecks = 0;
  steady::time_point recheck_at{};
};

struct Route {
  bool is_stream = false;
  std::string token;
  std::string path;  // URL path
  std::string mime;
  std::map<std::string, std::string> headers;
  std::atomic<bool> closed{false};
  // stream
  std::string ih;
  int file_index = -1;
  std::int64_t file_offset = 0;
  std::int64_t size = 0;
  std::string disk_path;
  std::int64_t bitrate = 0;
  std::int64_t readahead = 64ll << 20;
  std::atomic<std::int64_t> position{0};
  std::atomic<int> connections{0};
};

}  // namespace

struct kn_session {
  std::unique_ptr<lt::session> ses;
  std::string state_path;
  std::string resume_dir;
  bool test_mode = false;

  std::mutex mu;  // torrents, by_handle, routes, events
  std::condition_variable piece_cv;
  std::map<std::string, Torrent> torrents;
  std::unordered_map<lt::torrent_handle, std::string> by_handle;
  std::map<std::string, std::shared_ptr<Route>> routes;
  std::deque<std::string> events;
  std::atomic<int> pending_resume{0};
  int connect_failures = 0;  // alert thread only

  std::thread alert_thread;
  std::atomic<bool> stopping{false};

  std::mutex server_mu;
  int listen_fd = -1;
  int port = 0;
  std::thread accept_thread;
  std::set<int> client_fds;
  std::atomic<int> client_count{0};
};

namespace {

// The process-wide session when the app asked for a shared one.
std::mutex g_shared_mu;
kn_session* g_shared = nullptr;

void push_event(kn_session* s, std::string json) {
  // caller holds s->mu
  s->events.push_back(std::move(json));
  while (s->events.size() > kMaxEvents) s->events.pop_front();
}

void push_log(kn_session* s, const std::string& message) {
  std::lock_guard<std::mutex> lk(s->mu);
  push_event(s, "{\"type\":\"log\",\"message\":" + json_escape(message) + "}");
}

// A torrent's saved state (resume data) said pieces were on disk, but a file
// is shorter or gone: deleted after watching, or a cleared cache. libtorrent
// stops the torrent there ("file too short"), and every later episode of the
// same torrent failed too. Instead: check what's really on disk and fetch
// the rest (twice at most; the second alert of the same error is the same
// re-check). True when handled.
bool recheck_stale(kn_session* s, const lt::torrent_handle& h, const lt::error_code& ec) {
  bool stale = ec == lt::errors::file_too_short || ec == lt::errors::mismatching_file_size ||
               ec == boost::system::errc::no_such_file_or_directory;
  if (!stale) return false;
  std::lock_guard<std::mutex> lk(s->mu);
  auto it = s->by_handle.find(h);
  if (it == s->by_handle.end()) return false;
  auto t = s->torrents.find(it->second);
  if (t == s->torrents.end()) return false;
  auto now = steady::now();
  if (t->second.rechecks > 0 && now - t->second.recheck_at < 10s) return true;
  if (t->second.rechecks >= 2) return false;
  ++t->second.rechecks;
  t->second.recheck_at = now;
  try {
    h.clear_error();
    h.force_recheck();
    h.resume();
    // Complete torrents drop the seeds they knew: ask for peers now, not
    // at the next announce (up to half an hour away).
    h.force_reannounce();
    h.force_dht_announce();
  } catch (...) {
    return false;
  }
  push_event(s, "{\"type\":\"log\",\"message\":" +
                    json_escape(it->second.substr(0, 6) + ": the files didn't match its saved state (" +
                                ec.message() + "); checking them again") +
                    "}");
  return true;
}

// Fills piece info + have bitfield. Caller holds s->mu.
void init_pieces(Torrent& t, const lt::typed_bitfield<lt::piece_index_t>* pieces) {
  if (!t.ti) return;
  t.piece_len = t.ti->piece_length();
  t.num_pieces = t.ti->num_pieces();
  t.have.assign(static_cast<std::size_t>(t.num_pieces), 0);
  if (pieces != nullptr && pieces->size() == t.num_pieces) {
    for (int i = 0; i < t.num_pieces; ++i) {
      if ((*pieces)[lt::piece_index_t{i}]) t.have[static_cast<std::size_t>(i)] = 1;
    }
  }
}

std::string status_json(const lt::torrent_status& st, const std::string& ih) {
  std::ostringstream o;
  o << "{\"ih\":\"" << ih << "\""
    << ",\"name\":" << json_escape(st.name)
    << ",\"state\":\"" << state_name(st.state) << "\""
    << ",\"paused\":" << ((st.flags & lt::torrent_flags::paused) ? "true" : "false")
    << ",\"has_metadata\":" << (st.has_metadata ? "true" : "false")
    << ",\"progress\":" << st.progress
    << ",\"total_wanted\":" << st.total_wanted
    << ",\"total_wanted_done\":" << st.total_wanted_done
    << ",\"total_done\":" << st.total_done
    << ",\"download_rate\":" << st.download_payload_rate
    << ",\"upload_rate\":" << st.upload_payload_rate
    << ",\"num_peers\":" << st.num_peers
    << ",\"num_seeds\":" << st.num_seeds
    << ",\"list_peers\":" << st.list_peers
    << ",\"list_seeds\":" << st.list_seeds
    << ",\"num_complete\":" << st.num_complete
    << ",\"num_incomplete\":" << st.num_incomplete
    << ",\"connect_candidates\":" << st.connect_candidates
    << ",\"all_time_download\":" << st.all_time_download
    << ",\"all_time_upload\":" << st.all_time_upload
    << ",\"save_path\":" << json_escape(st.save_path)
    << ",\"error\":" << (st.errc ? json_escape(st.errc.message()) : std::string("null"))
    << "}";
  return o.str();
}

std::string resume_path(kn_session* s, const std::string& ih) {
  if (s->resume_dir.empty()) return {};
  return s->resume_dir + "/" + ih + ".fastresume";
}

void request_resume(kn_session* s, const lt::torrent_handle& h, bool only_if_modified) {
  if (s->resume_dir.empty() || !h.is_valid()) return;
  lt::resume_data_flags_t flags = lt::torrent_handle::save_info_dict;
  if (only_if_modified) flags |= lt::torrent_handle::only_if_modified;
  s->pending_resume.fetch_add(1);
  h.save_resume_data(flags);
}

// ---------------------------------------------------------------- alerts ---

void handle_alert(kn_session* s, lt::alert* a) {
  if (auto* p = lt::alert_cast<lt::piece_finished_alert>(a)) {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(p->handle);
    if (it == s->by_handle.end()) return;
    Torrent& t = s->torrents[it->second];
    int idx = static_cast<int>(p->piece_index);
    if (idx >= 0 && idx < static_cast<int>(t.have.size())) t.have[static_cast<std::size_t>(idx)] = 1;
    s->piece_cv.notify_all();
    return;
  }
  if (auto* su = lt::alert_cast<lt::state_update_alert>(a)) {
    std::lock_guard<std::mutex> lk(s->mu);
    for (const auto& st : su->status) {
      auto it = s->by_handle.find(st.handle);
      if (it == s->by_handle.end()) continue;
      s->torrents[it->second].status_json = status_json(st, it->second);
    }
    return;
  }
  if (auto* m = lt::alert_cast<lt::metadata_received_alert>(a)) {
    auto ti = m->handle.torrent_file();
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(m->handle);
    if (it == s->by_handle.end()) return;
    Torrent& t = s->torrents[it->second];
    t.ti = ti;
    init_pieces(t, nullptr);
    push_event(s, "{\"type\":\"metadata\",\"ih\":\"" + t.ih + "\"}");
    request_resume(s, m->handle, false);
    return;
  }
  if (auto* c = lt::alert_cast<lt::torrent_checked_alert>(a)) {
    lt::torrent_status st = c->handle.status(lt::torrent_handle::query_pieces);
    auto ti = c->handle.torrent_file();
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(c->handle);
    if (it == s->by_handle.end()) return;
    Torrent& t = s->torrents[it->second];
    if (ti) {
      t.ti = ti;
      init_pieces(t, &st.pieces);
    }
    s->piece_cv.notify_all();
    push_event(s, "{\"type\":\"checked\",\"ih\":\"" + t.ih + "\"}");
    return;
  }
  if (auto* f = lt::alert_cast<lt::torrent_finished_alert>(a)) {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(f->handle);
    if (it == s->by_handle.end()) return;
    push_event(s, "{\"type\":\"finished\",\"ih\":\"" + it->second + "\"}");
    request_resume(s, f->handle, false);
    return;
  }
  if (auto* r = lt::alert_cast<lt::save_resume_data_alert>(a)) {
    s->pending_resume.fetch_sub(1);
    std::string ih = hex_of(r->params.info_hashes.get_best());
    std::string path = resume_path(s, ih);
    if (!path.empty()) {
      std::vector<char> buf = lt::write_resume_data_buf(r->params);
      if (!write_file_atomic(path, buf)) push_log(s, "resume write failed: " + path);
    }
    return;
  }
  if (lt::alert_cast<lt::save_resume_data_failed_alert>(a) != nullptr) {
    s->pending_resume.fetch_sub(1);
    return;
  }
  if (auto* e = lt::alert_cast<lt::torrent_error_alert>(a)) {
    if (recheck_stale(s, e->handle, e->error)) return;
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(e->handle);
    std::string ih = it == s->by_handle.end() ? "" : it->second;
    push_event(s, "{\"type\":\"error\",\"ih\":\"" + ih + "\",\"message\":" +
                      json_escape(e->error.message() + " " + e->filename()) + "}");
    s->piece_cv.notify_all();
    return;
  }
  if (auto* fe = lt::alert_cast<lt::file_error_alert>(a)) {
    if (recheck_stale(s, fe->handle, fe->error)) return;
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(fe->handle);
    std::string ih = it == s->by_handle.end() ? "" : it->second;
    push_event(s, "{\"type\":\"file_error\",\"ih\":\"" + ih + "\",\"message\":" +
                      json_escape(fe->error.message() + " " + fe->filename()) + "}");
    return;
  }
  if (auto* mv = lt::alert_cast<lt::storage_moved_alert>(a)) {
    std::string path = mv->storage_path();
    auto ti = mv->handle.torrent_file();
    lt::renamed_files renames = mv->handle.get_renamed_files();
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(mv->handle);
    std::string ih = it == s->by_handle.end() ? "" : it->second;
    push_event(s, "{\"type\":\"moved\",\"ih\":\"" + ih + "\",\"path\":" + json_escape(path) + "}");
    // Open streams read from the old path; repoint them.
    if (ti) {
      for (auto& kv : s->routes) {
        if (kv.second->ih != ih || !kv.second->is_stream) continue;
        kv.second->disk_path =
            renames.file_path(ti->layout(), lt::file_index_t{kv.second->file_index}, path);
      }
    }
    return;
  }
  if (auto* mf = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->by_handle.find(mf->handle);
    std::string ih = it == s->by_handle.end() ? "" : it->second;
    push_event(s, "{\"type\":\"move_failed\",\"ih\":\"" + ih + "\",\"message\":" +
                      json_escape(mf->error.message() + " " + mf->file_path()) + "}");
    return;
  }
  if (auto* ls = lt::alert_cast<lt::listen_succeeded_alert>(a)) {
    std::lock_guard<std::mutex> lk(s->mu);
    push_event(s, "{\"type\":\"listen\",\"port\":" + std::to_string(ls->port) + "}");
    return;
  }
  // Diagnostics for "finding people sharing it": what trackers answered and
  // why connections failed (the first 20, then every 100th).
  if (auto* r = lt::alert_cast<lt::tracker_reply_alert>(a)) {
    push_log(s, r->message());
    return;
  }
  if (auto* d = lt::alert_cast<lt::peer_disconnected_alert>(a)) {
    int n = s->connect_failures;
    if (d->op == lt::operation_t::connect && (n < 20 || n % 100 == 0)) push_log(s, d->message());
    if (d->op == lt::operation_t::connect) s->connect_failures = n + 1;
    return;
  }
  if (auto* te = lt::alert_cast<lt::tracker_error_alert>(a)) {
    if (te->error == lt::errors::announce_skipped) return;
  }
  if (a->category() & lt::alert_category::error) {
    push_log(s, a->message());
  }
}

std::vector<lt::torrent_handle> all_handles(kn_session* s) {
  std::lock_guard<std::mutex> lk(s->mu);
  std::vector<lt::torrent_handle> handles;
  for (auto& kv : s->torrents) handles.push_back(kv.second.handle);
  return handles;
}

// libtorrent asks the DHT once when a torrent starts, then every 15 minutes.
// A torrent added as the session starts asks before the DHT knows any node,
// gets nothing, and sat there without peers: ask again until it has some.
void ask_dht_again(kn_session* s) {
  if (!s->ses->is_dht_running()) return;
  for (auto& h : all_handles(s)) {
    try {
      lt::torrent_status st = h.status({});
      bool wants = !st.has_metadata || !st.is_finished;
      if (wants && st.list_peers == 0 && !(st.flags & lt::torrent_flags::paused)) {
        h.force_dht_announce();
      }
    } catch (...) {
      // Removed meanwhile.
    }
  }
}

void alert_loop(kn_session* s) {
  auto last_update = steady::now() - 10s;
  auto last_resume = steady::now();
  auto last_dht = steady::now();
  std::vector<lt::alert*> alerts;
  while (!s->stopping.load()) try {
    s->ses->wait_for_alert(250ms);
    alerts.clear();
    s->ses->pop_alerts(&alerts);
    for (lt::alert* a : alerts) {
      try {
        handle_alert(s, a);
      } catch (const std::exception& e) {
        push_log(s, std::string("alert handler: ") + e.what());
      }
    }
    auto now = steady::now();
    if (now - last_update >= 500ms) {
      s->ses->post_torrent_updates();
      last_update = now;
    }
    if (now - last_dht >= 5s) {
      last_dht = now;
      ask_dht_again(s);
    }
    if (now - last_resume >= 30s) {
      last_resume = now;
      for (auto& h : all_handles(s)) {
        try {
          if (h.need_save_resume_data()) request_resume(s, h, true);
        } catch (...) {
          // Removed meanwhile.
        }
      }
    }
  } catch (const std::exception& e) {
    push_log(s, std::string("alert loop: ") + e.what());
  } catch (...) {
  }
}

// --------------------------------------------------------------- settings --

void apply_config(lt::settings_pack& sp, const lt::bdecode_node& c, bool initial,
                  bool test_mode) {
  auto set_bool = [&](const char* key, lt::settings_pack::bool_types name) {
    std::int64_t v = int_of(c, key, -1);
    if (v >= 0) sp.set_bool(name, v != 0);
  };
  auto set_int = [&](const char* key, lt::settings_pack::int_types name) {
    std::int64_t v = int_of(c, key, -1);
    if (v >= 0) sp.set_int(name, static_cast<int>(v));
  };

  if (initial) {
    sp.set_int(lt::settings_pack::alert_mask,
               lt::alert_category::status | lt::alert_category::error |
                   lt::alert_category::storage | lt::alert_category::piece_progress |
                   lt::alert_category::file_progress | lt::alert_category::tracker |
                   lt::alert_category::connect);
    sp.set_str(lt::settings_pack::peer_fingerprint,
               lt::generate_fingerprint("KN", 0, 1, 0, 0));
    sp.set_int(lt::settings_pack::alert_queue_size, 4000);
    // Peers: every discovery and transport on (SceneBox disabled uTP/UPnP/LSD).
    sp.set_bool(lt::settings_pack::enable_dht, true);
    sp.set_bool(lt::settings_pack::enable_lsd, true);
    sp.set_bool(lt::settings_pack::enable_upnp, true);
    sp.set_bool(lt::settings_pack::enable_natpmp, true);
    sp.set_bool(lt::settings_pack::enable_outgoing_utp, true);
    sp.set_bool(lt::settings_pack::enable_incoming_utp, true);
    sp.set_bool(lt::settings_pack::enable_outgoing_tcp, true);
    sp.set_bool(lt::settings_pack::enable_incoming_tcp, true);
    sp.set_bool(lt::settings_pack::announce_to_all_trackers, true);
    sp.set_bool(lt::settings_pack::announce_to_all_tiers, true);
    sp.set_int(lt::settings_pack::connections_limit, 200);
    sp.set_int(lt::settings_pack::connection_speed, 40);
    sp.set_int(lt::settings_pack::torrent_connect_boost, 40);
    sp.set_int(lt::settings_pack::peer_connect_timeout, 10);
    sp.set_int(lt::settings_pack::handshake_timeout, 10);
    sp.set_int(lt::settings_pack::piece_timeout, 10);
    sp.set_int(lt::settings_pack::request_queue_time, 3);
    // A piece waits for its last block. When a peer sends nothing for 3 s
    // (default 60) and only its block is missing, another peer is asked: one
    // slow peer among many held up every piece the player waited for.
    sp.set_int(lt::settings_pack::request_timeout, 3);
    // By priority from the first piece on (the default picks 4 at random).
    sp.set_int(lt::settings_pack::initial_picker_threshold, 0);
    // A peer whose first connection failed is tried again after 15 s (not
    // 60): with few peers, waiting a minute is a minute of black screen.
    sp.set_int(lt::settings_pack::min_reconnect_time, 15);
    // Torrents start with every file unwanted until the app claims one. Just
    // after metadata arrives they look finished, and by default libtorrent
    // drops every seed then and waits min_reconnect_time to come back:
    // a stalled start on every stream. Keep those connections.
    sp.set_bool(lt::settings_pack::close_redundant_connections, false);
    sp.set_int(lt::settings_pack::max_out_request_queue, 1500);
    sp.set_int(lt::settings_pack::whole_pieces_threshold, 20);
    sp.set_int(lt::settings_pack::stop_tracker_timeout, 1);
    sp.set_int(lt::settings_pack::aio_threads, 4);
    sp.set_int(lt::settings_pack::hashing_threads, 2);
    sp.set_int(lt::settings_pack::out_enc_policy, lt::settings_pack::pe_enabled);
    sp.set_int(lt::settings_pack::in_enc_policy, lt::settings_pack::pe_enabled);
    sp.set_int(lt::settings_pack::allowed_enc_level, lt::settings_pack::pe_both);
    sp.set_str(lt::settings_pack::dht_bootstrap_nodes,
               "router.bittorrent.com:6881,dht.transmissionbt.com:6881,"
               "router.utorrent.com:6881,dht.libtorrent.org:25401,"
               "dht.aelitis.com:6881");
    std::int64_t port = int_of(c, "listen_port", 0);
    std::string listen = str_of(c, "listen_interfaces");
    if (listen.empty()) {
      std::string p = std::to_string(port);
      listen = test_mode ? "127.0.0.1:" + p : "0.0.0.0:" + p + ",[::]:" + p;
    }
    sp.set_str(lt::settings_pack::listen_interfaces, listen);
    if (test_mode) {
      sp.set_bool(lt::settings_pack::enable_dht, false);
      sp.set_bool(lt::settings_pack::enable_lsd, false);
      sp.set_bool(lt::settings_pack::enable_upnp, false);
      sp.set_bool(lt::settings_pack::enable_natpmp, false);
      sp.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
      // Behave like the stock libtorrent seeds out there, which drop a
      // peer that says it has nothing left to download.
      sp.set_bool(lt::settings_pack::close_redundant_connections, true);
    }
  }

  std::string ua = str_of(c, "user_agent");
  if (!ua.empty()) sp.set_str(lt::settings_pack::user_agent, ua);
  std::string out_if = str_of(c, "outgoing_interfaces", "\x01");
  if (out_if != "\x01") sp.set_str(lt::settings_pack::outgoing_interfaces, out_if);
  std::string boot = str_of(c, "dht_bootstrap_nodes");
  if (!boot.empty()) sp.set_str(lt::settings_pack::dht_bootstrap_nodes, boot);
  if (!test_mode) {
    set_bool("dht", lt::settings_pack::enable_dht);
    set_bool("lsd", lt::settings_pack::enable_lsd);
    set_bool("upnp", lt::settings_pack::enable_upnp);
    set_bool("natpmp", lt::settings_pack::enable_natpmp);
  }
  set_bool("utp", lt::settings_pack::enable_outgoing_utp);
  set_bool("utp", lt::settings_pack::enable_incoming_utp);
  set_bool("anonymous_mode", lt::settings_pack::anonymous_mode);
  set_int("connections_limit", lt::settings_pack::connections_limit);
  set_int("download_rate_limit", lt::settings_pack::download_rate_limit);
  set_int("upload_rate_limit", lt::settings_pack::upload_rate_limit);
}

// ----------------------------------------------------------------- server --

bool send_all(int fd, const char* data, std::size_t len) {
  while (len > 0) {
    std::int64_t n = sock_send(fd, data, len);
    if (n < 0) {
      if (interrupted()) continue;
      return false;
    }
    data += n;
    len -= static_cast<std::size_t>(n);
  }
  return true;
}

bool client_alive(int fd) {
  char c;
#if defined(_WIN32)
  if (sock_wait(fd, 0) <= 0) return true;  // nothing to read: still there
  return ::recv(KN_SOCK(fd), &c, 1, MSG_PEEK) > 0;  // 0: hung up, -1: reset
#else
  ssize_t n = ::recv(fd, &c, 1, MSG_PEEK | MSG_DONTWAIT);
  if (n == 0) return false;
  if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return false;
  return true;
#endif
}

struct Request {
  std::string method;
  std::string path;
  std::map<std::string, std::string> headers;  // lowercase keys
};

bool read_request(int fd, Request& req) {
  std::string buf;
  char chunk[2048];
  while (buf.find("\r\n\r\n") == std::string::npos) {
    if (buf.size() > 16384) return false;
    std::int64_t n = sock_recv(fd, chunk, sizeof(chunk));
    if (n < 0 && interrupted()) continue;
    if (n <= 0) return false;
    buf.append(chunk, static_cast<std::size_t>(n));
  }
  std::istringstream in(buf.substr(0, buf.find("\r\n\r\n")));
  std::string line;
  if (!std::getline(in, line)) return false;
  if (!line.empty() && line.back() == '\r') line.pop_back();
  std::istringstream rl(line);
  std::string version;
  rl >> req.method >> req.path >> version;
  if (req.method.empty() || req.path.empty()) return false;
  while (std::getline(in, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    auto colon = line.find(':');
    if (colon == std::string::npos) continue;
    std::string key = lower(line.substr(0, colon));
    std::string value = line.substr(colon + 1);
    value.erase(0, value.find_first_not_of(" \t"));
    req.headers[key] = value;
  }
  return true;
}

void send_status(int fd, const char* status, const std::string& extra = "") {
  std::string head = std::string("HTTP/1.1 ") + status +
                     "\r\nContent-Length: 0\r\nConnection: close\r\n" + extra + "\r\n";
  send_all(fd, head.data(), head.size());
}

// Parses "bytes=a-b" / "bytes=a-" / "bytes=-n". Returns false if unsatisfiable.
bool parse_range(const std::string& value, std::int64_t size, std::int64_t& start,
                 std::int64_t& end) {
  start = 0;
  end = size - 1;
  if (value.empty()) return true;
  std::string v = lower(value);
  if (v.rfind("bytes=", 0) != 0) return true;  // ignore unknown units
  v = v.substr(6);
  auto comma = v.find(',');
  if (comma != std::string::npos) v = v.substr(0, comma);  // first range only
  auto dash = v.find('-');
  if (dash == std::string::npos) return false;
  std::string a = v.substr(0, dash), b = v.substr(dash + 1);
  char* endp = nullptr;
  if (a.empty()) {
    std::int64_t n = std::strtoll(b.c_str(), &endp, 10);
    if (n <= 0) return false;
    start = std::max<std::int64_t>(0, size - n);
  } else {
    start = std::strtoll(a.c_str(), &endp, 10);
    if (!b.empty()) end = std::min<std::int64_t>(size - 1, std::strtoll(b.c_str(), &endp, 10));
  }
  return start >= 0 && start < size && start <= end;
}

struct Window {
  int first = -1;
  int last = -1;
  // The stretch after the deadlines, at raised priority (-1: none).
  int band_first = -1;
  int band_last = -1;
  std::uint32_t epoch = 0;
  steady::time_point issued{};
};

// Pieces of [from, to] still missing go back to the file's usual priority,
// except those in [keep_first, keep_last].
void unband(const lt::torrent_handle& h, const std::vector<std::uint8_t>& have, int from,
            int to, int keep_first, int keep_last) {
  for (int p = from; p <= to && from >= 0; ++p) {
    if ((p < keep_first || p > keep_last) && p < static_cast<int>(have.size()) &&
        !have[static_cast<std::size_t>(p)]) {
      h.piece_priority(lt::piece_index_t{p}, lt::default_priority);
    }
  }
}

void clear_window(kn_session* s, const Route& r, Window& w) {
  if (w.first < 0) return;
  lt::torrent_handle h;
  std::vector<std::uint8_t> have;
  {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->torrents.find(r.ih);
    if (it == s->torrents.end()) return;
    h = it->second.handle;
    have = it->second.have;
    ++it->second.window_epoch;
  }
  try {
    for (int p = w.first; p <= w.last; ++p) {
      if (p < static_cast<int>(have.size()) && !have[static_cast<std::size_t>(p)]) {
        h.reset_piece_deadline(lt::piece_index_t{p});
      }
    }
    unband(h, have, w.band_first, w.band_last, 0, -1);
  } catch (...) {
    // Torrent removed meanwhile.
  }
  w = Window{};
}

// Moves this connection's window to the first piece missing from `piece` on:
// a few urgent pieces (deadlines), and the stretch after them.
void move_window(kn_session* s, const Route& r, Window& w, int piece) {
  lt::torrent_handle h;
  std::vector<std::uint8_t> have;
  int plen = 0;
  std::uint32_t epoch = 0;
  {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->torrents.find(r.ih);
    if (it == s->torrents.end() || it->second.piece_len <= 0) return;
    h = it->second.handle;
    have = it->second.have;
    plen = it->second.piece_len;
    epoch = it->second.window_epoch;
  }
  auto missing = [&have](int p) {
    return p >= 0 && p < static_cast<int>(have.size()) && !have[static_cast<std::size_t>(p)];
  };
  auto pieces = [plen](std::int64_t bytes) {
    return static_cast<int>(std::max<std::int64_t>(1, (bytes + plen - 1) / plen));
  };
  int file_first = static_cast<int>(r.file_offset / plen);
  int file_last = static_cast<int>((r.file_offset + std::max<std::int64_t>(r.size, 1) - 1) / plen);
  int count = static_cast<int>(std::clamp<std::int64_t>(r.readahead / plen, 4, 512));
  // As far as the window goes ahead of the player: two read-aheads.
  int reach = std::min(file_last, piece + 2 * count - 1);
  int urgent = pieces(kUrgent);
  int first = piece;
  while (first <= reach && !missing(first)) ++first;
  int last = std::min(reach, first + urgent - 1);
  auto now = steady::now();
  bool fresh = w.first < 0 || first < w.first || first - w.first >= std::max(1, urgent / 8) ||
               now - w.issued > 2s || w.epoch != epoch;
  if (!fresh) return;
  int step = r.bitrate > 0
                 ? static_cast<int>(std::clamp<std::int64_t>(
                       static_cast<std::int64_t>(plen) * 1000 / r.bitrate, 20, 3000))
                 : 150;
  // In-order mode goes on after the urgent pieces by itself, but from the
  // file's first missing piece: on a resume, the part already watched. Then
  // it's off, and what comes next goes first by priority: soon, later, then
  // the rest (with a season pack's other downloads).
  bool gap = false;
  for (int p = file_first; p < first && !gap; ++p) gap = missing(p);
  int band_first = last + 1;
  int band_last = gap ? reach : last;
  int soon = last + pieces(kNext);
  try {
    for (int p = w.first; p >= 0 && p <= w.last; ++p) {
      if ((p < first || p > last) && missing(p)) h.reset_piece_deadline(lt::piece_index_t{p});
    }
    for (int p = first; p <= last; ++p) {
      if (missing(p)) h.set_piece_deadline(lt::piece_index_t{p}, (p - first) * step);
    }
    unband(h, have, w.band_first, w.band_last, first, band_last);
    for (int p = band_first; p <= band_last; ++p) {
      if (missing(p)) h.piece_priority(lt::piece_index_t{p}, p <= soon ? kSoon : kLater);
    }
    if (gap && first <= reach) {
      h.unset_flags(lt::torrent_flags::sequential_download);
    } else {
      h.set_flags(lt::torrent_flags::sequential_download);
    }
  } catch (...) {
    return;  // torrent removed meanwhile
  }
  w.band_first = band_first <= band_last ? band_first : -1;
  w.band_last = band_last;
  w.first = first;
  w.last = last;
  w.epoch = epoch;
  w.issued = now;
}

// What a reader needs next, block by block (16 KiB), shared between its
// connection's thread and libtorrent's.
struct Steer {
  std::mutex mu;
  std::condition_variable cv;
  bool asked = false;       // a pass is on its way
  std::int64_t from = -1;   // where the last pass started (torrent offset)
  std::int64_t ready = -1;  // the first byte after it that isn't on disk
};

// On libtorrent's thread: gets the missing blocks of [from, to) from the peers
// that will have them soonest, and returns the first byte from `from` on that
// isn't on disk yet.
//
// libtorrent hands out whole pieces: with 16 MiB pieces the block the player
// waits for can sit in a slow peer's queue while the other thousand arrive.
// A block somebody slow holds is asked of a fast peer as well.
std::int64_t steer_now(lt::aux::torrent& t, std::int64_t from, std::int64_t to) {
  using peer = lt::aux::peer_connection;
  if (!t.valid_metadata() || !t.are_files_checked() || t.is_seed() || t.upload_mode() ||
      t.is_paused()) {
    return from;
  }
  t.need_picker();
  auto& picker = t.picker();
  const std::int64_t plen = t.torrent_file().piece_length();
  const std::int64_t bs = t.block_size();
  auto block_at = [&](std::int64_t at) {
    return lt::piece_block{lt::piece_index_t{static_cast<int>(at / plen)},
                           static_cast<int>(at % plen / bs)};
  };
  auto next_block = [&](std::int64_t at) { return at / plen * plen + (at % plen / bs + 1) * bs; };

  std::int64_t ready = from;
  while (ready < to && picker.is_finished(block_at(ready))) {
    ready = std::min(next_block(ready), (ready / plen + 1) * plen);
  }
  if (ready >= to) return ready;

  struct Source {
    peer* c;
    double rate;           // bytes/s
    std::int64_t waiting;  // bytes it sends before a block asked now
    double eta(std::int64_t bytes) const { return static_cast<double>(waiting + bytes) / rate; }
  };
  std::vector<Source> sources;
  std::map<std::pair<int, int>, double> held;  // block -> seconds until it's here
  const lt::piece_block lo = block_at(ready), hi = block_at(to - 1);
  for (peer* c : t) {
    if (c->is_disconnecting()) continue;
    // (A peer that hasn't sent yet: a cautious guess, so it gets one to show.)
    const double rate = std::max<double>(c->statistics().download_payload_rate(), 4096);
    std::int64_t before = 0;
    for (const auto* q : {&c->download_queue(), &c->request_queue()}) {
      for (const auto& b : *q) {
        before += bs;
        if (b.timed_out || b.not_wanted || b.block < lo || hi < b.block) continue;
        auto key = std::make_pair(static_cast<int>(b.block.piece_index), b.block.block_index);
        const double eta = static_cast<double>(before) / rate;
        auto it = held.find(key);
        if (it == held.end() || eta < it->second) held[key] = eta;
      }
    }
    if (c->can_request_time_critical()) {
      sources.push_back({c, rate, static_cast<std::int64_t>(c->download_queue().size()) * bs});
    }
  }
  std::set<peer*> asked;
  for (std::int64_t at = ready; at < to && !sources.empty(); at = next_block(at)) {
    const lt::piece_block b = block_at(at);
    if (picker.is_downloaded(b)) continue;
    Source* best = nullptr;
    for (Source& c : sources) {
      if (!c.c->has_piece(b.piece_index) || (best != nullptr && best->eta(bs) <= c.eta(bs))) continue;
      auto has = [&](const std::vector<lt::aux::pending_block>& q) {
        return std::any_of(q.begin(), q.end(), [&](const auto& x) { return x.block == b; });
      };
      if (!has(c.c->download_queue()) && !has(c.c->request_queue())) best = &c;
    }
    if (best == nullptr) continue;
    const double eta = best->eta(bs);
    lt::aux::request_flags_t flags = peer::time_critical;
    if (picker.num_peers(b) > 0) {
      auto it = held.find({static_cast<int>(b.piece_index), b.block_index});
      const double theirs = it == held.end() ? 60 : it->second;
      if (picker.num_peers(b) >= 3 || theirs < eta * 1.5 + 1) continue;
      flags |= peer::busy;
    } else if (eta > 4) {
      break;  // everyone fast is busy with what comes before
    }
    if (!best->c->add_request(b, flags)) continue;
    best->waiting += bs;
    asked.insert(best->c);
  }
  for (peer* c : asked) c->send_block_requests();
  return ready;
}

// Asks for a pass over [from, to) (steer_now); at most one at a time.
void steer_blocks(const lt::torrent_handle& h, const std::shared_ptr<Steer>& st,
                  std::int64_t from, std::int64_t to) {
  std::shared_ptr<lt::aux::torrent> t = h.native_handle();
  if (!t) return;
  {
    std::lock_guard<std::mutex> lk(st->mu);
    if (st->asked) return;
    st->asked = true;
  }
  // (Weak: the torrent isn't kept alive past its session by a late pass.)
  std::weak_ptr<lt::aux::torrent> weak = t;
  boost::asio::post(t->session().get_context(), [weak, st, from, to] {
    std::int64_t ready = from;
    try {
      if (auto t = weak.lock()) ready = steer_now(*t, from, to);
    } catch (...) {
      // Its peers or the torrent went meanwhile: the next pass sees.
    }
    std::lock_guard<std::mutex> lk(st->mu);
    st->asked = false;
    st->from = from;
    st->ready = ready;
    st->cv.notify_all();
  });
}

// Waits until the byte at torrent offset `at` is on disk. Returns the end of
// what is there from it on: the piece's end, or less while the piece is still
// coming in (its hash is checked when it's whole; a bad one is fetched again,
// so what's kept is always right). -1 when the client left, the route closed,
// the torrent vanished or nothing arrived for a long time.
std::int64_t wait_bytes(kn_session* s, Route& r, Window& w, const std::shared_ptr<Steer>& st,
                        std::int64_t at, int plen, int fd) {
  const int piece = static_cast<int>(at / plen);
  const std::int64_t piece_end = static_cast<std::int64_t>(piece + 1) * plen;
  const std::int64_t file_end = r.file_offset + r.size;
  auto give_up = steady::now() + 180s;
  auto next_check = steady::now() + 250ms;
  for (;;) {
    lt::torrent_handle h;
    {
      std::lock_guard<std::mutex> lk(s->mu);
      auto it = s->torrents.find(r.ih);
      if (it == s->torrents.end()) return -1;
      const std::vector<std::uint8_t>& have = it->second.have;
      if (piece >= 0 && piece < static_cast<int>(have.size()) &&
          have[static_cast<std::size_t>(piece)]) {
        return piece_end;
      }
      h = it->second.handle;
    }
    if (s->stopping.load() || r.closed.load()) return -1;
    steer_blocks(h, st, at, std::min(file_end, at + kSteer));
    {
      std::unique_lock<std::mutex> lk(st->mu);
      if (st->ready <= at || st->from > at) st->cv.wait_for(lk, 100ms);
      if (st->from <= at && st->ready > at) return std::min(st->ready, piece_end);
    }
    std::this_thread::sleep_for(20ms);
    auto now = steady::now();
    if (now < next_check) continue;
    next_check = now + 250ms;
    if (!client_alive(fd) || now > give_up) return -1;
    move_window(s, r, w, piece);  // re-asserts deadlines every 2 s
  }
}

// A stream read found the file ending before `piece`, which the saved state
// said was here (the file was cut short or deleted since): re-check the
// torrent and count the piece missing until it comes in again.
bool stale_piece(kn_session* s, const Route& r, int piece) {
  lt::torrent_handle h;
  {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->torrents.find(r.ih);
    if (it == s->torrents.end()) return false;
    h = it->second.handle;
  }
  if (!recheck_stale(s, h, lt::errors::file_too_short)) return false;
  std::lock_guard<std::mutex> lk(s->mu);
  auto it = s->torrents.find(r.ih);
  if (it != s->torrents.end() && piece >= 0 &&
      piece < static_cast<int>(it->second.have.size())) {
    it->second.have[static_cast<std::size_t>(piece)] = 0;
  }
  return true;
}

std::map<std::string, std::string> headers_of(kn_session* s, const Route& r) {
  std::lock_guard<std::mutex> lk(s->mu);
  return r.headers;
}

// Sends all of it. A player that has enough (paused, a full buffer) takes no
// more for a while: the window keeps moving meanwhile, so what comes next is
// there when it reads on. False when the client left, or took nothing for a
// minute (it asks again when it wants more).
bool send_moving(kn_session* s, Route& r, Window& w, int piece, int fd, const char* data,
                 std::size_t len) {
  auto give_up = steady::now() + 60s;
  while (len > 0) {
    if (s->stopping.load() || r.closed.load()) return false;
    if (!sock_writable(fd, 500)) {
      if (!client_alive(fd) || steady::now() > give_up) return false;
      move_window(s, r, w, piece);
      continue;
    }
    std::int64_t n = sock_send_some(fd, data, len);
    if (n < 0) {
      if (interrupted() || would_block()) continue;
      return false;
    }
    data += n;
    len -= static_cast<std::size_t>(n);
    give_up = steady::now() + 60s;
  }
  return true;
}

void serve_stream(kn_session* s, int fd, const Request& req, std::shared_ptr<Route> r) {
  std::int64_t start = 0, end = 0;
  auto range_it = req.headers.find("range");
  bool ranged = range_it != req.headers.end();
  if (!parse_range(ranged ? range_it->second : "", r->size, start, end)) {
    send_status(fd, "416 Range Not Satisfiable",
                "Content-Range: bytes */" + std::to_string(r->size) + "\r\n");
    return;
  }
  std::ostringstream head;
  head << (ranged ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n")
       << "Content-Type: " << r->mime << "\r\n"
       << "Content-Length: " << (end - start + 1) << "\r\n"
       << "Accept-Ranges: bytes\r\n"
       << "Cache-Control: no-store\r\n"
       << "Connection: close\r\n";
  if (ranged) head << "Content-Range: bytes " << start << "-" << end << "/" << r->size << "\r\n";
  for (const auto& kv : headers_of(s, *r)) head << kv.first << ": " << kv.second << "\r\n";
  head << "\r\n";
  std::string hs = head.str();
  if (!send_all(fd, hs.data(), hs.size()) || req.method == "HEAD") return;

  int plen = 0;
  {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->torrents.find(r->ih);
    if (it == s->torrents.end()) return;
    plen = it->second.piece_len;
  }
  if (plen <= 0) return;

  r->connections.fetch_add(1);
  Window w;
  auto steer = std::make_shared<Steer>();
  int file_fd = -1;
  struct Cleanup {
    kn_session* s;
    Route* r;
    Window* w;
    int* fd;
    ~Cleanup() {
      if (*fd >= 0) file_close(*fd);
      clear_window(s, *r, *w);
      r->connections.fetch_sub(1);
    }
  } cleanup{s, r.get(), &w, &file_fd};
  std::vector<char> buf(256 * 1024);
  std::int64_t pos = start;
  bool ok = true;
  while (ok && pos <= end && !r->closed.load() && !s->stopping.load()) {
    int piece = static_cast<int>((r->file_offset + pos) / plen);
    r->position.store(pos);
    move_window(s, *r, w, piece);
    const std::int64_t ready = wait_bytes(s, *r, w, steer, r->file_offset + pos, plen, fd);
    if (ready < 0) break;
    if (file_fd < 0) {
      std::string path;
      {
        std::lock_guard<std::mutex> lk(s->mu);  // move_storage may repoint it
        path = r->disk_path;
      }
      file_fd = file_open(path);
      if (file_fd < 0) {
        push_log(s, "stream open failed: " + path + " " + last_error());
        // Gone though the torrent holds the piece (deleted since, or a cleared
        // cache): re-check, then wait for the piece to come in again.
        if (stale_piece(s, *r, piece)) continue;
        break;
      }
    }
    std::int64_t chunk_end = std::min(end + 1, ready - r->file_offset);
    while (pos < chunk_end) {
      std::size_t want = static_cast<std::size_t>(
          std::min<std::int64_t>(static_cast<std::int64_t>(buf.size()), chunk_end - pos));
      std::int64_t n = file_read(file_fd, buf.data(), want, pos);
      if (n < 0 && interrupted()) continue;
      if (n == 0 && stale_piece(s, *r, piece)) {
        // The file ends before a piece it was said to hold: re-checking;
        // wait for the piece to come in again.
        break;
      }
      if (n <= 0) {
        ok = false;
        break;
      }
      if (!send_moving(s, *r, w, piece, fd, buf.data(), static_cast<std::size_t>(n))) {
        ok = false;
        break;
      }
      pos += n;
    }
  }
}

void serve_file(kn_session* s, int fd, const Request& req, std::shared_ptr<Route> r) {
  std::int64_t size = file_size(r->disk_path);
  if (size < 0) {
    send_status(fd, "404 Not Found");
    return;
  }
  std::int64_t start = 0, end = 0;
  auto range_it = req.headers.find("range");
  bool ranged = range_it != req.headers.end();
  if (size == 0) {
    ranged = false;
    end = -1;
  } else if (!parse_range(ranged ? range_it->second : "", size, start, end)) {
    send_status(fd, "416 Range Not Satisfiable",
                "Content-Range: bytes */" + std::to_string(size) + "\r\n");
    return;
  }
  std::ostringstream head;
  head << (ranged ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n")
       << "Content-Type: " << r->mime << "\r\n"
       << "Content-Length: " << (end - start + 1) << "\r\n"
       << "Accept-Ranges: bytes\r\n"
       << "Connection: close\r\n";
  if (ranged) head << "Content-Range: bytes " << start << "-" << end << "/" << size << "\r\n";
  for (const auto& kv : headers_of(s, *r)) head << kv.first << ": " << kv.second << "\r\n";
  head << "\r\n";
  std::string hs = head.str();
  if (!send_all(fd, hs.data(), hs.size()) || req.method == "HEAD") return;
  int file_fd = file_open(r->disk_path);
  if (file_fd < 0) return;
  std::vector<char> buf(256 * 1024);
  std::int64_t pos = start;
  while (pos <= end && !r->closed.load()) {
    std::size_t want = static_cast<std::size_t>(
        std::min<std::int64_t>(static_cast<std::int64_t>(buf.size()), end + 1 - pos));
    std::int64_t n = file_read(file_fd, buf.data(), want, pos);
    if (n < 0 && interrupted()) continue;
    if (n <= 0 || !send_all(fd, buf.data(), static_cast<std::size_t>(n))) break;
    pos += n;
  }
  file_close(file_fd);
}

void handle_client(kn_session* s, int fd) {
  sock_timeouts(fd, 15, 60);
#if defined(__APPLE__)
  sock_option(fd, SOL_SOCKET, SO_NOSIGPIPE, 1);
#endif
  try {
    Request req;
    if (read_request(fd, req)) {
      if (req.method != "GET" && req.method != "HEAD") {
        send_status(fd, "405 Method Not Allowed", "Allow: GET, HEAD\r\n");
      } else {
        // /s/<token>/<name> or /f/<token>/<name>
        std::string path = req.path.substr(0, req.path.find('?'));
        std::shared_ptr<Route> route;
        if (path.size() > 3 && path[0] == '/' && (path[1] == 's' || path[1] == 'f') &&
            path[2] == '/') {
          std::string rest = path.substr(3);
          std::string token = rest.substr(0, rest.find('/'));
          std::lock_guard<std::mutex> lk(s->mu);
          auto it = s->routes.find(token);
          if (it != s->routes.end() && it->second->is_stream == (path[1] == 's')) route = it->second;
        }
        if (!route) {
          send_status(fd, "404 Not Found");
        } else if (route->is_stream) {
          serve_stream(s, fd, req, route);
        } else {
          serve_file(s, fd, req, route);
        }
      }
    }
  } catch (const std::exception& e) {
    push_log(s, std::string("http client: ") + e.what());
  }
  {
    std::lock_guard<std::mutex> lk(s->server_mu);
    s->client_fds.erase(fd);
  }
  sock_shutdown(fd);
  sock_close(fd);
  s->client_count.fetch_sub(1);
}

void accept_loop(kn_session* s) {
  while (!s->stopping.load()) {
    if (sock_wait(s->listen_fd, 250) <= 0) continue;
    int fd = static_cast<int>(::accept(KN_SOCK(s->listen_fd), nullptr, nullptr));
    if (fd < 0) continue;
    if (s->client_count.load() >= kMaxClients) {
      send_status(fd, "503 Service Unavailable");
      sock_close(fd);
      continue;
    }
    sock_option(fd, IPPROTO_TCP, TCP_NODELAY, 1);
    {
      std::lock_guard<std::mutex> lk(s->server_mu);
      s->client_fds.insert(fd);
    }
    s->client_count.fetch_add(1);
    try {
      std::thread(handle_client, s, fd).detach();
    } catch (...) {
      {
        std::lock_guard<std::mutex> lk(s->server_mu);
        s->client_fds.erase(fd);
      }
      sock_close(fd);
      s->client_count.fetch_sub(1);
    }
  }
}

int ensure_server(kn_session* s) {
  std::lock_guard<std::mutex> lk(s->server_mu);
  if (s->listen_fd >= 0) return s->port;
  int fd = static_cast<int>(::socket(AF_INET, SOCK_STREAM, 0));
  if (fd < 0) return 0;
#if !defined(_WIN32)  // (on Windows it would let others take the port)
  sock_option(fd, SOL_SOCKET, SO_REUSEADDR, 1);
#endif
  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  // Loopback in tests; all interfaces otherwise so a TV on the LAN can pull.
  addr.sin_addr.s_addr = htonl(s->test_mode ? INADDR_LOOPBACK : INADDR_ANY);
  addr.sin_port = 0;
  if (::bind(KN_SOCK(fd), reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
      ::listen(KN_SOCK(fd), 16) != 0) {
    sock_close(fd);
    return 0;
  }
  socklen_t len = sizeof(addr);
  ::getsockname(KN_SOCK(fd), reinterpret_cast<sockaddr*>(&addr), &len);
  s->listen_fd = fd;
  s->port = ntohs(addr.sin_port);
  s->accept_thread = std::thread(accept_loop, s);
  return s->port;
}

void stop_server(kn_session* s) {
  std::thread accept;
  {
    std::lock_guard<std::mutex> lk(s->server_mu);
    accept = std::move(s->accept_thread);
  }
  if (accept.joinable()) accept.join();  // no new clients after this
  // Detached client threads use `s`: wait for every one before it's freed.
  while (s->client_count.load() > 0) {
    {
      std::lock_guard<std::mutex> lk(s->server_mu);
      for (int fd : s->client_fds) sock_shutdown(fd);
    }
    s->piece_cv.notify_all();
    std::this_thread::sleep_for(20ms);
  }
  std::lock_guard<std::mutex> lk(s->server_mu);
  if (s->listen_fd >= 0) sock_close(s->listen_fd);
  s->listen_fd = -1;
}

Torrent* find_torrent(kn_session* s, const char* ih) {
  if (ih == nullptr) return nullptr;
  auto it = s->torrents.find(ih);
  return it == s->torrents.end() ? nullptr : &it->second;
}

lt::torrent_handle handle_of(kn_session* s, const char* ih) {
  std::lock_guard<std::mutex> lk(s->mu);
  Torrent* t = find_torrent(s, ih);
  return t ? t->handle : lt::torrent_handle{};
}

std::map<std::string, std::string> decode_headers(const uint8_t* data, int32_t len) {
  std::map<std::string, std::string> out;
  lt::error_code ec;
  lt::bdecode_node d = decode(data, len, ec);
  if (ec || d.type() != lt::bdecode_node::dict_t) return out;
  for (int i = 0; i < d.dict_size(); ++i) {
    auto kv = d.dict_at(i);
    if (kv.second.type() != lt::bdecode_node::string_t) continue;
    std::string key(kv.first), value(kv.second.string_value());
    // Header injection guard.
    if (key.find_first_of("\r\n:") != std::string::npos ||
        value.find_first_of("\r\n") != std::string::npos) {
      continue;
    }
    out[key] = value;
  }
  return out;
}

}  // namespace

// ================================================================== C API ==

extern "C" {

char* kn_version(void) {
  return dup_string(std::string("kinora-engine ") + kEngineVersion + " / libtorrent " +
                    lt::version());
}

void kn_free_string(char* s) { std::free(s); }

kn_session* kn_session_new(const uint8_t* config, int32_t config_len, char** error) {
  try {
#if defined(_WIN32)
    WSADATA wsa;
    ::WSAStartup(MAKEWORD(2, 2), &wsa);  // counted; the session's sockets need it
#else
    ::signal(SIGPIPE, SIG_IGN);
#endif
    lt::error_code ec;
    lt::bdecode_node c = decode(config, config_len, ec);
    if (ec || c.type() != lt::bdecode_node::dict_t) {
      if (error) *error = dup_string("invalid config");
      return nullptr;
    }
    const bool shared = int_of(c, "shared", 0) != 0;
    {
      std::lock_guard<std::mutex> lk(g_shared_mu);
      if (shared && g_shared != nullptr) {
        lt::settings_pack sp;
        apply_config(sp, c, false, g_shared->test_mode);
        g_shared->ses->apply_settings(std::move(sp));
        return g_shared;  // reattach after the UI was recreated
      }
    }
    auto s = std::make_unique<kn_session>();
    s->state_path = str_of(c, "state_path");
    s->resume_dir = str_of(c, "resume_dir");
    s->test_mode = int_of(c, "test_mode", 0) != 0;

    lt::session_params params;
    std::vector<char> state;
    if (!s->state_path.empty() && read_file(s->state_path, state) && !state.empty()) {
      try {
        params = lt::read_session_params(state, lt::session::save_dht_state);
      } catch (...) {
        params = lt::session_params{};
      }
    }
    lt::settings_pack sp;
    apply_config(sp, c, true, s->test_mode);
    params.settings = sp;
    params.disk_io_constructor = lt::posix_disk_io_constructor;  // no mmap on mobile
    s->ses = std::make_unique<lt::session>(std::move(params));
    if (s->test_mode) {
      // Tests' peers are on 127.0.0.1, which libtorrent leaves out of rate
      // limits (its local class): count every address as global, so a test
      // can slow a download down to see what it fetches first.
      lt::ip_filter classes;
      auto const both = (1u << static_cast<std::uint32_t>(lt::session::global_peer_class_id)) |
                        (1u << static_cast<std::uint32_t>(lt::session::tcp_peer_class_id));
      classes.add_rule(lt::address_v4::any(), lt::address_v4::broadcast(), both);
      s->ses->set_peer_class_filter(classes);
    }
    kn_session* raw = s.release();
    raw->alert_thread = std::thread(alert_loop, raw);
    if (shared) {
      std::lock_guard<std::mutex> lk(g_shared_mu);
      g_shared = raw;
    }
    return raw;
  } catch (const std::exception& e) {
    if (error) *error = dup_string(e.what());
    return nullptr;
  }
}

void kn_session_free(kn_session* s) {
  if (s == nullptr) return;
  {
    std::lock_guard<std::mutex> lk(g_shared_mu);
    if (g_shared == s) g_shared = nullptr;
  }
  try {
    std::vector<lt::torrent_handle> handles;
    {
      std::lock_guard<std::mutex> lk(s->mu);
      for (auto& kv : s->torrents) handles.push_back(kv.second.handle);
      for (auto& kv : s->routes) kv.second->closed.store(true);
    }
    for (auto& h : handles) {
      if (h.is_valid() && h.need_save_resume_data()) request_resume(s, h, true);
    }
    for (int i = 0; i < 150 && s->pending_resume.load() > 0; ++i) std::this_thread::sleep_for(20ms);
    kn_session_save_state(s);
    s->stopping.store(true);
    stop_server(s);
    if (s->alert_thread.joinable()) s->alert_thread.join();
    s->ses.reset();
  } catch (...) {
  }
  delete s;
}

int32_t kn_session_apply(kn_session* s, const uint8_t* config, int32_t config_len) {
  try {
    lt::error_code ec;
    lt::bdecode_node c = decode(config, config_len, ec);
    if (ec || c.type() != lt::bdecode_node::dict_t) return -1;
    lt::settings_pack sp;
    apply_config(sp, c, false, s->test_mode);
    s->ses->apply_settings(std::move(sp));
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_session_save_state(kn_session* s) {
  try {
    if (s->state_path.empty()) return -1;
    lt::session_params p = s->ses->session_state(lt::session::save_dht_state);
    std::vector<char> buf = lt::write_session_params_buf(p, lt::session::save_dht_state);
    return write_file_atomic(s->state_path, buf) ? 0 : -1;
  } catch (...) {
    return -1;
  }
}

int32_t kn_session_listen_port(kn_session* s) {
  try {
    return s->ses->listen_port();
  } catch (...) {
    return 0;
  }
}

int32_t kn_session_reopen_sockets(kn_session* s) {
  if (s == nullptr || !s->ses) return -1;
  try {
    s->ses->reopen_network_sockets();
    return 0;
  } catch (...) {
    return -1;
  }
}

char* kn_add(kn_session* s, const uint8_t* params, int32_t params_len) {
  try {
    lt::error_code ec;
    lt::bdecode_node p = decode(params, params_len, ec);
    if (ec || p.type() != lt::bdecode_node::dict_t) return dup_string(error_json("invalid params"));

    lt::add_torrent_params atp;
    bool have_params = false;
    std::string resume = str_of(p, "resume_path");
    std::vector<char> buf;
    if (!resume.empty() && read_file(resume, buf) && !buf.empty()) {
      lt::error_code rec;
      atp = lt::read_resume_data(buf, rec);
      have_params = !rec;
      // The resume file sits in today's app folder; its save path may not.
      if (have_params) atp.save_path = follow_container(atp.save_path, resume);
    }
    if (!have_params) {
      lt::bdecode_node torrent = p.dict_find_string("torrent");
      std::string magnet = str_of(p, "magnet");
      if (torrent) {
        lt::string_view bytes = torrent.string_value();
        atp = lt::load_torrent_buffer({bytes.data(), static_cast<std::ptrdiff_t>(bytes.size())});
      } else if (!magnet.empty()) {
        lt::error_code mec;
        atp = lt::parse_magnet_uri(magnet, mec);
        if (mec) return dup_string(error_json("invalid magnet: " + mec.message()));
      } else {
        return dup_string(error_json("magnet, torrent or resume_path required"));
      }
    }

    std::string save_path = str_of(p, "save_path");
    if (!save_path.empty() && (atp.save_path.empty() || int_of(p, "force_save_path", 0))) {
      atp.save_path = save_path;
    }
    if (atp.save_path.empty()) return dup_string(error_json("save_path required"));
    std::string name = str_of(p, "name");
    if (!name.empty() && atp.name.empty()) atp.name = name;

    if (lt::bdecode_node trackers = p.dict_find_list("trackers")) {
      for (int i = 0; i < trackers.list_size(); ++i) {
        std::string tr(trackers.list_string_value_at(i));
        if (tr.empty() || std::find(atp.trackers.begin(), atp.trackers.end(), tr) != atp.trackers.end()) continue;
        atp.trackers.push_back(tr);
        if (!atp.tracker_tiers.empty()) atp.tracker_tiers.push_back(0);
      }
    }
    if (lt::bdecode_node prio = p.dict_find_list("file_priorities")) {
      atp.file_priorities.clear();
      for (int i = 0; i < prio.list_size(); ++i) {
        auto v = static_cast<std::uint8_t>(std::clamp<std::int64_t>(prio.list_int_value_at(i), 0, 7));
        atp.file_priorities.push_back(lt::download_priority_t{v});
      }
    }
    if (lt::bdecode_node peers = p.dict_find_list("peers")) {
      for (int i = 0; i < peers.list_size(); ++i) {
        std::string ep(peers.list_string_value_at(i));
        auto colon = ep.find_last_of(':');
        if (colon == std::string::npos) continue;
        std::string host = ep.substr(0, colon);
        if (host.size() > 2 && host.front() == '[') host = host.substr(1, host.size() - 2);
        lt::error_code aec;
        auto addr = lt::make_address(host, aec);
        if (aec) continue;
        atp.peers.emplace_back(addr, static_cast<std::uint16_t>(std::atoi(ep.c_str() + colon + 1)));
      }
    }
    atp.flags &= ~lt::torrent_flags::auto_managed;
    atp.flags &= ~lt::torrent_flags::paused;
    if (int_of(p, "paused", 0)) atp.flags |= lt::torrent_flags::paused;
    if (int_of(p, "seed_mode", 0)) atp.flags |= lt::torrent_flags::seed_mode;
    if (int_of(p, "sequential", 0)) atp.flags |= lt::torrent_flags::sequential_download;
    // With priorities given, files past the list (packs bigger than it)
    // stay off too, not "normal".
    if (!atp.file_priorities.empty()) atp.flags |= lt::torrent_flags::default_dont_download;
    std::int64_t max_conn = int_of(p, "max_connections", -1);
    if (max_conn > 0) atp.max_connections = static_cast<int>(max_conn);
    std::int64_t dl = int_of(p, "download_limit", -1);
    if (dl >= 0) atp.download_limit = static_cast<int>(dl);
    std::int64_t ul = int_of(p, "upload_limit", -1);
    if (ul >= 0) atp.upload_limit = static_cast<int>(ul);

    lt::error_code aerr;
    lt::torrent_handle h = s->ses->add_torrent(std::move(atp), aerr);
    if (aerr || !h.is_valid()) return dup_string(error_json(aerr.message()));
    std::string ih = hex_of(h.info_hashes().get_best());
    auto ti = h.torrent_file();
    {
      std::lock_guard<std::mutex> lk(s->mu);
      Torrent& t = s->torrents[ih];
      bool fresh = !t.handle.is_valid();
      t.handle = h;
      t.ih = ih;
      s->by_handle[h] = ih;
      if (ti && (fresh || !t.ti)) {
        t.ti = ti;
        init_pieces(t, nullptr);
      }
    }
    if (ti) {
      // Every field (save path included): this cached status is what the
      // app reads until the next update, right after adding a torrent it
      // already had.
      lt::torrent_status st = h.status();
      std::lock_guard<std::mutex> lk(s->mu);
      Torrent& t = s->torrents[ih];
      init_pieces(t, &st.pieces);
      t.status_json = status_json(st, ih);
    }
    return dup_string("{\"ih\":\"" + ih + "\"}");
  } catch (const std::exception& e) {
    return dup_string(error_json(e.what()));
  }
}

int32_t kn_remove(kn_session* s, const char* ih, int32_t delete_files) {
  try {
    lt::torrent_handle h;
    {
      std::lock_guard<std::mutex> lk(s->mu);
      Torrent* t = find_torrent(s, ih);
      if (t == nullptr) return -1;
      h = t->handle;
      for (auto it = s->routes.begin(); it != s->routes.end();) {
        if (it->second->ih == ih) {
          it->second->closed.store(true);
          it = s->routes.erase(it);
        } else {
          ++it;
        }
      }
      s->by_handle.erase(h);
      s->torrents.erase(ih);
      push_event(s, std::string("{\"type\":\"removed\",\"ih\":\"") + ih + "\"}");
      s->piece_cv.notify_all();
    }
    s->ses->remove_torrent(h, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
    std::string rp = resume_path(s, ih);
    if (!rp.empty()) std::remove(rp.c_str());
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_pause(kn_session* s, const char* ih) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid()) return -1;
    h.pause(lt::torrent_handle::graceful_pause);
    request_resume(s, h, true);
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_resume(kn_session* s, const char* ih) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid()) return -1;
    if (h.status().errc) h.clear_error();  // e.g. disk was full, now freed
    h.resume();
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_set_file_priorities(kn_session* s, const char* ih, const int32_t* priorities,
                               int32_t count) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid() || priorities == nullptr || count < 0) return -1;
    std::vector<lt::download_priority_t> prio;
    prio.reserve(static_cast<std::size_t>(count));
    for (int i = 0; i < count; ++i) {
      prio.push_back(lt::download_priority_t{static_cast<std::uint8_t>(std::clamp(priorities[i], 0, 7))});
    }
    h.prioritize_files(prio);
    return 0;
  } catch (...) {
    return -1;
  }
}

char* kn_files(kn_session* s, const char* ih) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid()) return nullptr;
    auto ti = h.torrent_file();
    if (!ti) return nullptr;
    const lt::file_storage& fs = ti->layout();
    std::ostringstream o;
    o << "[";
    for (int i = 0; i < fs.num_files(); ++i) {
      lt::file_index_t fi{i};
      if (i) o << ",";
      o << "{\"index\":" << i << ",\"path\":" << json_escape(fs.file_path(fi))
        << ",\"size\":" << fs.file_size(fi) << ",\"offset\":" << fs.file_offset(fi)
        << ",\"pad\":" << ((fs.file_flags(fi) & lt::file_storage::flag_pad_file) ? "true" : "false")
        << "}";
    }
    o << "]";
    return dup_string(o.str());
  } catch (...) {
    return nullptr;
  }
}

char* kn_status_all(kn_session* s) {
  try {
    std::lock_guard<std::mutex> lk(s->mu);
    std::string out = "[";
    bool first = true;
    for (auto& kv : s->torrents) {
      if (kv.second.status_json.empty()) continue;
      if (!first) out += ",";
      out += kv.second.status_json;
      first = false;
    }
    out += "]";
    return dup_string(out);
  } catch (...) {
    return nullptr;
  }
}

char* kn_poll_events(kn_session* s) {
  try {
    std::deque<std::string> events;
    {
      std::lock_guard<std::mutex> lk(s->mu);
      events.swap(s->events);
    }
    std::string out = "[";
    for (std::size_t i = 0; i < events.size(); ++i) {
      if (i) out += ",";
      out += events[i];
    }
    out += "]";
    return dup_string(out);
  } catch (...) {
    return nullptr;
  }
}

int32_t kn_save_resume(kn_session* s, const char* ih) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid()) return -1;
    request_resume(s, h, false);
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_connect_peer(kn_session* s, const char* ih, const char* ip, int32_t port) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid() || ip == nullptr) return -1;
    lt::error_code ec;
    auto addr = lt::make_address(ip, ec);
    if (ec) return -1;
    h.connect_peer(lt::tcp::endpoint(addr, static_cast<std::uint16_t>(port)));
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_move_storage(kn_session* s, const char* ih, const char* path) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid() || path == nullptr || *path == '\0') return -1;
    h.move_storage(path, lt::move_flags_t::always_replace_files);
    return 0;
  } catch (...) {
    return -1;
  }
}

char* kn_file_progress(kn_session* s, const char* ih) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid() || !h.torrent_file()) return nullptr;
    std::vector<std::int64_t> done = h.file_progress(lt::torrent_handle::piece_granularity);
    std::string out = "[";
    for (std::size_t i = 0; i < done.size(); ++i) {
      if (i) out += ",";
      out += std::to_string(done[i]);
    }
    out += "]";
    return dup_string(out);
  } catch (...) {
    return nullptr;
  }
}

int32_t kn_server_port(kn_session* s) {
  try {
    return ensure_server(s);
  } catch (...) {
    return 0;
  }
}

char* kn_stream_open(kn_session* s, const char* ih, int32_t file_index, const uint8_t* opts,
                     int32_t opts_len) {
  try {
    lt::torrent_handle h = handle_of(s, ih);
    if (!h.is_valid()) return dup_string(error_json("unknown torrent"));
    auto ti = h.torrent_file();
    if (!ti) return dup_string(error_json("no_metadata"));
    const lt::file_storage& fs = ti->layout();
    if (file_index < 0 || file_index >= fs.num_files()) return dup_string(error_json("bad file index"));
    lt::file_index_t fi{file_index};

    auto prio = h.get_file_priorities();
    if (static_cast<std::size_t>(file_index) < prio.size() &&
        prio[static_cast<std::size_t>(file_index)] == lt::dont_download) {
      prio[static_cast<std::size_t>(file_index)] = lt::default_priority;
      h.prioritize_files(prio);
    }

    auto route = std::make_shared<Route>();
    route->is_stream = true;
    route->token = random_token();
    route->ih = ih;
    route->file_index = file_index;
    route->file_offset = fs.file_offset(fi);
    route->size = fs.file_size(fi);
    lt::torrent_status st = h.status();
    route->disk_path = h.get_renamed_files().file_path(fs, fi, st.save_path);
    std::string rel = fs.file_path(fi);
    route->mime = mime_for(rel);
    route->path = "/s/" + route->token + "/" + url_leaf(rel);

    lt::error_code ec;
    lt::bdecode_node o = decode(opts, opts_len, ec);
    if (!ec && o.type() == lt::bdecode_node::dict_t) {
      route->bitrate = std::max<std::int64_t>(0, int_of(o, "bitrate", 0));
      std::int64_t secs = int_of(o, "readahead_secs", 180);
      if (route->bitrate > 0) route->readahead = route->bitrate * secs;
    }
    route->readahead = std::clamp(route->readahead, kMinReadahead, kMaxReadahead);

    // Only the first piece until the player asks (serve_stream): with big
    // pieces (16 MiB in some season packs) two at each end was 64 MiB before
    // anything could play. A player that needs the index at the end asks.
    int plen = ti->piece_length();
    lt::piece_index_t first{static_cast<int>(route->file_offset / plen)};
    if (!h.have_piece(first)) h.set_piece_deadline(first, 0);
    // Keep buffering while it plays: past the urgent pieces, download in
    // order (rarest-first would spend the bandwidth all over the file, and
    // playback would stall at the window's edge).
    h.set_flags(lt::torrent_flags::sequential_download);
    {
      std::lock_guard<std::mutex> lk(s->mu);
      Torrent* t = find_torrent(s, ih);
      if (t != nullptr && t->have.empty()) {
        t->ti = ti;
        lt::torrent_status full = h.status(lt::torrent_handle::query_pieces);
        init_pieces(*t, &full.pieces);
      }
      s->routes[route->token] = route;
    }
    if (ensure_server(s) == 0) return dup_string(error_json("server failed to start"));
    return dup_string("{\"token\":\"" + route->token + "\",\"path\":" + json_escape(route->path) +
                      ",\"size\":" + std::to_string(route->size) + "}");
  } catch (const std::exception& e) {
    return dup_string(error_json(e.what()));
  }
}

int32_t kn_stream_close(kn_session* s, const char* token) { return kn_route_close(s, token); }

char* kn_stream_stats(kn_session* s, const char* token) {
  try {
    std::ostringstream o;
    lt::torrent_handle h;
    std::int64_t frontier = -1;
    {
      std::lock_guard<std::mutex> lk(s->mu);
      auto it = s->routes.find(token ? token : "");
      if (it == s->routes.end() || !it->second->is_stream) return nullptr;
      const Route& r = *it->second;
      Torrent* t = find_torrent(s, r.ih.c_str());
      if (t == nullptr || t->piece_len <= 0) return nullptr;
      std::int64_t plen = t->piece_len;
      std::int64_t file_end = r.file_offset + r.size;
      std::int64_t have_bytes = 0;
      for (std::int64_t p = r.file_offset / plen; p * plen < file_end && p < static_cast<std::int64_t>(t->have.size()); ++p) {
        if (!t->have[static_cast<std::size_t>(p)]) continue;
        std::int64_t a = std::max(p * plen, r.file_offset), b = std::min((p + 1) * plen, file_end);
        have_bytes += b - a;
      }
      std::int64_t pos = r.position.load();
      std::int64_t abs = r.file_offset + pos;
      std::int64_t p = abs / plen;
      while (p < static_cast<std::int64_t>(t->have.size()) && p * plen < file_end && t->have[static_cast<std::size_t>(p)]) ++p;
      std::int64_t ahead = std::max<std::int64_t>(0, std::min(p * plen, file_end) - abs);
      // Only while short of data: the query waits on libtorrent's thread
      // and is called from the UI thread every second.
      if (ahead < std::max<std::int64_t>(std::int64_t{8} << 20, plen) && p * plen < file_end &&
          p < static_cast<std::int64_t>(t->have.size())) {
        frontier = p;
        h = t->handle;
      }
      o << "{\"size\":" << r.size << ",\"have_bytes\":" << have_bytes << ",\"buffered_ahead\":" << ahead
        << ",\"position\":" << pos << ",\"connections\":" << r.connections.load()
        << ",\"piece_len\":" << plen;
    }
    // Bytes already in for the piece the player waits on: with big pieces
    // (up to 16 MiB) nothing is ready until it's whole, but this moves.
    // Asked outside the lock: it waits on libtorrent's thread.
    std::int64_t partial = 0;
    if (frontier >= 0 && h.is_valid()) {
      for (const auto& q : h.get_download_queue()) {
        if (static_cast<std::int64_t>(static_cast<int>(q.piece_index)) != frontier) continue;
        partial = static_cast<std::int64_t>(q.finished + q.writing) * lt::default_block_size;
        break;
      }
    }
    o << ",\"next_piece_bytes\":" << partial << "}";
    return dup_string(o.str());
  } catch (...) {
    return nullptr;
  }
}

char* kn_serve_file(kn_session* s, const char* path, const char* mime) {
  try {
    if (path == nullptr) return dup_string(error_json("path required"));
    auto route = std::make_shared<Route>();
    route->token = random_token();
    route->disk_path = path;
    route->mime = (mime && *mime) ? std::string(mime) : mime_for(path);
    route->path = "/f/" + route->token + "/" + url_leaf(path);
    {
      std::lock_guard<std::mutex> lk(s->mu);
      s->routes[route->token] = route;
    }
    if (ensure_server(s) == 0) return dup_string(error_json("server failed to start"));
    return dup_string("{\"token\":\"" + route->token + "\",\"path\":" + json_escape(route->path) + "}");
  } catch (const std::exception& e) {
    return dup_string(error_json(e.what()));
  }
}

int32_t kn_route_headers(kn_session* s, const char* token, const uint8_t* headers,
                         int32_t headers_len) {
  try {
    auto parsed = decode_headers(headers, headers_len);
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->routes.find(token ? token : "");
    if (it == s->routes.end()) return -1;
    it->second->headers = std::move(parsed);
    return 0;
  } catch (...) {
    return -1;
  }
}

int32_t kn_route_close(kn_session* s, const char* token) {
  try {
    std::lock_guard<std::mutex> lk(s->mu);
    auto it = s->routes.find(token ? token : "");
    if (it == s->routes.end()) return -1;
    it->second->closed.store(true);
    s->routes.erase(it);
    s->piece_cv.notify_all();
    return 0;
  } catch (...) {
    return -1;
  }
}

}  // extern "C"
