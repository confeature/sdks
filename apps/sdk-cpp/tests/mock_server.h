// SPDX-License-Identifier: MIT
#ifndef CONFEATURE_TESTS_MOCK_SERVER_H_
#define CONFEATURE_TESTS_MOCK_SERVER_H_

// A minimal blocking HTTP/1.1 server on a loopback socket, in clear text or
// over TLS. It serves canned responses, one for each connection, and keeps
// every request so a test can assert on what was really sent.

#include <arpa/inet.h>
#include <netinet/in.h>
#include <openssl/ssl.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <catch2/catch_test_macros.hpp>
#include <cerrno>
#include <condition_variable>
#include <csignal>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <deque>
#include <iostream>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "tls_identity.h"

namespace confeature::tests {

// One accepted connection, which it closes. Over TLS when given a context.
class MockConnection {
 public:
  MockConnection(int descriptor, SSL_CTX* tls)
      : descriptor_(descriptor), ssl_(tls == nullptr ? nullptr : SSL_new(tls), SSL_free) {
#ifdef SO_NOSIGPIPE
    int yes = 1;
    ::setsockopt(descriptor_, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    open_ = tls == nullptr || (ssl_ != nullptr && SSL_set_fd(ssl_.get(), descriptor_) == 1 &&
                               SSL_accept(ssl_.get()) == 1);
  }

  ~MockConnection() {
    if (ssl_ != nullptr && open_) {
      SSL_shutdown(ssl_.get());
    }
    ::close(descriptor_);
  }

  MockConnection(const MockConnection&) = delete;
  MockConnection& operator=(const MockConnection&) = delete;

  // False when the peer did not complete the TLS handshake.
  bool open() const { return open_; }

  // Reads up to the end of the request headers.
  std::string readRequest() {
    std::string raw;
    char buf[4096];
    while (raw.find("\r\n\r\n") == std::string::npos && raw.size() <= (1 << 16)) {
      const auto n = ssl_ != nullptr ? SSL_read(ssl_.get(), buf, sizeof(buf))
                                     : ::recv(descriptor_, buf, sizeof(buf), 0);
      if (n <= 0) {
        break;
      }
      raw.append(buf, static_cast<std::size_t>(n));
    }
    return raw;
  }

  // Sends all of `bytes`, or stops when the peer hangs up.
  void send(const std::string& bytes) {
    std::size_t sent = 0;
    while (sent < bytes.size()) {
      const std::size_t size = std::min(bytes.size() - sent, std::size_t{1} << 16);
      const auto n = ssl_ != nullptr
                         ? SSL_write(ssl_.get(), bytes.data() + sent, static_cast<int>(size))
                         : ::send(descriptor_, bytes.data() + sent, size, 0);
      if (n <= 0) {
        return;
      }
      sent += static_cast<std::size_t>(n);
    }
  }

 private:
  int descriptor_;
  std::unique_ptr<SSL, decltype(&SSL_free)> ssl_;
  bool open_{false};
};

class MockServer {
 public:
  // Serves http, or https when given an identity.
  explicit MockServer(const TlsIdentity* identity = nullptr) : identity_(identity) {
    sock_ = ::socket(AF_INET, SOCK_STREAM, 0);
    REQUIRE(sock_ >= 0);
    int yes = 1;
    REQUIRE(::setsockopt(sock_, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == 0);
    sockaddr_in addr = loopback(0);
    REQUIRE(::bind(sock_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) == 0);
    socklen_t len = sizeof(addr);
    REQUIRE(::getsockname(sock_, reinterpret_cast<sockaddr*>(&addr), &len) == 0);
    port_ = ntohs(addr.sin_port);
    REQUIRE(::listen(sock_, 4) == 0);
  }

  ~MockServer() {
    stop();
    if (sock_ >= 0) {
      ::close(sock_);
    }
  }

  MockServer(const MockServer&) = delete;
  MockServer& operator=(const MockServer&) = delete;

  void enqueue(std::string response) {
    const std::lock_guard<std::mutex> guard(responsesMutex_);
    responses_.push_back(std::move(response));
  }

  // Served on every connection once the queue is empty (default: 500).
  void setFallback(std::string response) {
    const std::lock_guard<std::mutex> guard(responsesMutex_);
    fallback_ = std::move(response);
  }

  // How the server acts on a connection once it has read the request, after
  // the corpus's `server.behavior`:
  //   - Respond          : send the next canned response (default).
  //   - Timeout          : never reply, so the client's own timeout ends the
  //                        fetch.
  //   - CloseMidResponse : announce a larger Content-Length than the bytes
  //                        sent, then close, so the transfer fails before the
  //                        body can be parsed.
  enum class Behavior { Respond, Timeout, CloseMidResponse };

  void setBehavior(Behavior behavior) { behavior_ = behavior; }

  void start() {
    thread_ = std::thread([this]() { run(); });
  }

  void stop() {
    if (!thread_.joinable()) {
      return;
    }
    stopping_.store(true);
    // Release a connection the Timeout behaviour is holding.
    {
      const std::lock_guard<std::mutex> guard(releaseMutex_);
      released_ = true;
    }
    releaseCv_.notify_all();
    wakeAccept();
    thread_.join();
  }

  // Every request so far, oldest first.
  std::vector<std::string> requests() const {
    const std::lock_guard<std::mutex> guard(requestsMutex_);
    return requests_;
  }

  std::string lastRequest() const {
    const auto all = requests();
    return all.empty() ? std::string() : all.back();
  }

  std::size_t requestCount() const { return requests().size(); }

  // How many queued responses were never asked for.
  std::size_t unservedResponses() const {
    const std::lock_guard<std::mutex> guard(responsesMutex_);
    return responses_.size();
  }

  std::uint16_t port() const { return port_; }

  std::string scheme() const { return identity_ == nullptr ? "http" : "https"; }

 private:
  static sockaddr_in loopback(std::uint16_t port) {
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    return addr;
  }

  // Connects to the server itself, so a blocked accept() returns.
  void wakeAccept() const {
    const int wake = ::socket(AF_INET, SOCK_STREAM, 0);
    if (wake < 0) {
      return;
    }
    sockaddr_in addr = loopback(port_);
    if (::connect(wake, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
      // Not fatal: a refused wake means the accept loop already exited.
      std::cerr << "test server: wake connect failed: " << std::strerror(errno) << '\n';
    }
    ::close(wake);
  }

  void run() {
    // Writing to a peer that hung up must fail the write, not end the test
    // process. Where the signal goes to the writing thread, which is this one,
    // blocking it is enough; elsewhere the connection sets SO_NOSIGPIPE.
    sigset_t ignored;
    sigemptyset(&ignored);
    sigaddset(&ignored, SIGPIPE);
    pthread_sigmask(SIG_BLOCK, &ignored, nullptr);
    while (!stopping_.load()) {
      const int client = ::accept(sock_, nullptr, nullptr);
      if (client < 0) {
        continue;
      }
      if (stopping_.load()) {
        ::close(client);
        return;
      }
      MockConnection connection(client,
                                identity_ == nullptr ? nullptr : identity_->serverContext());
      if (connection.open()) {
        handleOne(connection);
      }
    }
  }

  void handleOne(MockConnection& connection) {
    {
      std::string raw = connection.readRequest();
      const std::lock_guard<std::mutex> guard(requestsMutex_);
      requests_.push_back(std::move(raw));
    }
    switch (behavior_) {
      case Behavior::Respond:
        connection.send(nextResponse());
        break;
      case Behavior::Timeout: {
        std::unique_lock<std::mutex> lock(releaseMutex_);
        releaseCv_.wait(lock, [this]() { return released_; });
        break;
      }
      case Behavior::CloseMidResponse:
        connection.send(
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: application/json\r\n"
            "Content-Length: 4096\r\n"
            "\r\n"
            "{\"p\":{\"s\":\"partial");
        break;
    }
  }

  std::string nextResponse() {
    const std::lock_guard<std::mutex> guard(responsesMutex_);
    if (responses_.empty()) {
      return fallback_;
    }
    std::string response = std::move(responses_.front());
    responses_.pop_front();
    return response;
  }

  const TlsIdentity* identity_;
  int sock_{-1};
  std::uint16_t port_{0};
  std::thread thread_;
  std::atomic<bool> stopping_{false};
  Behavior behavior_{Behavior::Respond};

  mutable std::mutex responsesMutex_;
  std::deque<std::string> responses_;
  std::string fallback_{
      "HTTP/1.1 500 Internal Server Error\r\n"
      "Content-Length: 0\r\n"
      "Connection: close\r\n"
      "\r\n"};

  mutable std::mutex requestsMutex_;
  std::vector<std::string> requests_;

  std::mutex releaseMutex_;
  std::condition_variable releaseCv_;
  bool released_{false};
};

inline std::string baseUrlFor(const MockServer& server) {
  return server.scheme() + "://127.0.0.1:" + std::to_string(server.port());
}

// A redirect answer with an empty body.
inline std::string redirectTo(const std::string& location, int status = 302) {
  return "HTTP/1.1 " + std::to_string(status) + " Redirect\r\nLocation: " + location +
         "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
}

}  // namespace confeature::tests

#endif  // CONFEATURE_TESTS_MOCK_SERVER_H_
