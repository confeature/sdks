# frozen_string_literal: true

# SPDX-License-Identifier: MIT

# Wire-protocol fixture suite (Ruby consumer).
#
# Drives `Confeature::Internal::ConfigFetcher` against each case in
# `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The
# corpus is the language-agnostic contract; this file is the Ruby
# consumer that maps the fetcher's `FetchResult` (status symbol +
# stringly-typed `error` reason) onto the corpus's normalised
# `{fetched, notModified, failed}` x
# `{fetchFailed, timeout, parseFailed, invalidSdkKey}` vocabulary.
#
# Layer choice: this drives the fetcher directly (NOT the public
# `Confeature::Client`), matching what sdk-node / sdk-browser-js /
# sdk-bun / sdk-deno / sdk-python / sdk-go already do — the
# wire-cases corpus by name tests wire behaviour, and the fetcher is
# sdk-ruby's wire layer. Driving the public Client would add
# poll-service indirection that the corpus does not assert.
#
# What a case's `expected` block means lives in `WireCaseAssertions`
# (wire_case_assertions.rb), shared with the live suite
# (wire_cases_live_spec.rb, #920) so both are judged by the same rules.
#
# See epic #146 (contract testing framework) + #148 slice 9 (this
# suite) + spec 112.

require "json"

require_relative "../loopback_server"
require_relative "wire_case_assertions"

