// SPDX-License-Identifier: MIT

// Wire-protocol fixture suite (C++ consumer).
//
// Drives sdk-cpp's `confeature::internal::ConfigFetcher` against each
// case in `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`.
// The corpus is the language-agnostic contract; this file is the C++
// consumer that maps the fetcher's `FetchStatus` + stringly-typed
// `FetchResult.error` onto the corpus's normalised
// `{fetched, notModified, failed}` x
// `{fetchFailed, timeout, parseFailed, invalidSdkKey}` vocabulary.
//
// See epic #146 (contract testing framework) + #148 slice 13 (this
// suite) + spec 112. Constitution Principle II (NON-NEGOTIABLE) +
// Principle IV (multi-SDK federation) + Principle VII (local-first
// quality gating).
//
// Layer choice: drives the fetcher directly (NOT ConfeatureClient),
// matching sdk-node / sdk-bun / sdk-deno / sdk-python / sdk-go /
// sdk-rust — the wire-cases corpus by name tests wire behaviour and
// the fetcher is sdk-cpp's wire layer. Driving the public client
// would add poll-service indirection that the corpus does not assert.
//
// Mock pattern: `MockServer` (mock_server.h), a loopback TCP socket serving
// canned responses over http or https. Catch2 v3 `TEST_CASE` + per-case
// `DYNAMIC_SECTION` gives each fixture entry its own named section in the
// test output.

#include <catch2/catch_test_macros.hpp>
#include <chrono>
#include <cstddef>
#include <fstream>
#include <nlohmann/json.hpp>
#include <optional>
#include <sstream>
#include <string>

#include "internal/config_fetcher.h"
#include "mock_server.h"
#include "tls_identity.h"
#include "wire_case_assertions.h"
#include "workspace_root.h"

using confeature::internal::ConfigFetcher;
using confeature::internal::FetchResult;
using confeature::tests::baseUrlFor;
using confeature::tests::fixturesPath;
using confeature::tests::MockServer;
using confeature::tests::redirectTo;
using confeature::tests::TlsIdentity;
using confeature::tests::trustTestIdentity;
using nlohmann::json;
namespace wire = confeature::tests::wire;
using namespace std::chrono_literals;

