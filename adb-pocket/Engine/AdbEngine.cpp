#include "AdbEngine.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <openssl/aead.h>
#include <openssl/base64.h>
#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/curve25519.h>
#include <openssl/digest.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/hkdf.h>
#include <openssl/mem.h>
#include <openssl/nid.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

using Clock = std::chrono::steady_clock;
using std::string;

namespace {

constexpr uint32_t kCnxn = 0x4e584e43, kAuth = 0x48545541, kStls = 0x534c5453;
constexpr uint32_t kOpen = 0x4e45504f, kOkay = 0x59414b4f, kClse = 0x45534c43, kWrte = 0x45545257;
constexpr uint32_t kVersion = 0x01000001, kStlsVersion = 0x01000000;
constexpr uint32_t kMaxPayload = 256 * 1024;
constexpr uint32_t kAuthToken = 1, kAuthSignature = 2, kAuthPublicKey = 3;

void put32(uint8_t *p, uint32_t v) {
    p[0] = uint8_t(v); p[1] = uint8_t(v >> 8); p[2] = uint8_t(v >> 16); p[3] = uint8_t(v >> 24);
}
uint32_t get32(const uint8_t *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

void setError(char *out, size_t size, const string &text) {
    if (out && size) snprintf(out, size, "%s", text.c_str());
}

int msLeft(Clock::time_point deadline) {
    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - Clock::now()).count();
    return ms <= 0 ? 0 : int(std::min<long long>(ms, 1 << 30));
}

// MARK: - Keys

bssl::UniquePtr<EVP_PKEY> loadKey(const char *pem) {
    bssl::UniquePtr<BIO> bio(BIO_new_mem_buf(pem, -1));
    return bssl::UniquePtr<EVP_PKEY>(PEM_read_bio_PrivateKey(bio.get(), nullptr, nullptr, nullptr));
}

/// Android's own public key layout, base64 encoded, followed by a readable name.
string androidPublicKey(EVP_PKEY *key, const string &name) {
    const RSA *rsa = EVP_PKEY_get0_RSA(key);
    if (!rsa || RSA_size(rsa) != 256) return "";
    const BIGNUM *n = RSA_get0_n(rsa);
    bssl::UniquePtr<BN_CTX> ctx(BN_CTX_new());
    bssl::UniquePtr<BIGNUM> r32(BN_new()), n0(BN_new()), rr(BN_new());
    BN_set_bit(r32.get(), 32);
    BN_mod_inverse(n0.get(), n, r32.get(), ctx.get());
    uint32_t n0inv = uint32_t(0) - uint32_t(BN_get_word(n0.get()));
    BN_set_bit(rr.get(), 4096);
    BN_mod(rr.get(), rr.get(), n, ctx.get());

    uint8_t blob[524];
    put32(blob, 64);
    put32(blob + 4, n0inv);
    BN_bn2le_padded(blob + 8, 256, n);
    BN_bn2le_padded(blob + 264, 256, rr.get());
    put32(blob + 520, uint32_t(BN_get_word(RSA_get0_e(rsa))));

    size_t size = 0;
    EVP_EncodedLength(&size, sizeof blob);
    std::vector<uint8_t> text(size);
    size_t count = EVP_EncodeBlock(text.data(), blob, sizeof blob);
    return string(reinterpret_cast<char *>(text.data()), count) + " " + name;
}

bssl::UniquePtr<X509> selfSigned(EVP_PKEY *key) {
    bssl::UniquePtr<X509> cert(X509_new());
    X509_set_version(cert.get(), 2);
    ASN1_INTEGER_set(X509_get_serialNumber(cert.get()), 1);
    X509_gmtime_adj(X509_getm_notBefore(cert.get()), -86400);
    X509_gmtime_adj(X509_getm_notAfter(cert.get()), 10L * 365 * 86400);
    X509_set_pubkey(cert.get(), key);
    X509_NAME *subject = X509_get_subject_name(cert.get());
    X509_NAME_add_entry_by_txt(subject, "C", MBSTRING_ASC, (const uint8_t *)"US", -1, -1, 0);
    X509_NAME_add_entry_by_txt(subject, "O", MBSTRING_ASC, (const uint8_t *)"Android", -1, -1, 0);
    X509_NAME_add_entry_by_txt(subject, "CN", MBSTRING_ASC, (const uint8_t *)"Adb", -1, -1, 0);
    X509_set_issuer_name(cert.get(), subject);
    if (!X509_sign(cert.get(), key, EVP_sha256())) return nullptr;
    return cert;
}

// MARK: - Socket with optional TLS

class Link {
public:
    ~Link() { if (fd_ >= 0) ::close(fd_); }

