# SPDX-License-Identifier: MIT

defmodule Confeature.Internal.InitialPoll do
  @moduledoc false

  alias Confeature.Internal.{ConfigFetcher, PollResult}

  defstruct [:pid, :monitor, :ref, :deadline, :expiry, :watchdog, readers: [], refreshes: []]

  # Only cold reads make the extra call. Store reply handles, never evaluation inputs.
  def read(client, request) do
    case GenServer.call(client, {:read, request}) do
      {:ready, result} ->
        result

      {:wait, pid, ms} ->
        :ok = GenServer.call(pid, :await_config, ms + 5_000)
        GenServer.call(pid, request)
    end
  end

  # Register once, even when the download finishes while the caller is waking.
  # Deactivate the reply address on timeout so late replies cannot accumulate.
  def refresh(client) do
    ref = :erlang.alias([:reply])

    try do
      case GenServer.call(client, {:force_refresh, ref}) do
        {:joined, pid, ms} -> await_refresh(pid, ref, ms)
        reply -> reply
      end
    catch
      :exit, {:timeout, _} -> {:error, "FETCH_FAILED"}
      :exit, _ -> {:error, "CLIENT_CLOSED"}
    after
      :erlang.unalias(ref)
    end
  end

  defp await_refresh(pid, ref, ms) do
    monitor = Process.monitor(pid)

    try do
      receive do
        {^ref, reply} -> reply
        {:DOWN, ^monitor, :process, ^pid, _} -> {:error, "CLIENT_CLOSED"}
      after
        ms + 5_000 -> {:error, "FETCH_FAILED"}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  def start(fetcher, etag, wait_seconds) do
    ref = make_ref()
    owner = self()
    ms = max(0, min(round(wait_seconds * 1000), fetcher.timeout_ms))
    deadline = now() + ms
    expiry = Process.send_after(owner, {:initial, ref, :release}, ms)
    watchdog = Process.send_after(owner, {:initial, ref, :timeout}, fetcher.timeout_ms)

    # The client traps exits. Link atomically so even an abrupt owner exit
    # stops the transport, and use the monitor to detect a worker failure.
    {pid, monitor} =
      :erlang.spawn_opt(
        fn ->
          result = fetch(fetcher, etag)
          send(owner, {:initial, ref, result})
        end,
        [:link, :monitor]
      )

    %__MODULE__{
      pid: pid,
      monitor: monitor,
      ref: ref,
      deadline: deadline,
      expiry: expiry,
      watchdog: watchdog
    }
  end

  defp fetch(fetcher, etag) do
    ConfigFetcher.fetch(fetcher, etag)
  catch
    _, _ -> %ConfigFetcher.Result{error: "FETCH_FAILED"}
  end

  defp now, do: System.monotonic_time(:millisecond)

  def remaining(%{initial: %__MODULE__{deadline: deadline}, config: nil}) when is_integer(deadline),
    do: max(0, deadline - now())

  def remaining(_), do: 0

  def await(state, from) do
    if remaining(state) > 0 do
      {:noreply, update_in(state.initial.readers, &[from | &1])}
    else
      {:reply, :ok, state}
    end
  end

  def release(%{initial: poll} = state) do
    Enum.each(poll.readers, &GenServer.reply(&1, :ok))
    %{state | initial: %{poll | readers: [], deadline: nil}}
  end

  def finish(state, :timeout) do
    Process.exit(state.initial.pid, :kill)
    finish(state, %ConfigFetcher.Result{error: "TRANSPORT_TIMEOUT"})
  end

  def finish(state, :offline) do
    Process.exit(state.initial.pid, :kill)
    complete(state, {:error, "OFFLINE_MODE"})
  end

  def finish(state, %ConfigFetcher.Result{} = result) do
    {reply, state} = PollResult.apply_result(state, result)
    complete(state, reply)
  end

  defp complete(state, reply) do
    poll = state.initial
    cleanup(poll)
    Enum.each(poll.refreshes, fn ref -> send(ref, {ref, reply}) end)
    %{release(state) | initial: nil}
  end

  def cancel(nil), do: :ok

  def cancel(poll) do
    Process.exit(poll.pid, :kill)
    cleanup(poll)
  end

  defp cleanup(poll) do
    Process.demonitor(poll.monitor, [:flush])
    Process.cancel_timer(poll.expiry)
    Process.cancel_timer(poll.watchdog)
  end
end