namespace {

constexpr const char* kWireTestSdkKey =
    "confeature-sdk-1-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA-BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

// The request target of a raw HTTP/1.1 request line, as sent.
std::string requestTarget(const std::string& rawRequest) {
  const auto start = rawRequest.find(' ');
  const auto end = rawRequest.find(' ', start + 1);
  if (start == std::string::npos || end == std::string::npos) {
    return {};
  }
  return rawRequest.substr(start + 1, end - start - 1);
}

// A header's value in a raw request, or nullopt when it is absent. libcurl
// writes header names as given, so the match is on the exact name.
std::optional<std::string> headerValue(const std::string& rawRequest, const std::string& name) {
  const auto at = rawRequest.find("\r\n" + name + ": ");
  if (at == std::string::npos) {
    return std::nullopt;
  }
  const auto from = at + name.size() + 4;
  return rawRequest.substr(from, rawRequest.find("\r\n", from) - from);
}

// Resolves a case's response body — either inlined raw text (`body`)
// or a reference to a sibling fixture (`bodyRef`). Either may be null
// for 304-style responses.
std::string resolveBody(const json& server) {
  if (server.contains("bodyRef") && !server["bodyRef"].is_null()) {
    const auto refPath = fixturesPath() / server["bodyRef"].get<std::string>();
    std::ifstream stream(refPath);
    REQUIRE(stream.is_open());
    std::ostringstream buf;
    buf << stream.rdbuf();
    return buf.str();
  }
  if (server.contains("body") && !server["body"].is_null()) {
    return server["body"].get<std::string>();
  }
  return std::string();
}

// Crafts a canned HTTP/1.1 response from a case's `server` block.
std::string buildResponse(const json& server, const std::string& body) {
  std::ostringstream os;
  const auto status = server.at("status").get<int>();
  os << "HTTP/1.1 " << status << " ";
  // Reason phrase — Catch2's failure messages only echo what we send,
  // so make it human-friendly. libcurl ignores it.
  switch (status) {
    case 200:
      os << "OK";
      break;
    case 304:
      os << "Not Modified";
      break;
    case 404:
      os << "Not Found";
      break;
    case 503:
      os << "Service Unavailable";
      break;
    default:
      os << "Unknown";
      break;
  }
  os << "\r\n";
  if (server.contains("headers") && server["headers"].is_object()) {
    for (auto it = server["headers"].begin(); it != server["headers"].end(); ++it) {
      // libcurl already strips Content-Length on 304, but be explicit:
      // we set Content-Length explicitly below.
      const auto& name = it.key();
      if (name == "Content-Length") {
        continue;
      }
      os << name << ": " << it.value().get<std::string>() << "\r\n";
    }
  }
  os << "Content-Length: " << body.size() << "\r\n";
  os << "Connection: close\r\n";
  os << "\r\n";
  os << body;
  return os.str();
}

// Fills a redirect's Location template: `{origin}` is the host and port of
// the server on the scheme the target names, `{samePath}` the path as sent.
std::string redirectLocation(std::string location, const MockServer& origin,
                             const MockServer& httpTarget, const std::string& path) {
  const bool downgrade = location.rfind("http://", 0) == 0;
  const auto fill = [&location](const std::string& field, const std::string& value) {
    const auto at = location.find(field);
    REQUIRE(at != std::string::npos);
    location.replace(at, field.size(), value);
  };
  const auto port = downgrade ? httpTarget.port() : origin.port();
  fill("{origin}", "127.0.0.1:" + std::to_string(port));
  fill("{samePath}", path);
  return location;
}

// The two servers of one case: the origin on the scheme the case asks for,
// and the http target its redirect may name.
class CaseServers {
 public:
  CaseServers(const json& wireCase, const std::string& sdkKey)
      : origin_(schemeOf(wireCase) == "https" ? &TlsIdentity::shared() : nullptr),
        redirected_(wireCase.at("server").contains("redirect")) {
    const auto& server = wireCase.at("server");
    const auto answer = buildResponse(server, resolveBody(server));
    // A valid answer, so a fetcher that follows a downgrade succeeds there.
    httpTarget_.setFallback(answer);
    if (redirected_) {
      const auto& redirect = server.at("redirect");
      const auto location = redirectLocation(redirect.at("location").get<std::string>(), origin_,
                                             httpTarget_, wire::requestPathFor(wireCase, sdkKey));
      targetIsOrigin_ = location.rfind(baseUrlFor(origin_), 0) == 0;
      origin_.enqueue(redirectTo(location, redirect.at("status").get<int>()));
    }
    origin_.setFallback(answer);
  }

  // Runs `fetcher`'s one fetch while both servers are up.
  FetchResult serve(ConfigFetcher& fetcher, const std::optional<std::string>& previousEtag) {
    httpTarget_.start();
    origin_.start();
    FetchResult result = fetcher.fetch(previousEtag);
    origin_.stop();
    httpTarget_.stop();
    return result;
  }

  // What the servers saw. The origin receives exactly one request, and one
  // more when it is the target of its own redirect.
  wire::SentRequest sent() const {
    const auto requests = origin_.requests();
    REQUIRE(requests.size() == (targetIsOrigin_ ? 2U : 1U));
    wire::SentRequest sent{wire::pathOf(requestTarget(requests.front())),
                           headerValue(requests.front(), "If-None-Match"), origin_.scheme()};
    if (redirected_) {
      sent.redirect =
          wire::ServedRedirect{origin_.unservedResponses() == 0, httpTarget_.requestCount()};
    }
    return sent;
  }

  MockServer& origin() { return origin_; }