    bool dial(const string &host, int port, int timeoutMs, string &error) {
        addrinfo hints{}, *list = nullptr;
        hints.ai_socktype = SOCK_STREAM;
        if (getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &list) != 0 || !list) {
            error = "Address not found.";
            return false;
        }
        error = "The device didn't answer.";
        for (addrinfo *a = list; a; a = a->ai_next) {
            int fd = ::socket(a->ai_family, a->ai_socktype, a->ai_protocol);
            if (fd < 0) continue;
            fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
            int on = 1;
#ifdef SO_NOSIGPIPE
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
#endif
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on);
            setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
            int rc = ::connect(fd, a->ai_addr, a->ai_addrlen);
            int problem = rc == 0 ? 0 : errno;
            if (problem == EINPROGRESS) {
                pollfd p{fd, POLLOUT, 0};
                problem = ETIMEDOUT;
                if (::poll(&p, 1, timeoutMs) > 0) {
                    socklen_t size = sizeof problem;
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size);
                }
            }
            if (problem == 0) {
                fd_ = fd;
                break;
            }
            ::close(fd);
            if (problem == ECONNREFUSED) error = "The device refused the connection. Check that debugging is on and the port is right.";
            else if (problem == ENETUNREACH || problem == EHOSTUNREACH) error = "Can't reach the device. Check that both are on the same Wi-Fi and Local Network access is allowed.";
        }
        freeaddrinfo(list);
        return fd_ >= 0;
    }

    /// Upgrades to TLS 1.3 with our key as the client certificate.
    bool startTls(EVP_PKEY *key, int timeoutMs, string &error) {
        ctx_.reset(SSL_CTX_new(TLS_method()));
        SSL_CTX_set_min_proto_version(ctx_.get(), TLS1_3_VERSION);
        SSL_CTX_set_max_proto_version(ctx_.get(), TLS1_3_VERSION);
        auto cert = selfSigned(key);
        if (!cert || !SSL_CTX_use_certificate(ctx_.get(), cert.get()) || !SSL_CTX_use_PrivateKey(ctx_.get(), key)) {
            error = "Couldn't prepare this phone's key.";
            return false;
        }
        // Devices use self-signed certificates. Trust comes from the pairing code and the key.
        SSL_CTX_set_custom_verify(ctx_.get(), SSL_VERIFY_PEER, [](SSL *, uint8_t *) { return ssl_verify_ok; });
        ssl_.reset(SSL_new(ctx_.get()));
        SSL_set_mode(ssl_.get(), SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
        SSL_set_fd(ssl_.get(), fd_);
        auto deadline = Clock::now() + std::chrono::milliseconds(timeoutMs);
        for (;;) {
            ERR_clear_error();
            int rc = SSL_connect(ssl_.get());
            if (rc == 1) return true;
            int why = SSL_get_error(ssl_.get(), rc);
            if (!waitFor(why, msLeft(deadline))) {
                error = "The secure connection failed.";
                return false;
            }
        }
    }

    bool exportKey(uint8_t *out, size_t size) {
        static const char label[] = "adb-label";
        return SSL_export_keying_material(ssl_.get(), out, size, label, sizeof label, nullptr, 0, 0) == 1;
    }

    /// Reads exactly size bytes. timeoutMs < 0 waits forever.
    bool readAll(void *data, size_t size, int timeoutMs) {
        auto *p = static_cast<uint8_t *>(data);
        auto deadline = Clock::now() + std::chrono::milliseconds(std::max(timeoutMs, 0));
        timedOut_ = false;
        while (size) {
            int why = SSL_ERROR_WANT_READ;
            long n;
            if (ssl_) {
                std::lock_guard<std::mutex> guard(sslMutex_);
                ERR_clear_error();
                n = SSL_read(ssl_.get(), p, int(std::min<size_t>(size, 1 << 20)));
                if (n <= 0) why = SSL_get_error(ssl_.get(), int(n));
            } else {
                n = ::recv(fd_, p, size, 0);
                if (n == 0) return false;
                if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return false;
            }
            if (n > 0) {
                p += n;
                size -= size_t(n);
                continue;
            }
            if (!waitFor(why, timeoutMs < 0 ? -1 : msLeft(deadline))) return false;
        }
        return true;
    }

    bool writeAll(const void *data, size_t size) {
        auto *p = static_cast<const uint8_t *>(data);
        while (size) {
            int why = SSL_ERROR_WANT_WRITE;
            long n;
            if (ssl_) {
                std::lock_guard<std::mutex> guard(sslMutex_);
                ERR_clear_error();
                n = SSL_write(ssl_.get(), p, int(std::min<size_t>(size, 1 << 20)));
                if (n <= 0) why = SSL_get_error(ssl_.get(), int(n));
            } else {
#ifdef MSG_NOSIGNAL
                n = ::send(fd_, p, size, MSG_NOSIGNAL);
#else
                n = ::send(fd_, p, size, 0);
#endif
                if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return false;
            }
            if (n > 0) {
                p += n;
                size -= size_t(n);
                continue;
            }
            if (!waitFor(why, 20000)) return false;
        }
        return true;
    }

    bool timedOut() const { return timedOut_; }
    void shutdown() { if (fd_ >= 0) ::shutdown(fd_, SHUT_RDWR); }

private:
    bool waitFor(int why, int timeoutMs) {
        short events;
        if (why == SSL_ERROR_WANT_READ) events = POLLIN;
        else if (why == SSL_ERROR_WANT_WRITE) events = POLLOUT;
        else return false;
        for (;;) {
            pollfd p{fd_, events, 0};
            int rc = ::poll(&p, 1, timeoutMs);
            if (rc > 0) return true;
            if (rc < 0 && errno == EINTR) continue;
            timedOut_ = rc == 0;
            return false;
        }
    }

    int fd_ = -1;
    std::atomic<bool> timedOut_{false};
    std::mutex sslMutex_;
    bssl::UniquePtr<SSL_CTX> ctx_;
    bssl::UniquePtr<SSL> ssl_;
};

