// cleona_webrtc.cc — the WebRTC door's browser stack behind
// include/cleona_webrtc.h (D-176 (2); S461 E-20 "g-8 b", E-24 "g-13 a,
// g-14 b"; S462 E-3).
//
// ── TWO FORMS ───────────────────────────────────────────────────────────
//
// Without CLEONA_WEBRTC_WITH_LIBWEBRTC this builds the skeleton: it answers
// cleona_webrtc_stack() == 0 and opens no session, so the Dart side
// (lib/core/link_io/webrtc_door_ffi.dart) treats it as missing. Android
// x86_64 (no prebuilt libwebrtc), macOS and iOS build that form until their
// own stage links libwebrtc in, each with its build evidence (CLAUDE.md
// rule 14 M-7).
//
// With it (Linux x86_64, S462 stage 1; Android arm64-v8a and Windows x86_64,
// stage 2 — the code is the same, only the defines differ) this is the glue onto libwebrtc
// m160.8195.0.1 (scripts/fetch-libwebrtc.sh). One Session per handle, every
// object of it on the stack's one network thread:
//
//   DartSocket          an AsyncPacketSocket with no socket under it: what
//                       libwebrtc sends goes to the event callback (kind 1),
//                       what Dart received from the peer comes in through
//                       cleona_webrtc_session_input. The UDP socket stays in
//                       Dart, behind the door's STUN gate
//                       (mycelium/lib/webrtc_door_ice.dart).
//   OneNetwork +        the one network and the one host candidate of the
//   SocketFactory       session — no interface enumeration, no STUN or TURN
//                       server, no TCP, no relay: no packet but to the peer.
//   P2PTransportChannel full ICE with the credentials the caller and the
//                       door derived from the door key (no SDP, no broker);
//                       controlling on the caller, controlled on the door.
//                       Its checks and consent checks run exactly as
//                       libwebrtc ships them (G-13 a: about every 2.5 s each
//                       way while the pair stands) — no interval is set here.
//   DtlsTransport       DTLS 1.2. The caller pins the door's certificate by
//                       the SHA-256 fingerprint of the entry. The door learns
//                       the caller's certificate in the handshake
//                       (LearningAdapter below): the door proof in the first
//                       data channel message authenticates the caller, as on
//                       the door on 443.
//   DcSctpTransport     SCTP over DTLS, ports 5000/5000. One data channel,
//                       opened in-band with DCEP (RFC 8832) as a browser does:
//                       the caller (DTLS client, even stream id) sends
//                       DATA_CHANNEL_OPEN, the door answers DATA_CHANNEL_ACK.
//                       Binary, reliable, ordered.
//
// Events: kind 3 (opened) on the caller when the ACK arrives, on the door
// when the OPEN arrives; kind 2 per binary message; kind 4 exactly once when
// ICE fails or closes, DTLS fails or closes, SCTP closes, or the session is
// closed — nothing follows it.

#include "cleona_webrtc.h"

#include <cstdlib>
#include <cstring>

#ifdef CLEONA_WEBRTC_WITH_LIBWEBRTC

#include <atomic>
#include <cerrno>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "api/candidate.h"
#include "api/crypto/crypto_options.h"
#include "api/dtls_transport_interface.h"
#include "api/environment/environment.h"
#include "api/environment/environment_factory.h"
#include "api/ice_transport_interface.h"
#include "api/make_ref_counted.h"
#include "api/packet_socket_factory.h"
#include "api/priority.h"
#include "api/sctp_transport_interface.h"
#include "api/task_queue/pending_task_safety_flag.h"
#include "api/transport/data_channel_transport_interface.h"
#include "api/transport/enums.h"
#include "api/units/timestamp.h"
#include "media/sctp/dcsctp_transport.h"
#include "p2p/base/default_ice_transport_factory.h"
#include "p2p/base/p2p_transport_channel.h"
#include "p2p/base/port_allocator.h"
#include "p2p/base/transport_description.h"
#include "p2p/client/basic_port_allocator.h"
#include "p2p/dtls/dtls_transport.h"
#include "rtc_base/async_packet_socket.h"
#include "rtc_base/buffer.h"
#include "rtc_base/copy_on_write_buffer.h"
#include "rtc_base/ip_address.h"
#include "rtc_base/logging.h"
#include "rtc_base/network.h"
#include "rtc_base/network/received_packet.h"
#include "rtc_base/network/sent_packet.h"
#include "rtc_base/rtc_certificate.h"
#include "rtc_base/rtc_certificate_generator.h"
#include "rtc_base/socket_address.h"
#include "rtc_base/ssl_certificate.h"
#include "rtc_base/ssl_identity.h"
#include "rtc_base/ssl_stream_adapter.h"
#include "rtc_base/stream.h"
#include "rtc_base/thread.h"
#include "rtc_base/time_utils.h"