 private:
  static std::string schemeOf(const json& wireCase) {
    const auto scheme = wireCase.at("given").value("originScheme", "http");
    INFO(wireCase.at("id").get<std::string>() << ": unsupported given.originScheme " << scheme);
    REQUIRE((scheme == "http" || scheme == "https"));
    return scheme;
  }

  MockServer origin_;
  MockServer httpTarget_;
  bool redirected_;
  bool targetIsOrigin_{false};
};

}  // namespace

TEST_CASE("wire-cases.json — a field this consumer does not read fails the case", "[wire_cases]") {
  // Proves the strict field check fails closed (#803 FR-003).
  const auto expected = json::parse(R"({"outcome":"fetched","requestPath":"/p","bogus":1})");
  REQUIRE(wire::firstUnknownField(expected, wire::kKnownExpectedFields) == std::string("bogus"));
  const auto given =
      json::parse(R"({"previousEtag":null,"sdkKey":"k","baseUrl":"b","originScheme":"https"})");
  REQUIRE_FALSE(wire::firstUnknownField(given, wire::kKnownGivenFields).has_value());
}

TEST_CASE("wire-cases.json — the error mapping fails closed", "[wire_cases]") {
  // A reason the mapping does not know is "unknown", which fails its case,
  // never a silent fetchFailed (#924).
  REQUIRE(wire::cppErrorToClass("cancelled") == "unknown");
  REQUIRE(wire::cppErrorToClass("") == "unknown");
  REQUIRE(wire::cppErrorToClass("HTTP 403") == "invalidSdkKey");
  REQUIRE(wire::cppErrorToClass("HTTP 503") == "fetchFailed");
  REQUIRE(wire::cppErrorToClass("insecure_redirect") == "fetchFailed");
}

TEST_CASE("wire-cases.json — wire-protocol conformance (sdk-cpp)", "[wire_cases]") {
  // Cross-language gate: wire-cases.json drives every Confeature SDK
  // wire-layer test. This consumer maps the C++ fetcher's outcome onto
  // the normalised vocabulary. Any drift here is a Principle II
  // regression — fix the SDK, never mutate the corpus.
  const auto corpus = wire::loadCorpus();
  REQUIRE(corpus.is_object());
  REQUIRE(corpus.contains("cases"));
  REQUIRE(corpus["cases"].is_array());
  // The whole corpus: a case left out would pass unseen.
  REQUIRE(corpus["cases"].size() == 19);

  for (const auto& wireCase : corpus["cases"]) {
    const auto id = wireCase.at("id").get<std::string>();
    DYNAMIC_SECTION(id) {
      wire::requireKnownFields(wireCase);
      const auto sdkKey = wire::sdkKeyFor(wireCase, kWireTestSdkKey);
      CaseServers servers(wireCase, sdkKey);

      // The `server.behavior` adapter. An unrecognised value FAILS the case:
      // it never falls through to "respond".
      const auto behavior = wireCase.at("server").value("behavior", "respond");
      // CURLOPT_TIMEOUT takes whole seconds, so 1 s is the smallest deadline
      // that ends a fetch the server never answers.
      std::chrono::seconds requestTimeout = 5s;
      if (behavior == "timeout") {
        servers.origin().setBehavior(MockServer::Behavior::Timeout);
        requestTimeout = 1s;
      } else if (behavior == "close-mid-response") {
        servers.origin().setBehavior(MockServer::Behavior::CloseMidResponse);
      } else if (behavior != "respond") {
        FAIL("wire-cases: unsupported server.behavior '" << behavior << "' — no adapter");
      }

      INFO("wire case " << id);
      ConfigFetcher fetcher(sdkKey, "0.0.0-wire-test", baseUrlFor(servers.origin()), requestTimeout,
                            nullptr, trustTestIdentity);
      const FetchResult result = servers.serve(fetcher, wire::previousEtagOf(wireCase));
      wire::assertWireCase(wireCase, sdkKey, servers.sent(), result);
    }
  }
}