struct Packet {
    uint32_t command = 0, arg0 = 0, arg1 = 0;
    std::vector<uint8_t> data;
};

bool sendPacket(Link &link, uint32_t command, uint32_t arg0, uint32_t arg1, const void *data, size_t size) {
    std::vector<uint8_t> out(24 + size);
    uint32_t sum = 0;
    auto *bytes = static_cast<const uint8_t *>(data);
    for (size_t i = 0; i < size; i++) sum += bytes[i];
    put32(&out[0], command);
    put32(&out[4], arg0);
    put32(&out[8], arg1);
    put32(&out[12], uint32_t(size));
    put32(&out[16], sum);
    put32(&out[20], command ^ 0xffffffff);
    if (size) memcpy(&out[24], data, size);
    return link.writeAll(out.data(), out.size());
}

bool readPacket(Link &link, Packet &packet, int timeoutMs) {
    uint8_t head[24];
    if (!link.readAll(head, sizeof head, timeoutMs)) return false;
    packet.command = get32(head);
    packet.arg0 = get32(head + 4);
    packet.arg1 = get32(head + 8);
    uint32_t size = get32(head + 12);
    if (get32(head + 20) != (packet.command ^ 0xffffffff) || size > 4 * 1024 * 1024) return false;
    packet.data.resize(size);
    return !size || link.readAll(packet.data.data(), size, timeoutMs < 0 ? -1 : 20000);
}

}  // namespace

// MARK: - Connection

struct StreamState {
    uint32_t local = 0, remote = 0;
    bool opened = false, closed = false, cancelled = false, canWrite = false;
    std::deque<std::vector<uint8_t>> inbox;
    size_t offset = 0;  // read position in the first block
    std::condition_variable changed;
};

struct ap_conn_state {
    Link link;
    std::mutex mutex, writeMutex;
    std::map<uint32_t, std::shared_ptr<StreamState>> streams;
    uint32_t nextId = 1, maxPayload = 4096;
    std::atomic<bool> alive{false};
    string banner;

    bool send(uint32_t command, uint32_t arg0, uint32_t arg1, const void *data = nullptr, size_t size = 0) {
        std::lock_guard<std::mutex> guard(writeMutex);
        return sendPacket(link, command, arg0, arg1, data, size);
    }

    void die() {
        alive = false;
        link.shutdown();
        std::lock_guard<std::mutex> guard(mutex);
        for (auto &pair : streams) {
            pair.second->closed = true;
            pair.second->changed.notify_all();
        }
        streams.clear();
    }