namespace {

constexpr int kComponent = 1;  // ICE_CANDIDATE_COMPONENT_RTP
constexpr size_t kEarlyAtMost = 64;
// DCEP (RFC 8832 §5).
constexpr uint8_t kDcepOpen = 0x03;
constexpr uint8_t kDcepAck = 0x02;
constexpr uint8_t kDcepReliable = 0x00;
constexpr char kChannelLabel[] = "data";

// ── The stack: one network thread and one environment per process ──────

struct Stack {
  std::unique_ptr<webrtc::Thread> thread;
  webrtc::Environment env;
};

Stack& TheStack() {
  static Stack* stack = [] {
    // The library logs to stderr; a door that runs for weeks writes only
    // what goes wrong (warnings and errors), never the chatty INFO default.
    webrtc::LoggingConfig logging;
    logging.set_min_severity(webrtc::LS_WARNING);
    logging.set_debug_severity(webrtc::LS_WARNING);
    webrtc::InitializeLogging(std::move(logging));
    auto thread = webrtc::Thread::Create();
    thread->SetName("cleona-webrtc", nullptr);
    thread->Start();
    return new Stack{std::move(thread), webrtc::CreateEnvironment()};
  }();
  return *stack;
}

void Emit(cleona_webrtc_event_fn fn, int64_t handle, int32_t kind,
          const uint8_t* data, size_t len) {
  if (fn == nullptr) return;
  uint8_t* copy = nullptr;
  if (len > 0) {
    copy = static_cast<uint8_t*>(std::malloc(len));
    if (copy == nullptr) return;
    std::memcpy(copy, data, len);
  }
  fn(handle, kind, copy, static_cast<int32_t>(len));
}

// "ip:port", "[ip]:port" or "ip6:port" (the last colon separates the port).
bool ParseAddress(const char* text, webrtc::SocketAddress* out) {
  if (text == nullptr) return false;
  std::string s(text);
  size_t colon = s.rfind(':');
  if (colon == std::string::npos || colon + 1 >= s.size()) return false;
  std::string host = s.substr(0, colon);
  if (host.size() >= 2 && host.front() == '[' && host.back() == ']') {
    host = host.substr(1, host.size() - 2);
  }
  // By hand: glibc >= 2.38 headers turn atoi/strtol into __isoc23_strtol,
  // which would tie the library to that glibc (the baseline is 2.34).
  int port = 0;
  for (size_t i = colon + 1; i < s.size(); i++) {
    if (s[i] < '0' || s[i] > '9' || port > 65535) return false;
    port = port * 10 + (s[i] - '0');
  }
  if (port <= 0 || port > 65535) return false;
  webrtc::IPAddress ip;
  if (!webrtc::IPFromString(host, &ip)) return false;
  *out = webrtc::SocketAddress(ip, port);
  return true;
}

class Session;

// ── DartSocket: the session's datagram path, owned by libwebrtc's port ──

class DartSocket : public webrtc::AsyncPacketSocket {
 public:
  DartSocket(Session* session, const webrtc::SocketAddress& local)
      : session_(session), local_(local) {}
  ~DartSocket() override;

  void Detach() { session_ = nullptr; }
  void Deliver(std::span<const uint8_t> data,
               const webrtc::SocketAddress& from) {
    NotifyPacketReceived(webrtc::ReceivedIpPacket(
        data, from, webrtc::Timestamp::Micros(webrtc::TimeMicros())));
  }

  webrtc::SocketAddress GetLocalAddress() const override { return local_; }
  webrtc::SocketAddress GetRemoteAddress() const override {
    return webrtc::SocketAddress();
  }
  int Send(const void*, size_t,
           const webrtc::AsyncSocketPacketOptions&) override {
    error_ = ENOTCONN;
    return -1;
  }
  int SendTo(const void* data, size_t len, const webrtc::SocketAddress& to,
             const webrtc::AsyncSocketPacketOptions& options) override;
  int Close() override {
    state_ = STATE_CLOSED;
    return 0;
  }
  State GetState() const override { return state_; }
  int GetOption(webrtc::Socket::Option, int*) override { return -1; }
  int SetOption(webrtc::Socket::Option, int) override { return 0; }
  int GetError() const override { return error_; }
  void SetError(int error) override { error_ = error; }

 private:
  Session* session_;
  const webrtc::SocketAddress local_;
  State state_ = STATE_BOUND;
  int error_ = 0;
};

// ── The one network of a session ────────────────────────────────────────

class OneNetwork : public webrtc::NetworkManager {
 public:
  explicit OneNetwork(const webrtc::IPAddress& ip)
      : network_("cleona", "cleona",
                 webrtc::TruncateIP(ip, ip.family() == AF_INET6 ? 64 : 24),
                 ip.family() == AF_INET6 ? 64 : 24,
                 webrtc::ADAPTER_TYPE_ETHERNET) {
    network_.AddIP(ip);
  }
  void StartUpdating() override {
    webrtc::Thread::Current()->PostTask(
        webrtc::SafeTask(safety_.flag(), [this] { NotifyNetworksChanged(); }));
  }
  void StopUpdating() override {}
  std::vector<const webrtc::Network*> GetNetworks() const override {
    return {&network_};
  }
  std::vector<const webrtc::Network*> GetAnyAddressNetworks() override {
    return {};
  }

