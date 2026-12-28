# frozen_string_literal: true

# SPDX-License-Identifier: MIT

require_relative "loopback_server"

# The config URL holds the SDK key, so these examples check where each hop of
# a redirect chain goes, against real servers on 127.0.0.1.
RSpec.describe Confeature::Internal::ConfigFetcher do
  include LoopbackServer::Examples

  let(:captured) { [] }

  def fetch(base_url, key: SpecHelpers::SAMPLE_SDK_KEY, timeout: 5.0, etag: nil)
    described_class.new(
      sdk_key: key, version: "0.0.0-test", logger: SpecHelpers::CapturingLogger.new(captured),
      base_url: base_url, request_timeout_seconds: timeout
    ).fetch(etag)
  end

  def redirect_to(location, status = 302)
    LoopbackServer.response(status, "Location" => location)
  end

  # A server with a valid answer: a fetcher that asks it for the config
  # succeeds.
  def config_server(scheme)
    LoopbackServer.new(scheme) { LoopbackServer.response(200, { "ETag" => '"moved"' }, '{"f":{}}') }
  end

  def expect_one_key_free_line(reason, key)
    expect(captured.size).to eq(1), "want one log line, got #{captured.size}"
    expect(captured.first).to include("reason=#{reason}")
    (SpecHelpers.key_secrets(key) + ["://", "127.0.0.1"]).each do |secret|
      expect(captured.first).not_to include(secret)
    end
  end

  # `https_hops` is how many https redirects come before the last one.
  # `last` turns the http target's authority and the path into its Location.
  downgrades = {
    "on the first hop" => { https_hops: 0 },
    "after an https redirect (https, https, http)" => { https_hops: 1 },
    "on the hop after the last one allowed" => { https_hops: 10 },
    "written HTTP://" => { https_hops: 0, target_scheme: "HTTP" },
    "from a base URL written HTTPS://" => { https_hops: 0, base_scheme: "HTTPS" },
    "to a scheme that is not http" => { https_hops: 0, target_scheme: "ftp" }
  }

  [SpecHelpers::SAMPLE_SDK_KEY, SpecHelpers::SAMPLE_CONFIGCAT_SHAPED_SDK_KEY].each do |key|
    downgrades.each do |name, shape|
      it "refuses a redirect that leaves https #{name} (#{key[0, 15]})", :aggregate_failures do
        plain = config_server("http")
        origin = LoopbackServer.new("https") do |request|
          last = origin.requests.size > shape[:https_hops]
          authority = "#{shape.fetch(:target_scheme, "http")}://#{plain.authority}" if last
          redirect_to("#{authority}#{request.target}")
        end
        base_url = "#{shape.fetch(:base_scheme, "https")}://#{origin.authority}"
        result = with_loopback_servers(origin, plain) { fetch(base_url, key: key) }

        expect(plain.requests.size).to eq(0),
                                       "requests to the http target: expected 0, got #{plain.requests.size}"
        expect(origin.requests.size).to eq(shape[:https_hops] + 1)
        expect(result.to_h).to eq(status: :failed, body: nil, etag: nil, error: "insecure_redirect")
        expect_one_key_free_line("insecure_redirect", key)
      end
    end
  end

  {
    "https to another https host" => %w[https https],
    "http to http, the choice of a base URL on http" => %w[http http],
    "http to https" => %w[http https]
  }.each do |name, (from, to)|
    it "follows a redirect from #{name}, with the ETag and no Referer", :aggregate_failures do
      target = config_server(to)
      origin = LoopbackServer.new(from) { redirect_to("#{target.url}/moved?v=1") }
      result = with_loopback_servers(origin, target) { fetch(origin.url, etag: '"v1"') }

      expect([result.status, result.etag]).to eq([:fetched, '"moved"'])
      expect(target.requests.map(&:target)).to eq(["/moved?v=1"])
      expect(target.requests.first.headers).to include("if-none-match" => '"v1"')
      expect(target.requests.first.headers).not_to include("referer")
      expect(captured).to be_empty
    end
  end

  it "resolves a //host/path target with the scheme of the hop it answers", :aggregate_failures do
    target = config_server("https")
    origin = LoopbackServer.new("https") { redirect_to("//#{target.authority}/moved") }
    result = with_loopback_servers(origin, target) { fetch(origin.url) }

    expect(result.status).to eq(:fetched), "error=#{result.error.inspect}"
    expect(target.requests.map(&:target)).to eq(["/moved"])
  end

  [301, 302, 303, 307, 308].each do |status|
    it "follows a #{status}" do
      target = config_server("https")
      origin = LoopbackServer.new("https") { redirect_to(target.url, status) }
      expect(with_loopback_servers(origin, target) { fetch(origin.url) }.status).to eq(:fetched)
    end
  end

  it "follows 10 redirects and gives up on the 11th", :aggregate_failures do
    key = SpecHelpers::SAMPLE_CONFIGCAT_SHAPED_SDK_KEY
    origin = LoopbackServer.new("https") { |request| redirect_to(request.target) }
    result = with_loopback_servers(origin) { fetch(origin.url, key: key) }

    expect([result.status, result.error]).to eq([:failed, "too_many_redirects"])
    expect(origin.requests.size).to eq(11)
    expect_one_key_free_line("too_many_redirects", key)
  end

  ["https://exa mple.invalid/x", "https://[::1", "https://"].each do |location|
    it "does not request the target #{location.inspect}", :aggregate_failures do
      origin = LoopbackServer.new("https") { redirect_to(location) }
      result = with_loopback_servers(origin) { fetch(origin.url) }

      expect([result.status, result.error]).to eq([:failed, "invalid_request"])
      expect(origin.requests.size).to eq(1)
      expect_one_key_free_line("invalid_request", SpecHelpers::SAMPLE_SDK_KEY)
    end
  end

  it "reports a 302 with no Location as HTTP 302" do
    origin = LoopbackServer.new("https") { LoopbackServer.response(302) }
    expect(with_loopback_servers(origin) { fetch(origin.url) }.error).to eq("HTTP 302")
  end

  it "gives the whole chain one time limit, and sends nothing after it", :aggregate_failures do
    origin = LoopbackServer.new("https") do |request|
      sleep 0.5
      redirect_to(request.target)
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = with_loopback_servers(origin) do
      fetch(origin.url, timeout: 2.0).tap { sleep 0.7 }
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    expect([result.status, result.error]).to eq([:failed, "timeout"])
    expect(origin.requests.size).to be_between(2, 4)
    expect(elapsed).to be < 4.7
    expect_one_key_free_line("timeout", SpecHelpers::SAMPLE_SDK_KEY)
  end

  # WebMock reads every real response to its end, so it is off here.
  it "does not wait for the body of a redirect", :aggregate_failures do
    target = config_server("https")
    origin = LoopbackServer.new("https") do |_request, socket|
      socket.write("HTTP/1.1 302 Found\r\nLocation: #{target.url}\r\nContent-Length: 10\r\n\r\n")
      sleep
    end
    WebMock.disable!
    result = with_loopback_servers(origin, target) { fetch(origin.url) }

    expect(result.status).to eq(:fetched), "error=#{result.error.inspect}"
  ensure
    WebMock.enable!
  end
end