    void readLoop() {
        Packet packet;
        while (alive && readPacket(link, packet, -1)) {
            if (packet.command != kOkay && packet.command != kWrte && packet.command != kClse) continue;
            std::shared_ptr<StreamState> stream;
            {
                std::lock_guard<std::mutex> guard(mutex);
                auto found = streams.find(packet.arg1);
                if (found != streams.end()) stream = found->second;
                if (stream) {
                    if (packet.command == kOkay) {
                        stream->remote = packet.arg0;
                        stream->opened = stream->canWrite = true;
                    } else if (packet.command == kWrte && !packet.data.empty()) {
                        stream->inbox.push_back(std::move(packet.data));
                    } else if (packet.command == kClse) {
                        stream->closed = true;
                        streams.erase(found);
                    }
                    stream->changed.notify_all();
                }
            }
            if (packet.command == kWrte) {
                // An unknown stream was cancelled here: tell the device to stop sending.
                if (stream) send(kOkay, packet.arg1, packet.arg0);
                else send(kClse, packet.arg1, packet.arg0);
            }
        }
        die();
    }
};

struct ap_conn { std::shared_ptr<ap_conn_state> state; };
struct ap_stream { std::shared_ptr<ap_conn_state> conn; std::shared_ptr<StreamState> state; };

extern "C" char *ap_generate_key(void) {
    bssl::UniquePtr<RSA> rsa(RSA_new());
    bssl::UniquePtr<BIGNUM> e(BN_new());
    BN_set_word(e.get(), RSA_F4);
    if (!RSA_generate_key_ex(rsa.get(), 2048, e.get(), nullptr)) return nullptr;
    bssl::UniquePtr<EVP_PKEY> key(EVP_PKEY_new());
    EVP_PKEY_set1_RSA(key.get(), rsa.get());
    bssl::UniquePtr<BIO> bio(BIO_new(BIO_s_mem()));
    if (!PEM_write_bio_PKCS8PrivateKey(bio.get(), key.get(), nullptr, nullptr, 0, nullptr, nullptr)) return nullptr;
    const uint8_t *data = nullptr;
    size_t size = 0;
    BIO_mem_contents(bio.get(), &data, &size);
    char *out = static_cast<char *>(malloc(size + 1));
    memcpy(out, data, size);
    out[size] = 0;
    return out;
}

extern "C" void ap_free(void *ptr) { free(ptr); }

extern "C" ap_conn *ap_connect(const char *host, int port, const char *keyPem, const char *name,
                               int authTimeoutMs, ap_prompt_fn prompt, void *context,
                               int *code, char *err, size_t errSize) {
    auto fail = [&](int value, const string &text) -> ap_conn * {
        *code = value;
        setError(err, errSize, text);
        return nullptr;
    };
    auto key = loadKey(keyPem);
    if (!key) return fail(AP_ERR_PROTOCOL, "This phone's key is damaged.");
    auto state = std::make_shared<ap_conn_state>();
    string error;
    if (!state->link.dial(host, port, 6000, error)) return fail(AP_ERR_NETWORK, error);

    static const char banner[] = "host::features=cmd,shell_v2";
    if (!sendPacket(state->link, kCnxn, kVersion, kMaxPayload, banner, sizeof banner - 1))
        return fail(AP_ERR_NETWORK, "The connection dropped.");

    int signatures = 0;
    bool sentKey = false, secure = false;
    Packet packet;
    for (;;) {
        if (!readPacket(state->link, packet, sentKey ? authTimeoutMs : 10000)) {
            if (secure) return fail(AP_ERR_UNAUTHORIZED, "The device doesn't know this phone yet. Pair it first.");
            if (sentKey) return fail(AP_ERR_UNAUTHORIZED, "The prompt on the device wasn't accepted.");
            if (state->link.timedOut()) return fail(AP_ERR_TIMEOUT, "The device didn't answer. If this is the pairing port, use Pair instead.");
            return fail(AP_ERR_NETWORK, "The device closed the connection.");
        }
        if (packet.command == kStls && !secure) {
            if (!sendPacket(state->link, kStls, kStlsVersion, 0, nullptr, 0) ||
                !state->link.startTls(key.get(), 10000, error))
                return fail(AP_ERR_UNAUTHORIZED, "The secure connection failed. Pair this phone first.");
            secure = true;
        } else if (packet.command == kAuth && packet.arg0 == kAuthToken && packet.data.size() == 20) {
            if (signatures++ == 0) {
                uint8_t signature[256];
                unsigned size = 0;
                if (!RSA_sign(NID_sha1, packet.data.data(), 20, signature, &size, EVP_PKEY_get0_RSA(key.get())))
                    return fail(AP_ERR_PROTOCOL, "Couldn't sign with this phone's key.");
                sendPacket(state->link, kAuth, kAuthSignature, 0, signature, size);
            } else if (!sentKey) {
                string text = androidPublicKey(key.get(), name);
                sendPacket(state->link, kAuth, kAuthPublicKey, 0, text.c_str(), text.size() + 1);
                sentKey = true;
                if (prompt) prompt(context);
            }
        } else if (packet.command == kCnxn) {
            break;
        } else {
            return fail(AP_ERR_PROTOCOL, "That port isn't an ADB connection port.");
        }
    }
    state->maxPayload = std::max<uint32_t>(4096, std::min(packet.arg1, kMaxPayload));
    state->banner.assign(packet.data.begin(), packet.data.end());
    state->alive = true;
    std::thread([state] { state->readLoop(); }).detach();
    *code = AP_OK;
    return new ap_conn{state};
}