RSpec.describe "wire-cases.json contract (Ruby)" do
  include LoopbackServer::Examples
  include WireCaseAssertions

  WIRE_SDK_KEY = SpecHelpers::SAMPLE_SDK_KEY
  WIRE_BASE_URL = "https://cdn.wire-test.confeature.io"
  # Maps the corpus's `server.behavior` discriminator (#490) onto the
  # WebMock mock transport. Mirrors the sdk-go behaviour adapter
  # (commit a804507):
  #
  #   - "respond" (default / absent) — deliver status + headers + body
  #     (the original behaviour).
  #   - "timeout" — the server never responds; WebMock's `to_timeout`
  #     raises `Net::OpenTimeout`, which the fetcher's rescue maps to a
  #     timeout-class reason ("Net::OpenTimeout" includes "Timeout").
  #   - "close-mid-response" — the connection drops mid-body; WebMock
  #     raises `EOFError` (a transport/body-read failure), which the
  #     fetcher classifies as fetchFailed — NOT parseFailed, because a
  #     truncated body is not a JSON-shape error.
  #
  # An unrecognised behaviour FAILS the case loudly — it MUST NEVER
  # fall through to the respond path (the corpus would otherwise pass a
  # case it does not actually exercise).
  def stub_for_behavior(server, body, base_url)
    stub = stub_request(:get, %r{\A#{Regexp.escape(base_url.chomp("/"))}/})
    case server["behavior"] || "respond"
    when "respond"
      return_kwargs = { status: server["status"], headers: server["headers"] || {} }
      return_kwargs[:body] = body unless body.nil?
      stub.to_return(**return_kwargs)
    when "timeout"
      stub.to_timeout
    when "close-mid-response"
      stub.to_raise(EOFError.new("connection reset mid-response"))
    else
      raise "wire-cases: unsupported server.behavior #{server["behavior"].inspect} — no adapter"
    end
    stub
  end

  def build_fetcher(sdk_key, base_url)
    Confeature::Internal::ConfigFetcher.new(
      sdk_key: sdk_key,
      version: "0.0.0-wire-test",
      logger: SpecHelpers::SilentLogger.new,
      base_url: base_url,
      request_timeout_seconds: 5.0
    )
  end

  # URL shape: ConfigCat's <baseUrl>/configuration-files/<sdkKey>/
  # config_v6.json (#803). The corpus pins the prefix and the exact
  # PARSED path (query excluded — #807 may add one). WebMock records the
  # URI with an explicit default port; drop it before the prefix check.
  #
  # The path is compared AS SENT: `sent_targets` holds the request
  # targets handed to `Net::HTTP::Get` — the bytes Net::HTTP writes on
  # the request line. WebMock's recorded URI is normalised (it decodes
  # `%2C %3B %21 %27 %28 %29 %2A`), so it cannot pin the escaping.
  def assert_request_url(request, fetcher, sent_targets, wire_case, sdk_key)
    expected = wire_case["expected"]
    uri = request.uri
    uri = uri.omit(:port) if uri.port == uri.default_port
    expect(sent_targets.size).to eq(1), "expected one request sent, got #{sent_targets.size}"
    sent_path = sent_targets.first.to_s.split("?", 2).first
    expect(URI.parse(fetcher.url).path).to eq(expected["requestPath"]) if expected.key?("requestPath")
    assert_request(wire_case, path: sent_path, url: uri.to_s, sdk_key: sdk_key)
  end

  # Records the request target of every `Net::HTTP::Get` built.
  def record_sent_targets
    sent_targets = []
    allow(Net::HTTP::Get).to receive(:new).and_wrap_original do |original, target, *rest|
      sent_targets << target
      original.call(target, *rest)
    end
    sent_targets
  end

  # The case ON THE WIRE: a real Net::HTTP talks to a server on 127.0.0.1
  # that answers with the case's OWN `server` status, headers and body, so a
  # 404, a 304, an ETag rotation or a redirect travels a real socket (over
  # TLS when the case asks for an https origin) and a real Net::HTTP response
  # parse, not a WebMock stub.
  #
  # The http target of a redirect gives the case's valid answer, so a fetcher
  # that follows a downgrade succeeds there and fails the case. Its request
  # count is nil until the origin has sent the redirect.
  def round_trip(wire_case)
    redirect_sent = false
    answer = wire_answer(wire_case["server"])
    http_target = LoopbackServer.new("http") { answer }
    origin = LoopbackServer.new(wire_case["given"]["originScheme"] || "http") do |request|
      redirect = wire_case["server"]["redirect"]
      next answer if redirect.nil? || redirect_sent

      redirect_sent = true
      redirect_answer(redirect, request, origin, http_target)
    end
    sdk_key = WireCaseAssertions.sdk_key_for(wire_case, WIRE_SDK_KEY)
    result = with_loopback_servers(origin, http_target) do
      build_fetcher(sdk_key, origin.url).fetch(wire_case["given"]["previousEtag"])
    end
    { origin: origin, result: result, downgrade_requests: (http_target.requests.size if redirect_sent) }
  end

  def wire_answer(case_server)
    LoopbackServer.response(
      Integer(case_server["status"]), case_server["headers"] || {}, resolve_body(case_server).to_s
    )
  end

  # The corpus's `Location` template: `{origin}` is the target's host and
  # port, `{samePath}` the path and query as sent.
  def redirect_answer(redirect, request, origin, http_target)
    target = redirect["location"].start_with?("http://") ? http_target : origin
    location = redirect["location"].gsub("{origin}", target.authority).gsub("{samePath}", request.target)
    LoopbackServer.response(redirect["status"], "Location" => location)
  end

  CORPUS = WireCaseAssertions.load_corpus

  CORPUS["pending"].each do |id, ticket|
    it "case #{id} is pending (#{ticket}): this reader cannot read it yet" do
      skip "pending (#{ticket}) — wire-cases-pending.json"
    end
  end

  CORPUS["cases"].each do |wire_case|
    describe "case #{wire_case["id"]}" do
      # The raw request line must carry expected.requestPath byte for byte —
      # non-ASCII key bytes included (é€😀 in request-path-malformed-key) —
      # so Net::HTTP neither re-encodes nor normalises the path the fetcher
      # built. `given.baseUrl` is not used here (the server is on 127.0.0.1):
      # `requestUrlPrefix` is asserted by the stubbed example.
      if (wire_case["server"]["behavior"] || "respond") == "respond"
        it "round-trips its status, headers and body over a raw socket", :aggregate_failures do
          assert_known_fields(wire_case)
          sdk_key = WireCaseAssertions.sdk_key_for(wire_case, WIRE_SDK_KEY)
          trip = round_trip(wire_case)
          sent = trip[:origin].requests.first
          expect(sent).not_to be_nil, "case #{wire_case["id"]}: no request reached the origin"
          expect(sent&.line.to_s).to start_with("GET ").and end_with(" HTTP/1.1\r\n")
          expect(sent&.target.to_s.split("?", 2).first.to_s)
            .to eq(WireCaseAssertions.request_path_for(wire_case, sdk_key).b)
          assert_if_none_match(sent&.headers.to_h["if-none-match"], wire_case["expected"])
          assert_redirect(wire_case, scheme: trip[:origin].scheme, downgrade_requests: trip[:downgrade_requests])
          assert_outcome(wire_case, trip[:result], sdk_key: sdk_key)
        end
      end

      # A redirect needs an origin on its own scheme and a target that counts,
      # which only the round trip above serves.
      if wire_case["server"]["redirect"]
        behavior = wire_case["server"]["behavior"] || "respond"
        raise "#{wire_case["id"]}: server.redirect is defined only with behavior respond" if behavior != "respond"

        next
      end

      # `it` description is the corpus's case description — surfaces the
      # full contract intent in the rspec output. `aggregate_failures`
      # is used to keep the request- and outcome-side assertions inside
      # a single `it` block: the contract is one round-trip per case,
      # and surfacing every drift in one report makes diagnosing a
      # broken wire layer dramatically easier than chasing seven
      # sequential failures.
      it(wire_case["description"], :aggregate_failures) do
        given = wire_case["given"]
        server = wire_case["server"]
        expected = wire_case["expected"]

        assert_known_fields(wire_case)

        sdk_key = WireCaseAssertions.sdk_key_for(wire_case, WIRE_SDK_KEY)
        base_url = given["baseUrl"] || WIRE_BASE_URL
        body = resolve_body(server)
        stub = stub_for_behavior(server, body, base_url)

        sent_targets = record_sent_targets
        fetcher = build_fetcher(sdk_key, base_url)
        result = fetcher.fetch(given["previousEtag"])
        fetcher.close

        # ---- Request-side assertions ------------------------------------
        expect(stub).to have_been_requested.once
        request = WebMock::RequestRegistry.instance.requested_signatures.hash.keys.first
        expect(request).not_to be_nil

        assert_request_url(request, fetcher, sent_targets, wire_case, sdk_key)

        assert_if_none_match(request.headers["If-None-Match"], expected)

        # ---- Outcome assertions -----------------------------------------
        assert_outcome(wire_case, result, sdk_key: sdk_key)
      end
    end
  end
end