 private:
  webrtc::Network network_;
  webrtc::ScopedTaskSafety safety_;
};

// ── The socket factory: exactly one UDP socket, the DartSocket ───────────

class SocketFactory : public webrtc::PacketSocketFactory {
 public:
  explicit SocketFactory(Session* session) : session_(session) {}
  std::unique_ptr<webrtc::AsyncPacketSocket> CreateUdpSocket(
      const webrtc::Environment&, const webrtc::SocketAddress&, uint16_t,
      uint16_t) override;
  std::unique_ptr<webrtc::AsyncListenSocket> CreateServerTcpSocket(
      const webrtc::Environment&, const webrtc::SocketAddress&, uint16_t,
      uint16_t, int) override {
    return nullptr;
  }
  std::unique_ptr<webrtc::AsyncPacketSocket> CreateClientTcpSocket(
      const webrtc::Environment&, const webrtc::SocketAddress&,
      const webrtc::SocketAddress&, const webrtc::revive::ProxyInfo&,
      const std::string&, const webrtc::PacketSocketTcpOptions&) override {
    return nullptr;
  }
  std::unique_ptr<webrtc::AsyncDnsResolverInterface> CreateAsyncDnsResolver()
      override {
    return nullptr;
  }

 private:
  Session* session_;
};

// ── The door's DTLS: learn the caller's certificate in the handshake ─────
//
// libwebrtc verifies the peer certificate against a digest that signalling
// delivered. The door has no signalling: it accepts the certificate the
// caller shows and pins that one for the rest of the session — the caller
// is authenticated by the door proof in its first message, not by its
// certificate (D-176 (2)). The real adapter defers verification while no
// digest is set ("waiting to verify"), so the door sets the digest of the
// certificate it just received; the adapter then verifies and opens as it
// always does. Nothing of the handshake on the wire changes.

class WatchStream : public webrtc::StreamInterface {
 public:
  explicit WatchStream(std::unique_ptr<webrtc::StreamInterface> inner)
      : inner_(std::move(inner)) {
    inner_->SetEventCallback([this](int events, int err) {
      FireEvent(events, err);
      if (after_) after_();
    });
  }
  void SetAfter(std::function<void()> after) { after_ = std::move(after); }

  webrtc::StreamState GetState() const override { return inner_->GetState(); }
  webrtc::StreamResult Read(std::span<uint8_t> buffer, size_t& read,
                            int& error) override {
    return inner_->Read(buffer, read, error);
  }
  webrtc::StreamResult Write(std::span<const uint8_t> data, size_t& written,
                             int& error) override {
    return inner_->Write(data, written, error);
  }
  void Close() override { inner_->Close(); }
  bool Flush() override { return inner_->Flush(); }

 private:
  std::unique_ptr<webrtc::StreamInterface> inner_;
  std::function<void()> after_;
};

class LearningAdapter : public webrtc::SSLStreamAdapter {
 public:
  LearningAdapter(
      const webrtc::Environment& env,
      std::unique_ptr<webrtc::StreamInterface> stream,
      absl::AnyInvocable<void(webrtc::SSLHandshakeError)> handshake_error) {
    auto watch = std::make_unique<WatchStream>(std::move(stream));
    WatchStream* w = watch.get();
    inner_ = webrtc::SSLStreamAdapter::Create(env, std::move(watch),
                                              std::move(handshake_error));
    inner_->SetEventCallback(
        [this](int events, int err) { FireEvent(events, err); });
    w->SetAfter([this] { Learn(); });
  }

  // The digest DtlsTransport passes is a placeholder; the real one is
  // learned from the handshake.
  webrtc::SSLPeerCertificateDigestError SetPeerCertificateDigest(
      absl::string_view, std::span<const uint8_t>) override {
    return webrtc::SSLPeerCertificateDigestError::NONE;
  }