extern "C" const char *ap_banner(ap_conn *conn) { return conn->state->banner.c_str(); }
extern "C" int ap_is_alive(ap_conn *conn) { return conn->state->alive ? 1 : 0; }
extern "C" void ap_shutdown(ap_conn *conn) { conn->state->die(); }
extern "C" void ap_release(ap_conn *conn) {
    conn->state->die();
    delete conn;
}

// MARK: - Streams

extern "C" ap_stream *ap_open(ap_conn *conn, const char *service, int timeoutMs) {
    auto state = conn->state;
    auto stream = std::make_shared<StreamState>();
    {
        std::lock_guard<std::mutex> guard(state->mutex);
        if (!state->alive) return nullptr;
        stream->local = state->nextId++;
        state->streams[stream->local] = stream;
    }
    if (strlen(service) + 1 > state->maxPayload ||
        !state->send(kOpen, stream->local, 0, service, strlen(service) + 1)) {
        std::lock_guard<std::mutex> guard(state->mutex);
        state->streams.erase(stream->local);
        return nullptr;
    }
    std::unique_lock<std::mutex> lock(state->mutex);
    stream->changed.wait_for(lock, std::chrono::milliseconds(timeoutMs), [&] { return stream->opened || stream->closed; });
    if (!stream->opened) {
        state->streams.erase(stream->local);
        return nullptr;
    }
    return new ap_stream{state, stream};
}

extern "C" long ap_read(ap_stream *handle, void *buffer, size_t size, int timeoutMs) {
    auto &stream = *handle->state;
    std::unique_lock<std::mutex> lock(handle->conn->mutex);
    auto ready = [&] { return !stream.inbox.empty() || stream.closed || stream.cancelled; };
    if (timeoutMs < 0) stream.changed.wait(lock, ready);
    else if (!stream.changed.wait_for(lock, std::chrono::milliseconds(timeoutMs), ready)) return -1;
    if (stream.inbox.empty() || stream.cancelled) return 0;
    auto &block = stream.inbox.front();
    size_t count = std::min(size, block.size() - stream.offset);
    memcpy(buffer, block.data() + stream.offset, count);
    stream.offset += count;
    if (stream.offset == block.size()) {
        stream.inbox.pop_front();
        stream.offset = 0;
    }
    return long(count);
}

extern "C" int ap_write(ap_stream *handle, const void *data, size_t size, int timeoutMs) {
    auto &stream = *handle->state;
    auto *p = static_cast<const uint8_t *>(data);
    while (size) {
        size_t count = std::min<size_t>(size, handle->conn->maxPayload);
        {
            std::unique_lock<std::mutex> lock(handle->conn->mutex);
            if (!stream.changed.wait_for(lock, std::chrono::milliseconds(timeoutMs),
                                         [&] { return stream.canWrite || stream.closed || stream.cancelled; }))
                return AP_ERR_TIMEOUT;
            if (stream.closed || stream.cancelled) return AP_ERR_CLOSED;
            stream.canWrite = false;
        }
        if (!handle->conn->send(kWrte, stream.local, stream.remote, p, count)) return AP_ERR_CLOSED;
        p += count;
        size -= count;
    }
    return AP_OK;
}

