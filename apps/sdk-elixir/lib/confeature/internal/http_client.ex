# SPDX-License-Identifier: MIT

defmodule Confeature.Internal.HttpClient do
  @moduledoc false

  alias Mint.HTTP1

  # Each GET owns one passive connection. A redirect is returned to the
  # caller, never followed: the URL carries the SDK key, and the caller
  # decides where it may go. No error returns the URL.
  def get(url, headers, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    deadline = System.monotonic_time(:millisecond) + timeout

    with %URI{scheme: scheme, host: host, port: port, userinfo: nil} = uri
         when scheme in ["http", "https"] and is_binary(host) and host != "" <- URI.parse(url),
         {:ok, conn} <- connect(scheme, host, port, timeout) do
      try do
        request(conn, target(uri), headers, deadline)
      after
        HTTP1.close(conn)
      end
    else
      {:error, error} -> failure(error)
      _ -> failure(:invalid_url)
    end
  end

  defp connect("http", host, port, timeout) do
    HTTP1.connect(:http, host, port,
      mode: :passive,
      transport_opts: [timeout: timeout, send_timeout: timeout]
    )
  end

  defp connect("https", host, port, timeout) do
    HTTP1.connect(:https, host, port,
      mode: :passive,
      transport_opts: [
        timeout: timeout,
        send_timeout: timeout,
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get()
      ]
    )
  end

  defguardp hex?(c) when c in ?0..?9 or c in ?A..?F or c in ?a..?f

  @doc """
  The request path as it goes on the wire (#803 FR-001).

  The HTTP client passes this path directly to Mint. Keep every legal path byte unchanged —
  RFC 3986 `pchar` (unreserved, sub-delims `!$&'()*+,;=`, `:`, `@`), `/`
  and a well-formed `%XX` — and escapes any other byte as `%XX` (a raw
  space or a stray `%` in a custom base URL). On the fetcher's output
  it is the identity.
  """
  @spec wire_path(String.t() | nil | :undefined) :: String.t()
  def wire_path(path) when is_binary(path), do: wire_path(path, <<>>)
  def wire_path(_path), do: ""

  defp wire_path(<<>>, acc), do: acc

  defp wire_path(<<?%, h, l, rest::binary>>, acc) when hex?(h) and hex?(l),
    do: wire_path(rest, <<acc::binary, ?%, h, l>>)

  defp wire_path(<<c, rest::binary>>, acc) do
    if URI.char_unreserved?(c) or c in ~c"!$&'()*+,;=:@/" do
      wire_path(rest, <<acc::binary, c>>)
    else
      wire_path(rest, acc <> "%" <> Base.encode16(<<c>>))
    end
  end

  defp target(uri) do
    path = wire_path(uri.path || "/")
    if uri.query, do: path <> "?" <> uri.query, else: path
  end

  defp request(conn, path, headers, deadline) do
    case HTTP1.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} ->
        receive_response(conn, ref, deadline, %{status_code: nil, headers: [], body: []})

      {:error, _conn, error} ->
        failure(error)
    end
  end

  defp receive_response(conn, ref, deadline, response) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      failure(:timeout)
    else
      case HTTP1.recv(conn, 0, remaining) do
        {:ok, conn, events} -> consume(events, conn, ref, deadline, response)
        {:error, _conn, error, _events} -> failure(error)
      end
    end
  end

  defp consume([], conn, ref, deadline, response),
    do: receive_response(conn, ref, deadline, response)

  defp consume([event | rest], conn, ref, deadline, response) do
    case event do
      {:status, ^ref, status} ->
        consume(rest, conn, ref, deadline, %{response | status_code: status, headers: []})

      # The body of a redirect is never used: do not wait for it.
      {:headers, ^ref, headers} when response.status_code in 300..399 ->
        {:ok, %{response | headers: response.headers ++ headers, body: ""}}

      {:headers, ^ref, headers} ->
        consume(rest, conn, ref, deadline, %{response | headers: response.headers ++ headers})

      {:data, ^ref, chunk} ->
        consume(rest, conn, ref, deadline, %{response | body: [chunk | response.body]})

      {:done, ^ref} ->
        {:ok, %{response | body: response.body |> Enum.reverse() |> IO.iodata_to_binary()}}

      _ ->
        failure(:invalid_response)
    end
  end

  defp failure(%Mint.TransportError{reason: :timeout}), do: failure(:timeout)
  defp failure(:timeout), do: {:error, %{reason: :timeout}}
  defp failure(_), do: {:error, %{reason: :transport}}
end
