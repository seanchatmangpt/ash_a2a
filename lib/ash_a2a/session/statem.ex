# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Session.Statem do
  @moduledoc """
  Per-connection session `:gen_statem` (FNOX-SJ-SESS-1).

  One process per connection id, registered in `AshA2A.Session.Supervisor.registry/0`
  and started under its `DynamicSupervisor`. Unlike `AshA2A.Twin.Server`, which is
  one shared actor, a crash here is isolated to a single connection.

  States and the only valid transitions:

      :hydrating        --:hydrated-->      :projecting
      :projecting       --:projected-->     :awaiting_step_up
      :awaiting_step_up --:step_up_done-->  :projecting

  Any other event is answered `{:error, {:invalid_event, state, event}}` and leaves
  the state untouched. `:sys.get_state/1` returns `{state, data}`.
  """

  @behaviour :gen_statem

  @type state :: :hydrating | :projecting | :awaiting_step_up
  @type event :: :hydrated | :projected | :step_up_done
  @type conn_id :: term()
  @type option ::
          {:owner, pid()}
          | {:idle_timeout, pos_integer() | :infinity}
          | {:hibernate_after, pos_integer() | :infinity}

  @default_hibernate_after 30_000

  @transitions %{
    {:hydrating, :hydrated} => :projecting,
    {:projecting, :projected} => :awaiting_step_up,
    {:awaiting_step_up, :step_up_done} => :projecting
  }

  @doc "Child spec; sessions are `:temporary` (a dead connection is not resurrected)."
  def child_spec({conn_id, opts}) when is_list(opts) do
    %{
      id: {__MODULE__, conn_id},
      start: {__MODULE__, :start_link, [conn_id, opts]},
      restart: :temporary,
      type: :worker
    }
  end

  def child_spec(conn_id) do
    %{
      id: {__MODULE__, conn_id},
      start: {__MODULE__, :start_link, [conn_id]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc """
  Starts a session registered under `conn_id` in the session registry.

  Options:
    * `:owner` — owning connection pid to monitor; the session terminates
      normally when the owner exits, releasing its registry key.
    * `:idle_timeout` — milliseconds of inactivity before the session stops
      normally (defaults to `:infinity`).
    * `:hibernate_after` — milliseconds of inactivity before OTP hibernates
      the `:gen_statem` (defaults to `#{@default_hibernate_after}`).
  """
  @spec start_link(conn_id(), [option()]) :: :gen_statem.start_ret()
  def start_link(conn_id, opts \\ []) when is_list(opts) do
    hibernate_after = Keyword.get(opts, :hibernate_after, @default_hibernate_after)

    statem_opts =
      if is_integer(hibernate_after) and hibernate_after > 0,
        do: [hibernate_after: hibernate_after],
        else: []

    init_arg = if opts == [], do: conn_id, else: {conn_id, opts}
    :gen_statem.start_link(via(conn_id), __MODULE__, init_arg, statem_opts)
  end

  @doc "Registry `:via` name for a connection id."
  @spec via(conn_id()) :: {:via, Registry, {atom(), conn_id()}}
  def via(conn_id), do: {:via, Registry, {AshA2A.Session.Supervisor.registry(), conn_id}}

  @doc """
  Sends an event synchronously. Returns `{:ok, new_state}` or
  `{:error, {:invalid_event, state, event}}`.
  """
  @spec send_event(pid() | conn_id(), event()) ::
          {:ok, state()} | {:error, {:invalid_event, state(), term()}}
  def send_event(pid, event) when is_pid(pid), do: :gen_statem.call(pid, {:event, event})
  def send_event(conn_id, event), do: :gen_statem.call(via(conn_id), {:event, event})

  @doc "Stops the session normally, releasing its registry key."
  @spec stop(pid() | conn_id()) :: :ok
  def stop(pid) when is_pid(pid), do: :gen_statem.call(pid, :stop)
  def stop(conn_id), do: :gen_statem.call(via(conn_id), :stop)

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init({conn_id, opts}) when is_list(opts) do
    owner_ref =
      case Keyword.get(opts, :owner) do
        pid when is_pid(pid) -> Process.monitor(pid)
        _ -> nil
      end

    idle_timeout =
      case Keyword.get(opts, :idle_timeout, :infinity) do
        ms when is_integer(ms) and ms > 0 -> ms
        _ -> :infinity
      end

    data = %{
      conn_id: conn_id,
      transitions: 0,
      owner_ref: owner_ref,
      idle_timeout: idle_timeout
    }

    case idle_action(data) do
      [] -> {:ok, :hydrating, data}
      actions -> {:ok, :hydrating, data, actions}
    end
  end

  def init(conn_id), do: {:ok, :hydrating, %{conn_id: conn_id, transitions: 0}}

  @impl true
  def handle_event({:call, from}, :stop, _state, _data) do
    {:stop_and_reply, :normal, [{:reply, from, :ok}]}
  end

  def handle_event({:call, from}, {:event, event}, state, data) do
    case Map.fetch(@transitions, {state, event}) do
      {:ok, next} ->
        {:next_state, next, %{data | transitions: data.transitions + 1},
         [{:reply, from, {:ok, next}} | idle_action(data)]}

      :error ->
        {:keep_state_and_data,
         [{:reply, from, {:error, {:invalid_event, state, event}}} | idle_action(data)]}
    end
  end

  def handle_event({:call, from}, _other, state, data) do
    {:keep_state_and_data,
     [{:reply, from, {:error, {:invalid_event, state, :unknown}}} | idle_action(data)]}
  end

  def handle_event(:info, {:DOWN, ref, :process, _pid, _reason}, _state, %{owner_ref: ref})
      when is_reference(ref) do
    {:stop, :normal}
  end

  def handle_event({:timeout, :idle_shutdown}, :idle_shutdown, _state, _data) do
    {:stop, :normal}
  end

  def handle_event(_type, _content, _state, _data), do: :keep_state_and_data

  defp idle_action(%{idle_timeout: ms}) when is_integer(ms) and ms > 0 do
    [{{:timeout, :idle_shutdown}, ms, :idle_shutdown}]
  end

  defp idle_action(_data), do: []
end