  void SetIdentity(std::unique_ptr<webrtc::SSLIdentity> identity) override {
    inner_->SetIdentity(std::move(identity));
  }
  webrtc::SSLIdentity* GetIdentityForTesting() const override {
    return inner_->GetIdentityForTesting();
  }
  void SetServerRole(webrtc::SSLRole role) override {
    inner_->SetServerRole(role);
  }
  void SetMode(webrtc::SSLMode mode) override { inner_->SetMode(mode); }
  void SetMaxProtocolVersion(webrtc::SSLProtocolVersion version) override {
    inner_->SetMaxProtocolVersion(version);
  }
  void SetInitialRetransmissionTimeout(int timeout_ms) override {
    inner_->SetInitialRetransmissionTimeout(timeout_ms);
  }
  void UpdateRetransmissionTimeout(int timeout_ms) override {
    inner_->UpdateRetransmissionTimeout(timeout_ms);
  }
  void SetMTU(int mtu) override { inner_->SetMTU(mtu); }
  int StartSSL() override { return inner_->StartSSL(); }
  std::unique_ptr<webrtc::SSLCertChain> GetPeerSSLCertChain() const override {
    return inner_->GetPeerSSLCertChain();
  }
  bool GetSslCipherSuite(int* cipher_suite) const override {
    return inner_->GetSslCipherSuite(cipher_suite);
  }
  std::optional<absl::string_view> GetTlsCipherSuiteName() const override {
    return inner_->GetTlsCipherSuiteName();
  }
  webrtc::SSLProtocolVersion GetSslVersion() const override {
    return inner_->GetSslVersion();
  }
  bool GetSslVersionBytes(int* version) const override {
    return inner_->GetSslVersionBytes(version);
  }
  bool AppendSrtpKeyingMaterial(
      webrtc::ZeroOnFreeBuffer<uint8_t>& keying_material) override {
    return inner_->AppendSrtpKeyingMaterial(keying_material);
  }
  uint16_t GetPeerSignatureAlgorithm() const override {
    return inner_->GetPeerSignatureAlgorithm();
  }
  bool SetDtlsSrtpCryptoSuites(const std::vector<int>& suites) override {
    return inner_->SetDtlsSrtpCryptoSuites(suites);
  }
  bool GetDtlsSrtpCryptoSuite(int* suite) const override {
    return inner_->GetDtlsSrtpCryptoSuite(suite);
  }
  bool IsTlsConnected() override { return inner_->IsTlsConnected(); }
  int GetRetransmissionCount() const override {
    return inner_->GetRetransmissionCount();
  }
  bool SetSslGroupIds(const std::vector<uint16_t>& group_ids) override {
    return inner_->SetSslGroupIds(group_ids);
  }
  uint16_t GetSslGroupId() const override { return inner_->GetSslGroupId(); }

  webrtc::StreamState GetState() const override { return inner_->GetState(); }
  webrtc::StreamResult Read(std::span<uint8_t> buffer, size_t& read,
                            int& error) override {
    return inner_->Read(buffer, read, error);
  }
  webrtc::StreamResult Write(std::span<const uint8_t> data, size_t& written,
                             int& error) override {
    return inner_->Write(data, written, error);
  }
  void Close() override { inner_->Close(); }
  bool Flush() override { return inner_->Flush(); }

 private:
  void Learn() {
    if (learned_ || !inner_) return;
    std::unique_ptr<webrtc::SSLCertChain> chain = inner_->GetPeerSSLCertChain();
    if (!chain || chain->GetSize() == 0) return;
    // ComputeDigest writes into the buffer's CAPACITY and refuses (false)
    // when it is below the digest size (boringssl_certificate.cc
    // `digest.capacity() < EVP_MD_size(md)`); a default Buffer has capacity
    // 0. 64 B = EVP_MAX_MD_SIZE, as OpenSSLStreamAdapter's own
    // VerifyPeerCertificate allocates it (S462 RCA: without it the door
    // never learned the digest, stayed "waiting to verify" and read nothing).
    webrtc::Buffer digest = webrtc::Buffer::CreateWithCapacity(64);
    learned_ = true;
    if (!chain->Get(0).ComputeDigest("sha-256", digest)) {
      RTC_LOG(LS_WARNING) << "WebRTC door: digest of the caller certificate "
                             "not computed; the session cannot open";
      return;
    }
    const webrtc::SSLPeerCertificateDigestError e =
        inner_->SetPeerCertificateDigest(
            "sha-256", std::span<const uint8_t>(digest.data(), digest.size()));
    if (e != webrtc::SSLPeerCertificateDigestError::NONE) {
      RTC_LOG(LS_WARNING) << "WebRTC door: caller certificate digest refused ("
                          << static_cast<int>(e) << ")";
    }
  }