extern "C" void ap_cancel(ap_stream *handle) {
    bool tell = false;
    {
        std::lock_guard<std::mutex> guard(handle->conn->mutex);
        auto &stream = *handle->state;
        if (!stream.closed && !stream.cancelled) tell = true;
        stream.cancelled = true;
        handle->conn->streams.erase(stream.local);
        stream.changed.notify_all();
    }
    if (tell) handle->conn->send(kClse, handle->state->local, handle->state->remote);
}

extern "C" void ap_close(ap_stream *handle) {
    ap_cancel(handle);
    delete handle;
}

// MARK: - File push

extern "C" int ap_push(ap_conn *conn, const char *localPath, const char *remotePath,
                       ap_progress_fn progress, void *context, char *err, size_t errSize) {
    std::unique_ptr<FILE, int (*)(FILE *)> file(fopen(localPath, "rb"), fclose);
    struct stat info{};
    if (!file || fstat(fileno(file.get()), &info) != 0) {
        setError(err, errSize, "Couldn't read the file.");
        return AP_ERR_PROTOCOL;
    }
    ap_stream *stream = ap_open(conn, "sync:", 10000);
    if (!stream) {
        setError(err, errSize, "The device refused the file transfer.");
        return AP_ERR_CLOSED;
    }
    std::unique_ptr<ap_stream, void (*)(ap_stream *)> closer(stream, ap_close);

    auto request = [](const char *id, uint32_t value, const void *data, size_t size) {
        std::vector<uint8_t> out(8 + size);
        memcpy(out.data(), id, 4);
        put32(&out[4], value);
        if (size) memcpy(&out[8], data, size);
        return out;
    };
    string target = string(remotePath) + ",33188";  // a regular file, mode 0644
    auto head = request("SEND", uint32_t(target.size()), target.data(), target.size());
    int rc = ap_write(stream, head.data(), head.size(), 20000);
    std::vector<uint8_t> chunk(64 * 1024);
    uint64_t sent = 0;
    while (rc == AP_OK) {
        size_t count = fread(chunk.data(), 1, chunk.size(), file.get());
        if (!count) break;
        auto block = request("DATA", uint32_t(count), chunk.data(), count);
        rc = ap_write(stream, block.data(), block.size(), 60000);
        sent += count;
        if (progress && !progress(context, sent, uint64_t(info.st_size))) {
            setError(err, errSize, "Stopped.");
            return AP_ERR_CLOSED;
        }
    }
    if (rc == AP_OK) {
        auto done = request("DONE", uint32_t(time(nullptr)), nullptr, 0);
        rc = ap_write(stream, done.data(), done.size(), 60000);
    }
    // Even after a failed write the device may have said why.
    string answer;
    char part[512];
    size_t wanted = 8;
    while (answer.size() < wanted) {
        long n = ap_read(stream, part, sizeof part, 60000);
        if (n <= 0) break;
        answer.append(part, size_t(n));
        if (answer.size() >= 8 && answer.compare(0, 4, "FAIL") == 0)
            wanted = 8 + std::min<uint32_t>(get32((const uint8_t *)answer.data() + 4), 4096);
    }
    if (rc == AP_OK && answer.compare(0, 4, "OKAY") == 0) return AP_OK;
    setError(err, errSize, answer.size() > 8 ? answer.substr(8) : "The transfer was interrupted.");
    return rc == AP_OK ? AP_ERR_PROTOCOL : rc;
}

// MARK: - Pairing

