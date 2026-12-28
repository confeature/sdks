# SPDX-License-Identifier: MIT

defmodule Confeature.Test.LoopbackServer do
  @moduledoc """
  An HTTP server on 127.0.0.1, over TLS for `"https"`, that lives as long as
  the test that starts it. It serves one connection at a time and one request
  on each.

  Every request goes to the test as `{:loopback_request, port, request}`, with
  the method, the target exactly as sent (still percent-encoded, query
  included), the headers and its rank on this server (`nth`, from 1). `answer`
  gets the same request and returns the raw response, or `{:hold, bytes}` to
  send those bytes and leave the connection open.
  """

  @enforce_keys [:scheme, :port, :count]
  defstruct [:scheme, :port, :count]

  @listen_opts [:binary, packet: :raw, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]

  def start(scheme, answer) when scheme in ["http", "https"] do
    listener = listen(scheme)
    server = %__MODULE__{scheme: scheme, port: port(scheme, listener), count: :counters.new(1, [])}
    test = self()
    spawn_link(fn -> serve(server, listener, answer, test) end)
    server
  end

  @doc "The host and port of the server."
  def authority(server), do: "localhost:#{server.port}"

  @doc "The base URL of the server."
  def url(server), do: "#{server.scheme}://#{authority(server)}"

  @doc "How many requests the server has received."
  def request_count(server), do: :counters.get(server.count, 1)

  @doc "A response framed by its Content-Length."
  def response(status, headers \\ [], body \\ "") do
    body = if status in [204, 304], do: "", else: body
    header_lines = Enum.map(headers, fn {name, value} -> "#{name}: #{value}\r\n" end)

    IO.iodata_to_binary([
      "HTTP/1.1 #{status} Loopback\r\n",
      header_lines,
      "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n",
      body
    ])
  end

  @doc """
  Makes the BEAM trust the certificate of every `"https"` server until the
  test ends. The trust store is global, so the test module must be
  `async: false`.
  """
  def trust_certificate! do
    pem =
      :public_key.pem_encode(
        for der <- tls_config()[:cacerts], do: {:Certificate, der, :not_encrypted}
      )

    path = Path.join(System.tmp_dir!(), "confeature-loopback-#{System.unique_integer()}.pem")
    File.write!(path, pem)
    :ok = :public_key.cacerts_load(String.to_charlist(path))
    File.rm!(path)
    ExUnit.Callbacks.on_exit(fn -> :public_key.cacerts_clear() end)
    :ok
  end

  defp listen("http") do
    {:ok, listener} = :gen_tcp.listen(0, @listen_opts)
    listener
  end

  defp listen("https") do
    {:ok, listener} = :ssl.listen(0, @listen_opts ++ tls_config())
    listener
  end

  defp port("http", listener), do: listener |> :inet.port() |> elem(1)

  defp port("https", listener) do
    {:ok, {_address, port}} = :ssl.sockname(listener)
    port
  end

  # A certificate for `localhost` and the authority that signed it, made once
  # in this BEAM.
  defp tls_config do
    with nil <- :persistent_term.get(__MODULE__, nil) do
      made = [digest: :sha256, key: {:namedCurve, :secp256r1}]
      localhost = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

      config =
        :public_key.pkix_test_data(%{
          root: made,
          intermediates: [],
          peer: [{:extensions, [localhost]} | made]
        })

      :persistent_term.put(__MODULE__, config)
      config
    end
  end

  defp serve(server, listener, answer, test) do
    case accept(server.scheme, listener) do
      {:ok, transport, socket} ->
        handle(server, transport, socket, answer, test)
        transport.close(socket)

      # The client refused the certificate: its own result says so.
      {:error, _handshake} ->
        :ok
    end

    serve(server, listener, answer, test)
  end

  defp accept("http", listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    {:ok, :gen_tcp, socket}
  end

  defp accept("https", listener) do
    {:ok, socket} = :ssl.transport_accept(listener)
    with {:ok, socket} <- :ssl.handshake(socket, 5_000), do: {:ok, :ssl, socket}
  end

  defp handle(server, transport, socket, answer, test) do
    with {:ok, head} <- read_head(transport, socket, "") do
      :counters.add(server.count, 1, 1)
      request = head |> parse() |> Map.put(:nth, request_count(server))
      send(test, {:loopback_request, server.port, request})

      case answer.(request) do
        {:hold, bytes} ->
          transport.send(socket, bytes)
          Process.sleep(:infinity)

        bytes ->
          transport.send(socket, bytes)
      end
    end
  end

  # The SDK's requests are header-only GETs, so the blank line ends them.
  defp read_head(transport, socket, read) do
    if String.contains?(read, "\r\n\r\n") do
      {:ok, read}
    else
      with {:ok, more} <- transport.recv(socket, 0, 5_000),
           do: read_head(transport, socket, read <> more)
    end
  end

  defp parse(head) do
    [request_line | header_lines] =
      head |> String.split("\r\n\r\n") |> hd() |> String.split("\r\n")

    [method, target, _version] = String.split(request_line, " ")

    headers =
      Map.new(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    %{method: method, target: target, headers: headers}
  end
end
