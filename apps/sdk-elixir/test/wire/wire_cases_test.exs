# SPDX-License-Identifier: MIT

defmodule Confeature.Wire.WireCasesTest do
  @moduledoc """
  Wire-protocol fixture suite (Elixir consumer).

  Drives `Confeature.Internal.ConfigFetcher` against each case in
  `packages/test-fixtures-sdk-parity/fixtures/wire-cases.json`. The
  corpus is the language-agnostic contract; this file is the Elixir
  consumer that maps the fetcher's `Result` (status atom +
  stringly-typed `error` reason) onto the corpus's normalised
  `{fetched, notModified, failed}` x
  `{fetchFailed, timeout, parseFailed, invalidSdkKey}` vocabulary.

  Layer choice: this drives the fetcher directly (NOT the public
  `Confeature.Client`), matching what sdk-node / sdk-browser-js /
  sdk-bun / sdk-deno / sdk-python / sdk-go / sdk-ruby already do —
  the wire-cases corpus by name tests wire behaviour, and the
  fetcher is sdk-elixir's wire layer. Driving the public Client
  would add poll-service indirection that the corpus does not
  assert.

  Mock pattern: a raw loopback listener per case
  (`Confeature.Test.LoopbackServer`) answers the HTTP client request, over
  TLS when the case asks for an https origin, so the test exercises the
  *real* HTTP stack without hitting the network, and records the request
  line's path byte for byte — still percent-encoded as sent, never decoded
  by a server library (#803).

  See epic #146 (contract testing framework) + #148 slice 11 (this
  suite) + spec 112.
  """

  use ExUnit.Case, async: false

  alias Confeature.Internal.ConfigFetcher
  alias Confeature.Logger, as: ConfLogger
  alias Confeature.Test.LoopbackServer
  alias Confeature.Test.WireCaseAssertions
  alias Confeature.TestHelpers

  @sdk_key TestHelpers.sample_sdk_key()

  # Module-attribute corpus: read once at compile time so the `for`
  # at the bottom of the module can fan a `describe`/`test` out per
  # case. The fixture is FROZEN — recompilation is the right cache
  # invalidation signal when it ever changes.
  @external_resource WireCaseAssertions.corpus_path()
  @cases WireCaseAssertions.load_cases()

  defmodule RebaseHttp do
    @moduledoc false
    # `given.baseUrl` names a host the test cannot reach. This client
    # records the URL the fetcher built, then sends the request to the
    # local mock by swapping only the base (`{from, to}` in the process
    # dictionary) — the path the mock sees is the fetcher's own.
    def get(url, headers, opts) do
      {from, to} = Process.get(:wire_rebase)
      send(Process.get(:wire_owner), {:wire_url, url})
      Confeature.Internal.HttpClient.get(to <> String.replace_prefix(url, from, ""), headers, opts)
    end
  end

  defp resolve_body(server) do
    case Map.get(server, "bodyRef") do
      ref when is_binary(ref) -> WireCaseAssertions.fixtures_dir() |> Path.join(ref) |> File.read!()
      _ -> Map.get(server, "body")
    end
  end

  # `given.baseUrl` (custom-base-url) is configured on the SDK as is;
  # `RebaseHttp` then delivers the request to the local mock. Without it
  # the SDK is pointed straight at the mock with the real HTTP client.
  defp build_fetcher(sdk_key, given_base_url, target_url, timeout_seconds) do
    {base_url, extra} =
      case given_base_url do
        nil ->
          {target_url, []}

        custom ->
          Process.put(:wire_owner, self())
          Process.put(:wire_rebase, {String.trim_trailing(custom, "/"), target_url})
          {custom, [http_client: RebaseHttp]}
      end

    ConfigFetcher.new(
      [
        sdk_key: sdk_key,
        version: "0.0.0-wire-test",
        logger: ConfLogger.silent(),
        base_url: base_url,
        request_timeout_seconds: timeout_seconds
      ] ++ extra
    )
  end

  # The first request the origin received, in the shared helper's SDK-neutral
  # form: the request-line target, still percent-encoded as sent, with any
  # query (#807) cut off for the path.
  defp sent_request(request, origin, downgrade_requests) do
    %{
      path: request.target |> String.split("?", parts: 2) |> hd(),
      target: request.target,
      if_none_match: request.headers["if-none-match"],
      scheme: origin.scheme,
      downgrade_requests: downgrade_requests
    }
  end

  # The mock-transport behaviour adapter (#490): what the origin answers for
  # `server.behavior`.
  #
  #   - "respond" (default / absent) — the case's status + headers + body.
  #   - "timeout" — nothing, on a connection left open: the client aborts the
  #     request once its (deliberately short) timeout fires →
  #     "TRANSPORT_TIMEOUT" → timeout.
  #   - "close-mid-response" — a larger Content-Length than the bytes sent,
  #     then the connection closes: the client's body read fails →
  #     "TRANSPORT" → fetchFailed (NOT parseFailed: a truncated body is a
  #     transport error, not a JSON-shape error).
  #   - anything else — FAIL loudly; never fall through to "respond".
  defp answer_for("respond", server) do
    LoopbackServer.response(
      Map.fetch!(server, "status"),
      Map.get(server, "headers", %{}),
      resolve_body(server) || ""
    )
  end

  defp answer_for("timeout", _server), do: {:hold, ""}

  defp answer_for("close-mid-response", _server),
    do: ~s(HTTP/1.1 200 OK\r\nContent-Length: 4096\r\n\r\n{"p":{"s":"partial)

  defp answer_for(other, _server) do
    flunk("wire-cases: unsupported server.behavior #{inspect(other)} — no adapter")
  end

  # Starts the origin of a case and the http target its redirect may name.
  # That target gives the case's valid answer, so a fetcher that follows a
  # downgrade succeeds there and fails the case.
  defp start_servers(wire_case, answer) do
    test = self()
    http_target = LoopbackServer.start("http", fn _request -> answer end)

    origin =
      LoopbackServer.start(wire_case["given"]["originScheme"] || "http", fn request ->
        redirect = wire_case["server"]["redirect"]

        if redirect && request.nth == 1 do
          send(test, :redirect_sent)
          redirect_answer(redirect, request, http_target)
        else
          answer
        end
      end)

    {origin, http_target}
  end

  # The corpus's `Location` template: `{origin}` is the target's host and
  # port (an https target is the origin itself), `{samePath}` the path and
  # query as sent.
  defp redirect_answer(%{"status" => status, "location" => template}, request, http_target) do
    authority =
      if String.starts_with?(template, "http://"),
        do: LoopbackServer.authority(http_target),
        else: request.headers["host"]

    location =
      template
      |> String.replace("{origin}", authority)
      |> String.replace("{samePath}", request.target)

    LoopbackServer.response(status, [{"Location", location}])
  end

  # The requests the http target received, or nil when the origin sent no
  # redirect.
  defp downgrade_requests(http_target) do
    receive do
      :redirect_sent -> LoopbackServer.request_count(http_target)
    after
      0 -> nil
    end
  end

  # The error-class mapping fails closed: a missing or unknown code maps to
  # no corpus class, so it can never pass a fetchFailed case (the old fold
  # to fetchFailed did).
  describe "elixir_error_to_class" do
    test "fails closed on a missing or unknown code" do
      assert "unmapped:" <> _ = WireCaseAssertions.elixir_error_to_class(nil)
      assert "unmapped:" <> _ = WireCaseAssertions.elixir_error_to_class("SOME_NEW_REASON")
    end

    test "maps every fixed code the fetcher emits" do
      for {raw, wanted} <- [
            {"MALFORMED_JSON", "parseFailed"},
            {"HTTP 403", "invalidSdkKey"},
            {"HTTP 404", "invalidSdkKey"},
            {"INVALID_SDK_KEY", "invalidSdkKey"},
            {"HTTP 500", "fetchFailed"},
            {"TRANSPORT_TIMEOUT", "timeout"},
            {"TRANSPORT", "fetchFailed"},
            {"EXCEPTION", "fetchFailed"},
            {"INSECURE_REDIRECT", "fetchFailed"},
            {"TOO_MANY_REDIRECTS", "fetchFailed"}
          ] do
        assert WireCaseAssertions.elixir_error_to_class(raw) == wanted, "raw=#{raw}"
      end
    end
  end

  # Parameterised describe/test generation — ExUnit's idiomatic shape
  # for a corpus-driven suite. Each case lands as its own `test`
  # block so failures point at the exact corpus id.
  # A pending case is reported by name, never dropped (1.4, #994); its
  # proof (this reader still cannot read it) runs in load_cases/0.
  for {id, ticket} <- WireCaseAssertions.pending_cases() do
    @tag skip: "pending (#{ticket}): this reader cannot read it yet"
    test "case #{id} is pending (#{ticket})" do
      flunk("a pending case never runs")
    end
  end

  for wire_case <- @cases do
    @wire_case wire_case

    describe "case #{wire_case["id"]}" do
      # ExUnit (Elixir 1.19+) caps the *computed* test name — the
      # "<describe> <test name>" pair — at 255 chars. Several wire-case
      # `description`s are multi-sentence rationales (e.g. http-401) that
      # blow past that and abort module compilation. Use the stable case
      # id as the test name instead; the full description still lives in
      # the corpus JSON and in the failure-assertion messages below. (#520)
      test @wire_case["id"] do
        given = @wire_case["given"]
        server = @wire_case["server"]
        WireCaseAssertions.assert_only_known_fields(@wire_case)

        behavior = Map.get(server, "behavior") || "respond"

        if server["redirect"],
          do: assert(behavior == "respond", "#{@wire_case["id"]}: a redirect needs respond")

        if given["originScheme"] == "https", do: LoopbackServer.trust_certificate!()
        {origin, http_target} = start_servers(@wire_case, answer_for(behavior, server))

        # The timeout case needs a short request deadline so the suite
        # stays fast; every other behaviour gets room for a TLS handshake on
        # a busy machine.
        timeout_seconds = if behavior == "timeout", do: 0.1, else: 5.0
        sdk_key = WireCaseAssertions.sdk_key_for(@wire_case, @sdk_key)
        origin_url = LoopbackServer.url(origin)
        fetcher = build_fetcher(sdk_key, Map.get(given, "baseUrl"), origin_url, timeout_seconds)
        result = ConfigFetcher.fetch(fetcher, Map.get(given, "previousEtag"))

        # ---- Request-side assertions ------------------------------------
        port = origin.port
        assert_received {:loopback_request, ^port, request}
        assert request.method == "GET"

        # The custom base was configured, and RebaseHttp saw the request
        # leave for it before delivering it to the local listener.
        if prefix = Map.get(@wire_case["expected"], "requestUrlPrefix") do
          assert_received {:wire_url, sent_url}
          assert String.starts_with?(sent_url, prefix)
        end

        # ---- Judge it by the shared rules -------------------------------
        WireCaseAssertions.assert_wire_case(
          @wire_case,
          sdk_key,
          sent_request(request, origin, downgrade_requests(http_target)),
          result
        )
      end
    end
  end
end