namespace {

/// Encrypts the key exchange with a secret derived from the pairing code.
class PairingCipher {
public:
    bool init(const uint8_t *secret, size_t size) {
        static const char info[] = "adb pairing_auth aes-128-gcm key";
        uint8_t key[16];
        return HKDF(key, sizeof key, EVP_sha256(), secret, size, nullptr, 0, (const uint8_t *)info, sizeof info - 1) &&
               EVP_AEAD_CTX_init(ctx_.get(), EVP_aead_aes_128_gcm(), key, sizeof key, EVP_AEAD_DEFAULT_TAG_LENGTH, nullptr);
    }
    bool seal(const std::vector<uint8_t> &in, std::vector<uint8_t> &out) {
        uint8_t nonce[12] = {0};
        put32(nonce, sealed_++);
        size_t size = 0;
        out.resize(in.size() + EVP_AEAD_max_overhead(EVP_aead_aes_128_gcm()));
        if (!EVP_AEAD_CTX_seal(ctx_.get(), out.data(), &size, out.size(), nonce, 12, in.data(), in.size(), nullptr, 0)) return false;
        out.resize(size);
        return true;
    }
    bool open(const std::vector<uint8_t> &in, std::vector<uint8_t> &out) {
        uint8_t nonce[12] = {0};
        put32(nonce, opened_++);
        size_t size = 0;
        out.resize(in.size());
        if (!EVP_AEAD_CTX_open(ctx_.get(), out.data(), &size, out.size(), nonce, 12, in.data(), in.size(), nullptr, 0)) return false;
        out.resize(size);
        return true;
    }

private:
    bssl::ScopedEVP_AEAD_CTX ctx_;
    uint32_t sealed_ = 0, opened_ = 0;
};

bool sendPairing(Link &link, uint8_t type, const uint8_t *data, size_t size) {
    std::vector<uint8_t> out(6 + size);
    out[0] = 1;
    out[1] = type;
    uint32_t length = htonl(uint32_t(size));
    memcpy(&out[2], &length, 4);
    memcpy(&out[6], data, size);
    return link.writeAll(out.data(), out.size());
}

bool readPairing(Link &link, uint8_t type, std::vector<uint8_t> &data) {
    uint8_t head[6];
    if (!link.readAll(head, sizeof head, 15000)) return false;
    uint32_t size;
    memcpy(&size, head + 2, 4);
    size = ntohl(size);
    if (head[1] != type || size == 0 || size > 16384 * 2) return false;
    data.resize(size);
    return link.readAll(data.data(), size, 15000);
}

}  // namespace

extern "C" int ap_pair(const char *host, int port, const char *code, const char *keyPem,
                       const char *name, char *guid, size_t guidSize, char *err, size_t errSize) {
    auto fail = [&](int value, const string &text) {
        setError(err, errSize, text);
        return value;
    };
    auto key = loadKey(keyPem);
    if (!key) return fail(AP_ERR_PROTOCOL, "This phone's key is damaged.");
    Link link;
    string error;
    if (!link.dial(host, port, 6000, error)) return fail(AP_ERR_NETWORK, error);
    if (!link.startTls(key.get(), 10000, error))
        return fail(AP_ERR_PROTOCOL, "That isn't the pairing port. Use the one shown with the pairing code.");

    std::vector<uint8_t> password(code, code + strlen(code));
    size_t digits = password.size();
    password.resize(digits + 64);
    if (!link.exportKey(&password[digits], 64)) return fail(AP_ERR_PROTOCOL, "The secure connection failed.");

    static const uint8_t client[] = "adb pair client", server[] = "adb pair server";
    bssl::UniquePtr<SPAKE2_CTX> spake(SPAKE2_CTX_new(spake2_role_alice, client, sizeof client, server, sizeof server));
    uint8_t mine[SPAKE2_MAX_MSG_SIZE], secret[SPAKE2_MAX_KEY_SIZE];
    size_t mineSize = 0, secretSize = 0;
    if (!SPAKE2_generate_msg(spake.get(), mine, &mineSize, sizeof mine, password.data(), password.size()))
        return fail(AP_ERR_PROTOCOL, "Pairing couldn't start.");
    std::vector<uint8_t> theirs;
    if (!sendPairing(link, 0, mine, mineSize) || !readPairing(link, 0, theirs))
        return fail(AP_ERR_PROTOCOL, "The device stopped pairing. Open a new pairing code and try again.");
    PairingCipher cipher;
    if (!SPAKE2_process_msg(spake.get(), secret, &secretSize, sizeof secret, theirs.data(), theirs.size()) ||
        !cipher.init(secret, secretSize))
        return fail(AP_ERR_PAIRING, "Wrong pairing code.");

    // One type byte, then the public key padded to a fixed size.
    std::vector<uint8_t> info(8192, 0), sealed, reply;
    string text = androidPublicKey(key.get(), name);
    memcpy(&info[1], text.data(), std::min<size_t>(text.size(), info.size() - 2));
    if (!cipher.seal(info, sealed) || !sendPairing(link, 1, sealed.data(), sealed.size()) || !readPairing(link, 1, reply) ||
        !cipher.open(reply, info) || info.size() != 8192)
        return fail(AP_ERR_PAIRING, "Wrong pairing code. Open a new code on the device and try again.");
    info.back() = 0;
    setError(guid, guidSize, reinterpret_cast<const char *>(&info[1]));
    return AP_OK;
}
