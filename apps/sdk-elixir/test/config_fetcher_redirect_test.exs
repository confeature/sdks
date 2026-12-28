# SPDX-License-Identifier: MIT

defmodule Confeature.Internal.ConfigFetcherRedirectTest do
  @moduledoc """
  The config URL holds the SDK key, so these tests check where each hop of a
  redirect chain goes, against real servers on the loopback interface.
  """

  use ExUnit.Case, async: false

  alias Confeature.Internal.ConfigFetcher
  alias Confeature.Logger, as: ConfLogger
  alias Confeature.Test.LoopbackServer
  alias Confeature.TestHelpers

  @legacy_key TestHelpers.sample_sdk_key()
  @configcat_key "configcat-sdk-1/FAKEfixtureKeyNotRea01/FAKEfixtureKeyNotRea02"

  setup do
    LoopbackServer.trust_certificate!()
  end

  defp fetch(base_url, opts \\ []) do
    {:ok, io} = StringIO.open("")

    result =
      [
        sdk_key: Keyword.get(opts, :sdk_key, @legacy_key),
        version: "0.0.0-test",
        logger: ConfLogger.new(level: :debug, io_device: io),
        base_url: base_url,
        request_timeout_seconds: Keyword.get(opts, :timeout, 5.0)
      ]
      |> ConfigFetcher.new()
      |> ConfigFetcher.fetch(opts[:etag])

    {_, log} = StringIO.contents(io)
    {result, log}
  end

  defp redirect_to(location, status \\ 302),
    do: LoopbackServer.response(status, [{"Location", location}])

  # A server with a valid answer: a fetcher that asks it for the config
  # succeeds.
  defp config_server(scheme) do
    LoopbackServer.start(scheme, fn _request ->
      LoopbackServer.response(200, [{"ETag", ~s("moved")}], ~s({"f":{}}))
    end)
  end

  defp assert_failed({result, log}, reason, sdk_key \\ @legacy_key) do
    assert result == %ConfigFetcher.Result{status: :failed, error: reason}
    assert [line] = String.split(log, "\n", trim: true)
    assert line =~ "reason=#{reason}"
    secrets = Enum.filter(String.split(sdk_key, "/"), &(byte_size(&1) > 20))

    for secret <- [sdk_key, "://", "localhost" | secrets] do
      refute String.contains?(line, secret), "the log line carries the key or a URL"
    end
  end

  # {name, how many https redirects come first, base scheme, last target's scheme}
  downgrades = [
    {"on the first hop", 0, "https", "http"},
    {"after an https redirect (https, https, http)", 1, "https", "http"},
    {"on the hop after the last one allowed", 10, "https", "http"},
    {"written HTTP://", 0, "https", "HTTP"},
    {"from a base URL written HTTPS://", 0, "HTTPS", "http"},
    {"to a scheme that is not http", 0, "https", "ftp"}
  ]

  for {name, https_hops, base_scheme, target_scheme} <- downgrades,
      sdk_key <- [@legacy_key, @configcat_key] do
    @https_hops https_hops
    @base_scheme base_scheme
    @target_scheme target_scheme
    @sdk_key sdk_key
    test "refuses a redirect that leaves https #{name} (#{String.slice(sdk_key, 0, 15)})" do
      plain = config_server("http")

      origin =
        LoopbackServer.start("https", fn request ->
          leaves = "#{@target_scheme}://#{LoopbackServer.authority(plain)}"
          redirect_to(if(request.nth > @https_hops, do: leaves, else: "") <> request.target)
        end)

      base_url = "#{@base_scheme}://#{LoopbackServer.authority(origin)}"
      outcome = fetch(base_url, sdk_key: @sdk_key)

      count = LoopbackServer.request_count(plain)
      assert count == 0, "requests to the http target: expected 0, got #{count}"
      assert LoopbackServer.request_count(origin) == @https_hops + 1
      assert_failed(outcome, "INSECURE_REDIRECT", @sdk_key)
    end
  end

  # An http base URL is the host app's own choice, so its redirects are
  # followed.
  for {from, to} <- [{"https", "https"}, {"http", "http"}, {"http", "https"}] do
    @from from
    @to to
    test "follows a redirect from #{from} to #{to} on another host, with the ETag and no Referer" do
      target = config_server(@to)
      location = "#{LoopbackServer.url(target)}/moved?v=1"
      origin = LoopbackServer.start(@from, fn _request -> redirect_to(location) end)
      {result, log} = fetch(LoopbackServer.url(origin), etag: ~s("v1"))

      assert {result.status, result.etag, log} == {:fetched, ~s("moved"), ""}
      port = target.port
      assert_received {:loopback_request, ^port, %{target: "/moved?v=1", headers: headers}}
      assert headers["if-none-match"] == ~s("v1")
      refute Map.has_key?(headers, "referer")
    end
  end

  test "resolves a //host/path target with the scheme of the hop it answers" do
    target = config_server("https")
    location = "//#{LoopbackServer.authority(target)}/moved"
    origin = LoopbackServer.start("https", fn _request -> redirect_to(location) end)
    {result, _log} = fetch(LoopbackServer.url(origin))

    assert result.status == :fetched, "error=#{inspect(result.error)}"
    port = target.port
    assert_received {:loopback_request, ^port, %{target: "/moved"}}
  end

  for status <- [301, 302, 303, 307, 308] do
    @status status
    test "follows a #{status}" do
      target = config_server("https")

      origin =
        LoopbackServer.start("https", fn _request ->
          redirect_to(LoopbackServer.url(target), @status)
        end)

      assert {%{status: :fetched}, ""} = fetch(LoopbackServer.url(origin))
    end
  end

  test "follows 10 redirects and gives up on the 11th" do
    origin = LoopbackServer.start("https", fn request -> redirect_to(request.target) end)
    outcome = fetch(LoopbackServer.url(origin), sdk_key: @configcat_key)

    assert_failed(outcome, "TOO_MANY_REDIRECTS", @configcat_key)
    assert LoopbackServer.request_count(origin) == 11
  end

  for location <- ["https://", "https://user:pass@localhost/x", "https://[::1"] do
    @location location
    test "does not request the target #{inspect(location)}" do
      origin = LoopbackServer.start("https", fn _request -> redirect_to(@location) end)
      assert_failed(fetch(LoopbackServer.url(origin)), "TRANSPORT")
      assert LoopbackServer.request_count(origin) == 1
    end
  end

  test "reports a 302 with no Location as HTTP 302" do
    origin = LoopbackServer.start("https", fn _request -> LoopbackServer.response(302) end)
    assert_failed(fetch(LoopbackServer.url(origin)), "HTTP 302")
  end

  test "gives the whole chain one time limit, and sends nothing after it" do
    origin =
      LoopbackServer.start("https", fn request ->
        Process.sleep(500)
        redirect_to(request.target)
      end)

    started = System.monotonic_time(:millisecond)
    outcome = fetch(LoopbackServer.url(origin), timeout: 2.0)
    elapsed = System.monotonic_time(:millisecond) - started
    Process.sleep(700)

    assert_failed(outcome, "TRANSPORT_TIMEOUT")
    assert LoopbackServer.request_count(origin) in 2..4
    assert elapsed < 4_000
  end

  test "does not wait for the body of a redirect" do
    target = config_server("https")

    origin =
      LoopbackServer.start("https", fn _request ->
        location = LoopbackServer.url(target)
        {:hold, "HTTP/1.1 302 Found\r\nLocation: #{location}\r\nContent-Length: 10\r\n\r\n"}
      end)

    {result, _log} = fetch(LoopbackServer.url(origin))
    assert result.status == :fetched, "error=#{inspect(result.error)}"
  end
end
