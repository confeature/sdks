# SPDX-License-Identifier: MIT

defmodule Confeature.Internal.PollResult do
  @moduledoc false

  alias Confeature.Internal.ConfigFetcher

  def fire_client_ready_once(%{client_ready_fired: true} = state), do: state

  def fire_client_ready_once(%{hooks: hooks} = state) when not is_nil(hooks) do
    Confeature.Hooks.invoke_on_client_ready(hooks)
    %{state | client_ready_fired: true}
  end

  def fire_client_ready_once(state), do: state

  def apply_result(state, result) do
    case result do
      %ConfigFetcher.Result{status: :fetched, body: body, etag: etag} when is_map(body) ->
        now_seconds = :erlang.system_time(:millisecond) / 1000.0

        state.cache_module.write(state.cache_pid, %{
          body: body,
          etag: etag,
          fetched_at: now_seconds
        })

        state = %{
          state
          | config: body,
            etag: etag,
            last_fetched_at_ms: System.monotonic_time(:millisecond),
            fetch_time: DateTime.utc_now()
        }

        # Hook bus (spec 110 / #268) — fire config_changed + client_ready.
        if state.hooks, do: Confeature.Hooks.invoke_on_config_changed(state.hooks, body)
        state = fire_client_ready_once(state)

        {:ok, state}

      %ConfigFetcher.Result{status: :not_modified, etag: etag} ->
        state = %{
          state
          | etag: etag || state.etag,
            last_fetched_at_ms: System.monotonic_time(:millisecond),
            fetch_time: DateTime.utc_now()
        }

        state = fire_client_ready_once(state)
        {:ok, state}

      %ConfigFetcher.Result{status: :failed, error: reason} ->
        # Hook bus (spec 110 / #268) — fire error on fetch failure.
        if state.hooks,
          do: Confeature.Hooks.invoke_on_error(state.hooks, reason || "Config fetch failed.")

        {{:error, reason || "FETCH_FAILED"}, state}
    end
  end
end
