defmodule AshA2A.Protocol.TaskStore do
  @moduledoc """
  Behaviour for pluggable task persistence.

  Implementations store and retrieve `AshA2A.Protocol.Task` structs. Each callback
  receives a store reference (opaque term) that the implementation uses
  to locate its storage — e.g., an ETS table name or a connection PID.

  ## Write contract

  `c:put/2` enforces terminal immutability and strictly increasing
  generations, returning the typed errors `{:error, :terminal_immutable}` and
  `{:error, :stale_generation}`; see `c:put/2`.

  ## Implementing a Custom Store

      defmodule MyApp.RedisTaskStore do
        @behaviour AshA2A.Protocol.TaskStore

        @impl true
        def get(conn, task_id) do
          # ...
        end

        # ... other callbacks
      end

  ## Configuring an Agent with a Store

      MyAgent.start_link(task_store: {AshA2A.Protocol.TaskStore.ETS, :my_tasks})
  """

  @type ref :: term()

  @default_page_size 50
  @max_page_size 100

  @doc """
  Normalizes `list_all/2` options shared by every store: `:page_size` is
  bounded to `1..#{@max_page_size}` (default #{@default_page_size}; nil, zero,
  negative or non-integer values fall back to the default).

      iex> AshA2A.Protocol.TaskStore.normalize_list_opts([]) |> Keyword.fetch!(:page_size)
      50
      iex> AshA2A.Protocol.TaskStore.normalize_list_opts(page_size: 1000) |> Keyword.fetch!(:page_size)
      100
      iex> AshA2A.Protocol.TaskStore.normalize_list_opts(page_size: 7) |> Keyword.fetch!(:page_size)
      7
  """
  @spec normalize_list_opts(keyword()) :: keyword()
  def normalize_list_opts(opts) do
    size =
      case Keyword.get(opts, :page_size) do
        n when is_integer(n) and n > 0 -> min(n, @max_page_size)
        _ -> @default_page_size
      end

    Keyword.put(opts, :page_size, size)
  end

  @doc """
  Terminal-state immutability, shared by every backend.

  True when `stored` is in a terminal state (`AshA2A.Protocol.Task.terminal?/1`:
  completed, failed, canceled, rejected) and `incoming` carries a different
  state. Backends refuse such a write with `{:error, :terminal_immutable}`
  and leave storage untouched. A rewrite that keeps the same terminal state is
  not refused.

      iex> alias AshA2A.Protocol.Task
      iex> done = %Task{id: "t", status: %Task.Status{state: :completed}}
      iex> work = %Task{id: "t", status: %Task.Status{state: :working}}
      iex> AshA2A.Protocol.TaskStore.terminal_immutable?(done, work)
      true
      iex> AshA2A.Protocol.TaskStore.terminal_immutable?(done, done)
      false
      iex> AshA2A.Protocol.TaskStore.terminal_immutable?(work, done)
      false
  """
  @spec terminal_immutable?(term(), term()) :: boolean()
  def terminal_immutable?(%AshA2A.Protocol.Task{} = stored, %AshA2A.Protocol.Task{} = incoming) do
    AshA2A.Protocol.Task.terminal?(stored) and task_state(stored) != task_state(incoming)
  end

  def terminal_immutable?(_stored, _incoming), do: false

  defp task_state(%AshA2A.Protocol.Task{status: %{state: state}}), do: state
  defp task_state(%AshA2A.Protocol.Task{}), do: nil

  @doc """
  Retrieves a task by ID.
  """
  @callback get(ref(), task_id :: String.t()) ::
              {:ok, AshA2A.Protocol.Task.t()} | {:error, :not_found}

  @doc """
  Stores or updates a task.

  Write contract, shared by every backend:

    * **Terminal immutable.** A write that changes the state of a stored
      terminal task is refused with `{:error, :terminal_immutable}` (see
      `terminal_immutable?/2`). A terminal task may only be rewritten with the
      same state at a strictly greater generation.
    * **Strict generation.** When both stored and incoming generations are
      integers, the incoming one must be strictly greater. Otherwise the write
      is refused with `{:error, :stale_generation}` and storage is untouched.
    * **Idempotent rewrite.** A byte-identical rewrite of the stored task
      returns `:ok` without change.
    * No tombstones: a write for an absent id is a create.
  """
  @callback put(ref(), AshA2A.Protocol.Task.t()) ::
              :ok | {:error, :terminal_immutable | :stale_generation | term()}

  @doc """
  Deletes a task by ID.
  """
  @callback delete(ref(), task_id :: String.t()) :: :ok | {:error, term()}

  @doc """
  Lists all tasks for a given context ID.
  """
  @callback list(ref(), context_id :: String.t()) :: {:ok, [AshA2A.Protocol.Task.t()]}

  @doc """
  Lists tasks with filtering and pagination options.

  ## Options

  - `:context_id` — filter by context ID
  - `:status` — filter by task state atom
  - `:status_timestamp_after` — filter to tasks updated after this DateTime
  - `:page_size` — max results to return (default 50)
  - `:page_token` — opaque cursor for pagination
  - `:history_length` — number of history entries to include (default 0)
  - `:include_artifacts` — whether to include artifacts (default false)
  """
  @callback list_all(ref(), opts :: keyword()) :: {:ok, map()}

  @doc """
  Stores or replaces a push notification config.

  Configs are identified by `id` within the scope of their `task_id`. Stores
  that implement the push callbacks own them entirely — the agent keeps no
  in-memory copy, so a delete here is authoritative.
  """
  @callback set_push_config(ref(), AshA2A.Protocol.PushNotificationConfig.t()) ::
              {:ok, AshA2A.Protocol.PushNotificationConfig.t()} | {:error, term()}

  @doc """
  Retrieves a push notification config by task ID and config ID.
  """
  @callback get_push_config(ref(), task_id :: String.t(), config_id :: String.t()) ::
              {:ok, AshA2A.Protocol.PushNotificationConfig.t()} | {:error, :not_found}

  @doc """
  Lists every push notification config registered for a task.
  """
  @callback list_push_configs(ref(), task_id :: String.t()) ::
              {:ok, [AshA2A.Protocol.PushNotificationConfig.t()]}

  @doc """
  Deletes a push notification config.

  Idempotent — deleting a config that is not present returns `:ok`.
  """
  @callback delete_push_config(ref(), task_id :: String.t(), config_id :: String.t()) :: :ok

  @optional_callbacks list_all: 2,
                      set_push_config: 2,
                      get_push_config: 3,
                      list_push_configs: 2,
                      delete_push_config: 3
end
