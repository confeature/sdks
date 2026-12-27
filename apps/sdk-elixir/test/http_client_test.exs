# SPDX-License-Identifier: MIT

defmodule Confeature.Internal.HttpClientTest do
  use ExUnit.Case, async: true

  alias Confeature.Internal.HttpClient

  defp get(respond, timeout) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        {:ok, _request} = :gen_tcp.recv(socket, 0, 2_000)
        respond.(socket)
        :gen_tcp.recv(socket, 0, 2_000)
      end)

    result = HttpClient.get("http://127.0.0.1:#{port}/config", [], timeout: timeout)
    assert {:error, :closed} = Task.await(server)
    :gen_tcp.close(listener)
    result
  end

  test "only the final response supplies the ETag, and chunks stay in order" do
    reply = fn socket ->
      :gen_tcp.send(socket, [
        "HTTP/1.1 103 Early Hints\r\nETag: early\r\n\r\n",
        "HTTP/1.1 200 OK\r\nETag: final\r\nTransfer-Encoding: chunked\r\n\r\n",
        "3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n"
      ])
    end

    assert {:ok, %{status_code: 200, body: "abcdef", headers: headers}} = get(reply, 2_000)
    assert {"etag", "final"} in headers
    refute {"etag", "early"} in headers
  end

  test "a partial response cannot renew the request deadline" do
    reply = fn socket ->
      :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n")

      for _ <- 1..8 do
        Process.sleep(50)
        :gen_tcp.send(socket, "a")
      end
    end

    assert {:error, %{reason: :timeout}} = get(reply, 250)
  end
end
