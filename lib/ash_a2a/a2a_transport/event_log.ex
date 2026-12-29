# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.EventLog do
  @moduledoc """
  Pluggable persistence backend for `AshA2A.A2ATransport.TaskEvents`.

  `TaskEvents` always serves reads from its in-memory ETS log; the backend is
  a write-through journal that is replayed (`load_all/1`) when `TaskEvents`
  starts, so a durable backend restores the per-task seq/generation log across
  a real restart.

  Select a backend with the `:event_log` option of `TaskEvents`:

    * `nil` / `AshA2A.A2ATransport.EventLog.Ets` (default) -- no persistence,
      behaviour identical to before this seam existed;
    * `{AshA2A.A2ATransport.EventLog.Dets, dir: "/path"}` -- DETS file under
      `dir`, synced after every append;
    * `{module, opts}` -- any module implementing this behaviour.
  """

  @type handle :: term()
  @type row :: {String.t(), non_neg_integer(), String.t(), map(), boolean()}

  @callback open(opts :: keyword()) :: {:ok, handle()} | {:error, term()}
  @callback append(
              handle(),
              task_id :: String.t(),
              seq :: non_neg_integer(),
              kind :: String.t(),
              payload :: map(),
              final? :: boolean()
            ) :: :ok | {:error, term()}
  @callback delete(handle(), task_id :: String.t(), seq :: non_neg_integer()) ::
              :ok | {:error, term()}
  @callback delete_task(handle(), task_id :: String.t()) :: :ok | {:error, term()}
  @callback load_all(handle()) :: [row()] | {:error, term()}
  @callback close(handle()) :: :ok

  @doc false
  def normalize(nil), do: {AshA2A.A2ATransport.EventLog.Ets, []}
  def normalize(mod) when is_atom(mod), do: {mod, []}
  def normalize({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
end

defmodule AshA2A.A2ATransport.EventLog.Ets do
  @moduledoc "Default backend: no persistence (the hot ETS log in `TaskEvents` is the log)."
  @behaviour AshA2A.A2ATransport.EventLog

  @impl true
  def open(_opts), do: {:ok, nil}
  @impl true
  def append(_h, _task_id, _seq, _kind, _payload, _final?), do: :ok
  @impl true
  def delete(_h, _task_id, _seq), do: :ok
  @impl true
  def delete_task(_h, _task_id), do: :ok
  @impl true
  def load_all(_h), do: []
  @impl true
  def close(_h), do: :ok
end

defmodule AshA2A.A2ATransport.EventLog.Dets do
  @moduledoc """
  Durable backend: one DETS file (`events.dets`) under `:dir`.

  Options: `:dir` (required), `:file` (default `"events.dets"`). The table is
  owned by the `TaskEvents` process and is synced after every append, so an
  acknowledged publish survives a process stop.
  """
  @behaviour AshA2A.A2ATransport.EventLog

  @impl true
  def open(opts) do
    dir = Keyword.fetch!(opts, :dir)
    File.mkdir_p!(dir)
    path = Path.join(dir, Keyword.get(opts, :file, "events.dets"))
    file = String.to_charlist(path)
    # Non-atom tuple key avoids dynamic atom creation and hash collisions across files.
    name = {__MODULE__, Path.expand(path)}
    :dets.open_file(name, file: file, type: :set)
  rescue
    e ->
      require Logger

      Logger.warning(
        "ash_a2a event log open failed (#{inspect(e.__struct__)}): #{Exception.message(e)}"
      )

      {:error, :event_log_open_failed}
  end

  # DETS failures are returned, never raised: a MatchError here would crash the
  # owning `TaskEvents` server and drop every task's sequence state.
  @impl true
  def append(h, task_id, seq, kind, payload, final?) do
    with :ok <- :dets.insert(h, {{task_id, seq}, kind, payload, final?}), do: :dets.sync(h)
  end

  @impl true
  def delete(h, task_id, seq) do
    with :ok <- :dets.delete(h, {task_id, seq}), do: :dets.sync(h)
  end

  @impl true
  def delete_task(h, task_id) do
    with :ok <- :dets.match_delete(h, {{task_id, :_}, :_, :_, :_}), do: :dets.sync(h)
  end

  @impl true
  def load_all(h) do
    case :dets.match_object(h, :_) do
      {:error, _} = err ->
        err

      objs when is_list(objs) ->
        for {{task_id, seq}, kind, payload, final?} <- objs do
          {task_id, seq, kind, payload, final?}
        end
        |> Enum.sort()
    end
  end

  @impl true
  def close(h) do
    :dets.close(h)
    :ok
  end
end
