# SPDX-License-Identifier: MIT

defmodule Confeature.InitialPollTest do
  use ExUnit.Case, async: false

  alias Confeature.{Client, Logger, PollingMode, Snapshot, TestHelpers}

  defmodule ControlledHttp do
    def get(_url, _headers, _opts) do
      send(__MODULE__, {:download, self()})

      receive do
        :serve ->
          {:ok, %{status_code: 200, headers: [], body: ~s({"f":{"flag":{"t":0,"v":{"b":true}}}})}}

        :raise ->
          raise "synthetic-transport-canary"

        :fail ->
          {:error, %{reason: :timeout}}
      after
        8_000 -> {:error, %{reason: :timeout}}
      end
    end
  end

  setup do
    Process.register(self(), ControlledHttp)
    :ok
  end

  defp start_client(wait, opts \\ []) do
    start_supervised!(
      {Client,
       Keyword.merge(
         [
           sdk_key: TestHelpers.sample_sdk_key(),
           http_client: ControlledHttp,
           logger: Logger.silent(),
           cache_directory: :memory,
           polling_mode: PollingMode.auto_poll(max_init_wait_time: wait)
         ],
         opts
       )}
    )
  end

  test "one delayed download serves all cold reads and a concurrent refresh" do
    pid = start_client(5)

    readers = [
      Task.async(fn -> Client.get_value(pid, "flag", false) end),
      Task.async(fn -> Client.get_value_details(pid, "flag", false).value end),
      Task.async(fn -> Client.get_all_values(pid) end),
      Task.async(fn -> Snapshot.get_all_keys(Client.snapshot(pid)) end)
    ]

    assert_receive {:download, worker}, 2_000
    refresh = Task.async(fn -> Client.force_refresh(pid) end)
    await_join(pid, 4, 1)
    send(worker, :serve)
    assert Task.await_many(readers) == [true, true, %{"flag" => true}, ["flag"]]
    assert Task.await(refresh) == :ok
    refute_received {:download, _}
  end

  test "a waiting read stays with its client when the name is reassigned" do
    name = __MODULE__.NamedClient
    pid = start_client(5, name: name)
    assert_receive {:download, worker}, 2_000
    read = Task.async(fn -> Client.get_value(name, "flag", false) end)
    await_join(pid, 1, 0)
    Process.unregister(name)

    replacement =
      start_supervised!(
        {Client,
         name: name,
         sdk_key: TestHelpers.sample_sdk_key(),
         cache_directory: :memory,
         polling_mode: PollingMode.manual_poll()},
        id: :replacement
      )

    assert Process.whereis(name) == replacement
    send(worker, :serve)
    assert Task.await(read)
    refute Client.get_value(name, "flag", false)
  end

  test "a stalled request releases readers even at the default call timeout" do
    started = System.monotonic_time(:millisecond)
    pid = start_client(5)
    assert_receive {:download, worker}, 2_000
    assert Client.get_all_values(pid) == %{}
    assert (System.monotonic_time(:millisecond) - started) in 4_000..6_000
    assert :sys.get_state(pid).initial.readers == []
    assert Client.get_value_details(pid, "flag", false).value == false
    send(worker, :serve)
    assert_eventually_loaded(pid)
  end

  test "zero wait falls back without losing the eventual response" do
    pid = start_client(0)
    assert_receive {:download, worker}, 2_000
    assert Client.get_value(pid, "flag", false) == false
    send(worker, :serve)
    assert_eventually_loaded(pid)
  end

  test "offline cancels a pending download and unblocks reads" do
    pid = start_client(10)
    assert_receive {:download, worker}, 2_000
    monitor = Process.monitor(worker)
    read = Task.async(fn -> Client.get_all_values(pid) end)
    await_join(pid, 1, 0)
    assert :ok = Client.set_offline(pid)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
    assert Task.await(read, 500) == %{}
    assert Client.offline?(pid)
    assert is_reference(:sys.get_state(pid).poll_timer)
  end

  test "a joined refresh can take longer than five seconds" do
    pid = start_client(1, request_timeout_seconds: 7)
    assert_receive {:download, worker}, 1_000
    refresh = Task.async(fn -> Client.force_refresh(pid) end)
    await_join(pid, 0, 1)
    Process.send_after(worker, :serve, 5_300)
    assert Task.await(refresh, 7_000) == :ok
    assert Client.get_value(pid, "flag", false)
    refute_received {:download, _}
  end

  test "a killed client leaves no startup worker behind" do
    pid = start_client(10)
    assert_receive {:download, worker}, 1_000
    monitor = Process.monitor(worker)
    refresh = Task.async(fn -> Client.force_refresh(pid) end)
    await_join(pid, 0, 1)
    Process.exit(pid, :kill)
    assert Task.await(refresh, 1_000) == {:error, "CLIENT_CLOSED"}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
  end

  test "an unresponsive transport cannot keep refresh callers waiting forever" do
    pid = start_client(10, request_timeout_seconds: 5.5)
    assert_receive {:download, _}, 500
    caller = self()
    Confeature.Hooks.add_on_error(Client.hooks(pid), &send(caller, {:poll_error, &1}))
    assert {:error, "TRANSPORT_TIMEOUT"} = Client.force_refresh(pid)
    assert_receive {:poll_error, "TRANSPORT_TIMEOUT"}, 1_000
    assert Client.get_all_values(pid) == %{}
    assert :sys.get_state(pid).initial == nil
  end

  test "a worker crash is not a transport timeout" do
    pid = start_client(10)
    assert_receive {:download, worker}, 2_000
    caller = self()
    Confeature.Hooks.add_on_error(Client.hooks(pid), &send(caller, {:poll_error, &1}))
    refresh = Task.async(fn -> Client.force_refresh(pid) end)
    await_join(pid, 0, 1)
    Process.exit(worker, :kill)
    assert Task.await(refresh, 1_000) == {:error, "FETCH_FAILED"}
    assert_receive {:poll_error, "FETCH_FAILED"}, 1_000
    assert Process.alive?(pid)
  end

  test "transport exceptions are sanitized and readers are released" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid = start_client(10)
        assert_receive {:download, worker}, 2_000
        refresh = Task.async(fn -> Client.force_refresh(pid) end)
        await_join(pid, 0, 1)
        send(worker, :raise)
        assert Task.await(refresh, 1_000) == {:error, "EXCEPTION"}
        assert Client.get_all_values(pid) == %{}
        assert Process.alive?(pid)
      end)

    refute log =~ "synthetic-transport-canary"
  end

  test "a failed download releases every reader before the startup deadline" do
    pid = start_client(10)
    assert_receive {:download, worker}, 2_000
    readers = for _ <- 1..20, do: Task.async(fn -> Client.get_value(pid, "flag", false) end)
    await_join(pid, 20, 0)
    send(worker, :fail)
    assert Task.await_many(readers, 1_000) == List.duplicate(false, 20)
    assert is_reference(:sys.get_state(pid).poll_timer)
    refute_received {:download, _}
  end

  test "lazy mode starts its request only on demand" do
    pid = start_client(5, polling_mode: PollingMode.lazy_load())
    assert :sys.get_state(pid).initial == nil
    refute_received {:download, _}
    read = Task.async(fn -> Client.get_value(pid, "flag", false) end)
    assert_receive {:download, worker}, 2_000
    send(worker, :serve)
    assert Task.await(read)
  end

  test "overlapping lazy reads share a failure and a later read retries" do
    pid = start_client(5, polling_mode: PollingMode.lazy_load())
    first = Task.async(fn -> Client.get_value(pid, "flag", false) end)
    assert_receive {:download, worker}, 1_000
    others = for _ <- 1..8, do: Task.async(fn -> Client.get_all_values(pid) end)
    await_queued_reads(pid, 8, 100)
    send(worker, :fail)
    refute Task.await(first, 1_000)
    assert Task.await_many(others, 1_000) == List.duplicate(%{}, 8)
    refute_received {:download, _}

    retry = Task.async(fn -> Client.get_value(pid, "flag", false) end)
    assert_receive {:download, retry_worker}, 1_000
    send(retry_worker, :serve)
    assert Task.await(retry)
  end

  defp await_queued_reads(_, _, 0), do: flunk("lazy reads did not queue")

  defp await_queued_reads(pid, count, attempts) do
    {:messages, messages} = Process.info(pid, :messages)
    queued = Enum.count(messages, &match?({:"$gen_call", _, {:read, _}}, &1))

    if queued < count do
      Process.sleep(10)
      await_queued_reads(pid, count, attempts - 1)
    end
  end

  test "offline lazy reads skip the network even with an empty cache" do
    pid = start_client(5, polling_mode: PollingMode.lazy_load())
    assert :ok = Client.set_offline(pid)
    refute Client.get_value(pid, "flag", false)
    assert Client.get_all_values(pid) == %{}
    refute_received {:download, _}
  end

  test "local-only overrides never wait for an initial download" do
    overrides =
      Confeature.FlagOverrides.new(
        data_source: Confeature.MapOverrideDataSource.new(%{"flag" => true}),
        behaviour: :local_only
      )

    pid = start_client(5, flag_overrides: overrides)
    assert :sys.get_state(pid).initial == nil
    assert Client.get_value(pid, "flag", false)
    refute_received {:download, _}
  end

  @tag :tmp_dir
  test "a warm cache remains readable during the startup fetch", %{tmp_dir: dir} do
    first = start_client(5, cache_directory: dir)
    assert_receive {:download, worker}, 2_000
    send(worker, :serve)
    assert_eventually_loaded(first)
    stop_supervised!(Client)
    second = start_client(5, cache_directory: dir)
    assert_receive {:download, _}, 2_000
    assert Task.await(Task.async(fn -> Client.get_all_values(second) end), 500) == %{"flag" => true}
  end

  @tag :tmp_dir
  test "lazy reads refresh expired disk entries on the monotonic clock", %{tmp_dir: dir} do
    first = start_client(5, cache_directory: dir)
    assert_receive {:download, worker}, 2_000
    send(worker, :serve)
    assert_eventually_loaded(first)
    stop_supervised!(Client)
    mode = PollingMode.lazy_load(cache_refresh_interval: 0)
    pid = start_client(5, cache_directory: dir, polling_mode: mode)
    assert :sys.get_state(pid).config != nil
    read = Task.async(fn -> Client.get_value(pid, "flag", false) end)
    assert_receive {:download, worker}, 2_000
    send(worker, :fail)
    assert Task.await(read)
  end

  defp await_join(pid, readers, refreshes, attempts \\ 100)
  defp await_join(_, _, _, 0), do: flunk("startup callers did not join")

  defp await_join(pid, readers, refreshes, attempts) do
    poll = :sys.get_state(pid).initial

    unless length(poll.readers) == readers and length(poll.refreshes) == refreshes do
      Process.sleep(10)
      await_join(pid, readers, refreshes, attempts - 1)
    end
  end

  defp assert_eventually_loaded(pid, attempts \\ 100)
  defp assert_eventually_loaded(_, 0), do: flunk("late config was never applied")

  defp assert_eventually_loaded(pid, attempts) do
    if :sys.get_state(pid).initial do
      Process.sleep(10)
      assert_eventually_loaded(pid, attempts - 1)
    else
      assert Client.get_value(pid, "flag", false)
      assert is_reference(:sys.get_state(pid).poll_timer)
    end
  end
end