  std::unique_ptr<webrtc::SSLStreamAdapter> inner_;
  bool learned_ = false;
};

// ── One session ──────────────────────────────────────────────────────────

class Session : public webrtc::DataChannelSink,
                public std::enable_shared_from_this<Session> {
 public:
  Session(int64_t handle, bool door, cleona_webrtc_event_fn fn)
      : handle_(handle), door_(door), fn_(fn) {}

  // On the network thread. False when the parameters do not make a session.
  bool Start(const std::string& local_ufrag, const std::string& local_pwd,
             const std::string& remote_ufrag, const std::string& remote_pwd,
             const webrtc::SocketAddress& local,
             const webrtc::SocketAddress& remote,
             webrtc::scoped_refptr<webrtc::RTCCertificate> certificate,
             const std::vector<uint8_t>& remote_fingerprint);

  // A datagram from the peer (network thread).
  void Input(std::vector<uint8_t> datagram) {
    if (ended_) return;
    if (socket_ == nullptr) {
      if (early_.size() < kEarlyAtMost) early_.push_back(std::move(datagram));
      return;
    }
    socket_->Deliver(datagram, remote_);
  }

  // A datagram for the peer, from libwebrtc (network thread).
  void Out(const void* data, size_t len) {
    if (ended_) return;
    Emit(fn_, handle_, CLEONA_WEBRTC_EV_OUT, static_cast<const uint8_t*>(data),
         len);
  }

  int Send(std::span<const uint8_t> message) {
    if (ended_ || !opened_ || sid_ < 0 || !sctp_) return -1;
    webrtc::SendDataParams params;
    params.type = webrtc::DataMessageType::kBinary;
    params.ordered = true;
    webrtc::RTCError e = sctp_->SendData(
        sid_, params, webrtc::CopyOnWriteBuffer(message));
    return e.ok() ? 0 : -1;
  }

  // Ends the session once: CLEONA_WEBRTC_EV_CLOSED, then nothing. The
  // objects go in a task of their own — End may be called from inside one
  // of their callbacks.
  void End() {
    if (ended_) return;
    ended_ = true;
    Emit(fn_, handle_, CLEONA_WEBRTC_EV_CLOSED, nullptr, 0);
    std::shared_ptr<Session> self = shared_from_this();
    TheStack().thread->PostTask([self] { self->Teardown(); });
  }

  void SocketCreated(DartSocket* socket) {
    socket_ = socket;
    if (early_.empty()) return;
    // Delivered after the port that owns the socket has subscribed to it.
    std::weak_ptr<Session> weak = weak_from_this();
    TheStack().thread->PostTask([weak] {
      std::shared_ptr<Session> s = weak.lock();
      if (!s || s->ended_ || s->socket_ == nullptr) return;
      std::deque<std::vector<uint8_t>> early;
      early.swap(s->early_);
      for (auto& d : early) s->socket_->Deliver(d, s->remote_);
    });
  }
  void SocketGone(DartSocket* socket) {
    if (socket_ == socket) socket_ = nullptr;
  }
  const webrtc::SocketAddress& local() const { return local_; }

  // DataChannelSink.
  void OnTransportConnected() override {}
  void OnDataReceived(int channel_id, webrtc::DataMessageType type,
                      const webrtc::CopyOnWriteBuffer& buffer) override;
  void OnChannelClosing(int channel_id) override {
    if (channel_id == sid_) End();
  }
  void OnChannelClosed(int channel_id) override {
    if (channel_id == sid_) End();
  }
  void OnReadyToSend() override {}
  void OnTransportClosed(webrtc::RTCError) override { End(); }
  void OnBufferedAmountLow(int) override {}
  void OnMaxMessageSize(int) override {}

 private:
  void SctpConnected();
  void SendControl(int sid, const std::vector<uint8_t>& message) {
    webrtc::SendDataParams params;
    params.type = webrtc::DataMessageType::kControl;
    params.ordered = true;
    sctp_->SendData(sid, params,
                    webrtc::CopyOnWriteBuffer(std::span<const uint8_t>(message)));
  }
  void Opened() {
    if (opened_) return;
    opened_ = true;
    Emit(fn_, handle_, CLEONA_WEBRTC_EV_OPENED, nullptr, 0);
  }
  void Teardown();
  void TeardownObjects() {
    sctp_.reset();
    dtls_.reset();
    ice_ = nullptr;
    allocator_.reset();
    factory_.reset();
    network_.reset();
    socket_ = nullptr;
  }

  const int64_t handle_;
  const bool door_;
  const cleona_webrtc_event_fn fn_;
  webrtc::SocketAddress local_, remote_;
  std::unique_ptr<OneNetwork> network_;
  std::unique_ptr<SocketFactory> factory_;
  std::unique_ptr<webrtc::BasicPortAllocator> allocator_;
  webrtc::scoped_refptr<webrtc::IceTransportInterface> ice_;
  std::unique_ptr<webrtc::DtlsTransportInternalImpl> dtls_;
  std::unique_ptr<webrtc::DcSctpTransport> sctp_;
  DartSocket* socket_ = nullptr;
  std::deque<std::vector<uint8_t>> early_;
  bool ended_ = false, opened_ = false, connected_ = false;
  int sid_ = -1;
};

DartSocket::~DartSocket() {
  if (session_ != nullptr) session_->SocketGone(this);
}

int DartSocket::SendTo(const void* data, size_t len,
                       const webrtc::SocketAddress&,
                       const webrtc::AsyncSocketPacketOptions& options) {
  if (state_ == STATE_CLOSED) {
    error_ = EBADF;
    return -1;
  }
  // The Dart socket sends every datagram of the session to the one peer.
  if (session_ != nullptr) session_->Out(data, len);
  NotifySentPacket(this,
                   webrtc::SentPacketInfo(options.packet_id, webrtc::TimeMillis()));
  return static_cast<int>(len);
}

std::unique_ptr<webrtc::AsyncPacketSocket> SocketFactory::CreateUdpSocket(
    const webrtc::Environment&, const webrtc::SocketAddress&, uint16_t,
    uint16_t) {
  auto socket = std::make_unique<DartSocket>(session_, session_->local());
  session_->SocketCreated(socket.get());
  return socket;
}

bool Session::Start(const std::string& local_ufrag,
                    const std::string& local_pwd,
                    const std::string& remote_ufrag,
                    const std::string& remote_pwd,
                    const webrtc::SocketAddress& local,
                    const webrtc::SocketAddress& remote,
                    webrtc::scoped_refptr<webrtc::RTCCertificate> certificate,
                    const std::vector<uint8_t>& remote_fingerprint) {
  const Stack& stack = TheStack();
  remote_ = remote;
  // The Dart socket is bound to the unspecified address (or to the other
  // family on a dual-stack socket); the host candidate then carries the
  // loopback address of the peer's family. It never travels — there is no
  // signalling — and every datagram leaves through the one Dart socket.
  local_ = local;
  if (local_.ipaddr().family() != remote_.ipaddr().family() ||
      webrtc::IPIsAny(local_.ipaddr())) {
    local_ = webrtc::SocketAddress(
        webrtc::GetLoopbackIP(remote_.ipaddr().family()), local.port());
  }

  network_ = std::make_unique<OneNetwork>(local_.ipaddr());
  factory_ = std::make_unique<SocketFactory>(this);
  allocator_ = std::make_unique<webrtc::BasicPortAllocator>(
      stack.env, network_.get(), factory_.get());
  allocator_->SetNetworkIgnoreMask(0);
  allocator_->set_flags(webrtc::PORTALLOCATOR_DISABLE_TCP |
                        webrtc::PORTALLOCATOR_DISABLE_STUN |
                        webrtc::PORTALLOCATOR_DISABLE_RELAY);
  allocator_->Initialize();

  webrtc::IceTransportInit init(stack.env);
  init.set_port_allocator(allocator_.get());
  std::unique_ptr<webrtc::P2PTransportChannel> channel =
      webrtc::P2PTransportChannel::Create("data", kComponent, std::move(init));
  if (!channel) return false;
  ice_ = webrtc::make_ref_counted<webrtc::DefaultIceTransport>(
      std::move(channel));
  webrtc::IceTransportInternal* ice = ice_->internal();
  ice->SetIceRole(door_ ? webrtc::ICEROLE_CONTROLLED
                        : webrtc::ICEROLE_CONTROLLING);
  ice->SetIceParameters(webrtc::IceParameters(local_ufrag, local_pwd, false));
  ice->SetRemoteIceParameters(
      webrtc::IceParameters(remote_ufrag, remote_pwd, false));
  std::weak_ptr<Session> weak = weak_from_this();
  ice->SubscribeIceTransportStateChanged(
      this, [weak](webrtc::IceTransportInternal* t) {
        std::shared_ptr<Session> s = weak.lock();
        if (!s) return;
        webrtc::IceTransportState state = t->GetIceTransportState();
        if (state == webrtc::IceTransportState::kFailed ||
            state == webrtc::IceTransportState::kClosed) {
          s->End();
        }
      });

  dtls_ = std::make_unique<webrtc::DtlsTransportInternalImpl>(
      stack.env, ice_, webrtc::CryptoOptions(), webrtc::SSL_PROTOCOL_DTLS_12,
      door_ ? webrtc::DtlsTransportInternalImpl::SslStreamFactory(
                  [](const webrtc::Environment& env,
                     std::unique_ptr<webrtc::StreamInterface> stream,
                     absl::AnyInvocable<void(webrtc::SSLHandshakeError)> error)
                      -> std::unique_ptr<webrtc::SSLStreamAdapter> {
                    return std::make_unique<LearningAdapter>(
                        env, std::move(stream), std::move(error));
                  })
            : nullptr);
  if (!dtls_->SetLocalCertificate(certificate)) return false;
  dtls_->SubscribeDtlsTransportState(
      this, [weak](webrtc::DtlsTransportInternal*,
                   webrtc::DtlsTransportState state) {
        std::shared_ptr<Session> s = weak.lock();
        if (!s) return;
        if (state == webrtc::DtlsTransportState::kFailed ||
            state == webrtc::DtlsTransportState::kClosed) {
          s->End();
        }
      });
  // The caller pins the door by the entry; the door hands a placeholder that
  // LearningAdapter ignores (above).
  std::vector<uint8_t> digest =
      door_ ? std::vector<uint8_t>(32, 0) : remote_fingerprint;
  webrtc::RTCError e = dtls_->SetRemoteParameters(
      "sha-256", digest.data(), digest.size(),
      door_ ? webrtc::SSL_SERVER : webrtc::SSL_CLIENT);
  if (!e.ok()) return false;

  sctp_ = std::make_unique<webrtc::DcSctpTransport>(stack.env,
                                                    stack.thread.get(),
                                                    dtls_.get());
  sctp_->SetDataChannelSink(this);
  sctp_->SetOnConnectedCallback([weak] {
    std::shared_ptr<Session> s = weak.lock();
    if (s) s->SctpConnected();
  });
  webrtc::SctpOptions options;
  options.local_port = webrtc::kSctpDefaultPort;
  options.remote_port = webrtc::kSctpDefaultPort;
  options.max_message_size = webrtc::kSctpSendBufferSize;
  if (!sctp_->Start(options)) return false;

  ice->MaybeStartGathering();
  webrtc::Candidate candidate;
  candidate.set_component(kComponent);
  candidate.set_protocol("udp");
  candidate.set_address(remote_);
  candidate.set_username(remote_ufrag);
  candidate.set_password(remote_pwd);
  candidate.set_type(webrtc::IceCandidateType::kHost);
  candidate.set_priority(2130706431);  // RFC 8445 §5.1.2, host, IPv4/IPv6
  candidate.set_foundation("1");
  ice->AddRemoteCandidate(candidate);
  return true;
}

void Session::SctpConnected() {
  if (ended_ || connected_) return;
  connected_ = true;
  if (door_) return;  // the door waits for the caller's OPEN
  // The DTLS client opens on an even stream id (RFC 8832 §6).
  sid_ = 0;
  sctp_->OpenStream(sid_, webrtc::PriorityValue(webrtc::Priority::kLow));
  const uint16_t priority = webrtc::PriorityValue(webrtc::Priority::kLow).value();
  const uint16_t label = static_cast<uint16_t>(std::strlen(kChannelLabel));
  std::vector<uint8_t> open = {
      kDcepOpen, kDcepReliable,
      static_cast<uint8_t>(priority >> 8), static_cast<uint8_t>(priority),
      0, 0, 0, 0,  // reliability parameter
      static_cast<uint8_t>(label >> 8), static_cast<uint8_t>(label),
      0, 0};  // protocol length
  open.insert(open.end(), kChannelLabel, kChannelLabel + label);
  SendControl(sid_, open);
}

void Session::OnDataReceived(int channel_id, webrtc::DataMessageType type,
                             const webrtc::CopyOnWriteBuffer& buffer) {
  if (ended_) return;
  if (type == webrtc::DataMessageType::kControl) {
    if (buffer.size() < 1) return;
    const uint8_t kind = buffer.cdata()[0];
    if (door_ && kind == kDcepOpen && sid_ < 0) {
      sid_ = channel_id;
      sctp_->OpenStream(sid_, webrtc::PriorityValue(webrtc::Priority::kLow));
      SendControl(sid_, {kDcepAck});
      Opened();
    } else if (!door_ && kind == kDcepAck && channel_id == sid_) {
      Opened();
    }
    return;
  }
  if (channel_id != sid_ || !opened_) return;
  Emit(fn_, handle_, CLEONA_WEBRTC_EV_MESSAGE, buffer.cdata(), buffer.size());
}

std::mutex g_mutex;
std::map<int64_t, std::shared_ptr<Session>> g_sessions;
std::atomic<int64_t> g_next{1};

std::shared_ptr<Session> Find(int64_t handle) {
  std::lock_guard<std::mutex> lock(g_mutex);
  auto it = g_sessions.find(handle);
  return it == g_sessions.end() ? nullptr : it->second;
}

// An ended session leaves the table, whether Dart closed it or it ended by
// itself (Dart forgets it at CLEONA_WEBRTC_EV_CLOSED and may never close it).
void Session::Teardown() {
  TeardownObjects();
  std::lock_guard<std::mutex> lock(g_mutex);
  auto it = g_sessions.find(handle_);
  if (it != g_sessions.end() && it->second.get() == this) g_sessions.erase(it);
}

}  // namespace

extern "C" {

int32_t cleona_webrtc_abi(void) { return 1; }

int32_t cleona_webrtc_stack(void) { return 1; }

int32_t cleona_webrtc_certificate_make(char* cert_pem, int32_t cert_cap,
                                       char* key_pem, int32_t key_cap) {
  if (cert_pem == nullptr || key_pem == nullptr || cert_cap <= 0 ||
      key_cap <= 0) {
    return -1;
  }
  cert_pem[0] = '\0';
  key_pem[0] = '\0';
  // As a browser draws it for a peer connection: ECDSA P-256, self-signed,
  // the stack's default lifetime.
  webrtc::scoped_refptr<webrtc::RTCCertificate> certificate =
      webrtc::RTCCertificateGenerator::GenerateCertificate(
          webrtc::KeyParams::ECDSA(webrtc::EC_NIST_P256), std::nullopt);
  if (!certificate) return -1;
  webrtc::RTCCertificatePEM pem = certificate->ToPEM();
  const std::string& c = pem.certificate();
  const std::string& k = pem.private_key();
  if (c.size() + 1 > static_cast<size_t>(cert_cap) ||
      k.size() + 1 > static_cast<size_t>(key_cap)) {
    return -1;
  }
  std::memcpy(cert_pem, c.c_str(), c.size() + 1);
  std::memcpy(key_pem, k.c_str(), k.size() + 1);
  return 0;
}

int64_t cleona_webrtc_session_open(
    int32_t door, const char* local_ufrag, const char* local_pwd,
    const char* remote_ufrag, const char* remote_pwd,
    const char* local_address, const char* remote_address,
    const char* cert_pem, const char* key_pem,
    const uint8_t* remote_fingerprint, cleona_webrtc_event_fn on_event) {
  if (local_ufrag == nullptr || local_pwd == nullptr ||
      remote_ufrag == nullptr || remote_pwd == nullptr ||
      on_event == nullptr) {
    return 0;
  }
  webrtc::SocketAddress local, remote;
  if (!ParseAddress(local_address, &local) ||
      !ParseAddress(remote_address, &remote)) {
    return 0;
  }
  webrtc::scoped_refptr<webrtc::RTCCertificate> certificate;
  std::vector<uint8_t> fingerprint;
  if (door != 0) {
    if (cert_pem == nullptr || key_pem == nullptr) return 0;
    certificate = webrtc::RTCCertificate::FromPEM(
        webrtc::RTCCertificatePEM(key_pem, cert_pem));
  } else {
    if (remote_fingerprint == nullptr) return 0;
    fingerprint.assign(remote_fingerprint, remote_fingerprint + 32);
    // A browser draws a certificate per peer connection.
    certificate = webrtc::RTCCertificateGenerator::GenerateCertificate(
        webrtc::KeyParams::ECDSA(webrtc::EC_NIST_P256), std::nullopt);
  }
  if (!certificate) return 0;

  const int64_t handle = g_next.fetch_add(1);
  auto session = std::make_shared<Session>(handle, door != 0, on_event);
  const std::string lu(local_ufrag), lp(local_pwd), ru(remote_ufrag),
      rp(remote_pwd);
  bool ok = TheStack().thread->BlockingCall([&] {
    return session->Start(lu, lp, ru, rp, local, remote, certificate,
                          fingerprint);
  });
  if (!ok) {
    TheStack().thread->BlockingCall([&] { session->End(); });
    return 0;
  }
  std::lock_guard<std::mutex> lock(g_mutex);
  g_sessions[handle] = session;
  return handle;
}

int32_t cleona_webrtc_session_input(int64_t handle, const uint8_t* data,
                                    int32_t len) {
  std::shared_ptr<Session> session = Find(handle);
  if (!session || data == nullptr || len <= 0) return 0;
  std::vector<uint8_t> datagram(data, data + len);
  TheStack().thread->PostTask([session, d = std::move(datagram)]() mutable {
    session->Input(std::move(d));
  });
  return 0;
}

int32_t cleona_webrtc_session_send(int64_t handle, const uint8_t* data,
                                   int32_t len) {
  std::shared_ptr<Session> session = Find(handle);
  if (!session || data == nullptr || len <= 0) return -1;
  std::span<const uint8_t> message(data, static_cast<size_t>(len));
  return TheStack().thread->BlockingCall(
      [&] { return session->Send(message); });
}

void cleona_webrtc_session_close(int64_t handle) {
  std::shared_ptr<Session> session;
  {
    std::lock_guard<std::mutex> lock(g_mutex);
    auto it = g_sessions.find(handle);
    if (it == g_sessions.end()) return;
    session = it->second;
    g_sessions.erase(it);
  }
  TheStack().thread->PostTask([session] { session->End(); });
}

void cleona_webrtc_free(uint8_t* data) { std::free(data); }

}  // extern "C"

#else  // skeleton

extern "C" {

int32_t cleona_webrtc_abi(void) { return 1; }

int32_t cleona_webrtc_stack(void) { return 0; }

int32_t cleona_webrtc_certificate_make(char *cert_pem, int32_t cert_cap,
                                       char *key_pem, int32_t key_cap) {
  if (cert_pem != nullptr && cert_cap > 0) cert_pem[0] = '\0';
  if (key_pem != nullptr && key_cap > 0) key_pem[0] = '\0';
  return -1;
}

int64_t cleona_webrtc_session_open(int32_t, const char *, const char *,
                                   const char *, const char *, const char *,
                                   const char *, const char *, const char *,
                                   const uint8_t *, cleona_webrtc_event_fn) {
  return 0;
}

int32_t cleona_webrtc_session_input(int64_t, const uint8_t *, int32_t) {
  return 0;
}

int32_t cleona_webrtc_session_send(int64_t, const uint8_t *, int32_t) {
  return -1;
}

void cleona_webrtc_session_close(int64_t) {}

void cleona_webrtc_free(uint8_t *data) { std::free(data); }

}  // extern "C"

#endif  // CLEONA_WEBRTC_WITH_LIBWEBRTC
