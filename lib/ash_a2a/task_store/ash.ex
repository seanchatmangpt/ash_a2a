defmodule AshA2A.TaskStore.Ash do
  @moduledoc """
  Ash-resource-backed `AshA2A.Protocol.TaskStore` (a2a-python
  `DatabaseTaskStore` parity).

  Rows live in `AshA2A.TaskStore.Ash.TaskRow` with columns `task_id`, `owner`,
  `context_id`, `status_state`, `last_updated`, `protocol_version`, `version`
  and `payload` (the task struct, `:term`), plus a `namespace` column holding
  the store `ref`. Push configs live in `AshA2A.TaskStore.Ash.PushRow`.

  Data layer: `Ash.DataLayer.Ets`. mix.exs lists no SQL data layer,
  so the resources use the ETS layer with the same shape a SQL
  layer would need; durability is therefore node-lifetime only.

  The ref is any string or atom naming the namespace. No process is needed.

  `put/2` is an upsert that bumps `version`. `put/3` takes
  `expected_version:` (`0` means "must not exist") and returns
  `{:error, :version_conflict}` on mismatch. Writes are serialized per task
  with a node-local `:global.trans/4` lock on `[node()]` with bounded retries.

  ## Owner scoping (`:owner` option)

  `get`, `delete`, `list`, `list_all` and the push-config callbacks accept a
  trailing `opts` keyword with `owner:`. Absent = unscoped (Handover/admin).
  `nil` or `:anonymous` match rows with no owner; a binary matches exactly;
  any other term (e.g. a tenant tuple) matches `inspect(owner)`, the same
  encoding stamped at write time. Out-of-scope rows read as `:not_found` /
  no-op deletes. `PushRow.owner` is stamped from `opts[:owner]` or inherited
  from the parent task row; `set_push_config/3` returns `{:error, :not_found}`
  when a given owner differs from the parent task's owner. `list_all/2` pushes
  owner, context_id and status filters into the Ash query; the (inclusive)
  timestamp filter, sorting and cursors stay in `Task.Filter`.

  Like the EKV store, `"a2a.auth"` and `:stream` metadata are not persisted.
  Write failures raise `AshA2A.TaskStore.Ash.WriteError`.
  """

  @behaviour AshA2A.Protocol.TaskStore

  require Ash.Query
  require Ash.Expr
  import Ash.Expr, only: [expr: 1]

  alias AshA2A.Protocol.{PushNotificationConfig, Task}
  alias AshA2A.TaskStore.Ash.{Domain, InternalActor, PushRow, TaskRow}

  @protocol_version "1.0"
  @not_persisted ["a2a.auth", :stream]
  @lock_retries 50
  @page_size 100

  # Internal actor: the TaskStore callbacks carry no Ash principal (only an
  # `owner:` scoping option applied as an explicit query filter), so every Ash
  # call runs as this named store-internal actor with authorization enabled
  # instead of `authorize?: false`.
  @ash_opts [actor: %InternalActor{}]

  defmodule WriteError do
    @moduledoc "Raised when an Ash write for the task store fails."
    defexception [:operation, :task_id, :reason]

    @impl true
    def message(%{operation: op, task_id: id, reason: reason}),
      do: "AshA2A.TaskStore.Ash #{op} of #{inspect(id)} failed: #{inspect(reason)}"
  end

  @doc "The `{module, ref}` tuple to pass as an agent's `:task_store` option."
  @spec task_store(atom() | String.t()) :: {module(), atom() | String.t()}
  def task_store(ref), do: {__MODULE__, ref}

  @impl AshA2A.Protocol.TaskStore
  def get(ref, task_id, opts \\ []) when is_binary(task_id) do
    case fetch(ref, task_id, opts) do
      %TaskRow{payload: %Task{} = task} -> {:ok, task}
      _ -> {:error, :not_found}
    end
  end

  @doc "Current optimistic-concurrency version of a task, or `0` when absent."
  @spec version(term(), String.t()) :: non_neg_integer()
  def version(ref, task_id) do
    case fetch(ref, task_id) do
      %TaskRow{version: v} -> v
      nil -> 0
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def put(ref, %Task{} = task), do: do_put(ref, task, :any)

  @doc "Upsert guarded by `expected_version:` (`0` = must not exist yet)."
  @spec put(term(), Task.t(), keyword()) ::
          :ok | {:error, :version_conflict | :terminal_immutable | :stale_generation}
  def put(ref, %Task{} = task, opts) when is_list(opts),
    do: do_put(ref, task, Keyword.get(opts, :expected_version, :any))

  @impl AshA2A.Protocol.TaskStore
  def delete(ref, task_id, opts \\ []) when is_binary(task_id) do
    with_lock(ref, task_id, fn ->
      case fetch(ref, task_id, opts) do
        nil ->
          :ok

        row ->
          # Cascade: push configs die with their task so a later owner of the
          # same task id cannot inherit the webhook.
          ns = ns(ref)

          PushRow
          |> Ash.Query.filter(namespace == ^ns and task_id == ^task_id)
          |> read_push_pages()
          |> Enum.each(&destroy!(&1, :delete_push_config, task_id))

          destroy!(row, :delete, task_id)
      end
    end)
  end

  @impl AshA2A.Protocol.TaskStore
  def list(ref, context_id, opts \\ []) do
    {:ok, ref |> all_tasks(Keyword.put(opts, :context_id, context_id)) |> Enum.to_list()}
  end

  @impl AshA2A.Protocol.TaskStore
  def list_all(ref, opts \\ []) do
    # owner/context_id/status are pushed into the Ash query; Filter.apply keeps
    # the same filters (idempotent), the timestamp filter (inclusive, left in
    # Elixir), sorting, cursor and pagination.
    ref
    |> all_tasks(opts)
    |> Task.Filter.apply(AshA2A.Protocol.TaskStore.normalize_list_opts(opts))
  end

  # --- push configs ---

  @impl AshA2A.Protocol.TaskStore
  def set_push_config(ref, %PushNotificationConfig{} = config, opts \\ []) do
    ns = ns(ref)

    # Same lock key as put/delete (task_id) so this cannot race a delete.
    result =
      with_lock(ref, config.task_id, fn ->
        parent = fetch(ref, config.task_id)
        existing = fetch_push(ref, config.task_id, config.id, [])

        case resolve_push_owner(parent, existing, opts) do
          {:ok, owner} ->
            upsert_push(existing, ns, config, owner)

          :refused ->
            {:error, :not_found}
        end
      end)

    case result do
      {:error, :not_found} = err -> err
      {:error, :version_conflict} = err -> err
      _ -> {:ok, config}
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def get_push_config(ref, task_id, config_id, opts \\ []) do
    case fetch_push(ref, task_id, config_id, opts) do
      %PushRow{payload: %PushNotificationConfig{} = c} -> {:ok, c}
      _ -> {:error, :not_found}
    end
  end

  @impl AshA2A.Protocol.TaskStore
  def list_push_configs(ref, task_id, opts \\ []) do
    ns = ns(ref)

    configs =
      PushRow
      |> Ash.Query.filter(namespace == ^ns and task_id == ^task_id)
      |> scope_owner(opts)
      |> read_push_pages()
      |> Enum.map(& &1.payload)

    {:ok, configs}
  end

  @impl AshA2A.Protocol.TaskStore
  def delete_push_config(ref, task_id, config_id, opts \\ []) do
    case fetch_push(ref, task_id, config_id, opts) do
      nil -> :ok
      row -> destroy!(row, :delete_push_config, task_id)
    end
  end

  # --- internals ---

  defp do_put(ref, %Task{id: task_id} = task, expected) when is_binary(task_id) do
    with_lock(ref, task_id, fn ->
      existing = fetch(ref, task_id)
      current = if existing, do: existing.version, else: 0

      cond do
        expected != :any and expected != current ->
          {:error, :version_conflict}

        # Terminal-state immutability: a stored terminal task never changes state.
        terminal_immutable?(existing, task) ->
          {:error, :terminal_immutable}

        # Byte-identical rewrite: no-op `:ok`, version not bumped.
        identical?(existing, task) ->
          :ok

        # Stale write: a generation not strictly greater than the stored one
        # is refused.
        stale_generation?(existing, task) ->
          {:error, :stale_generation}

        true ->
          attrs = columns(task, current + 1)
          commit(existing, ref, task_id, current, attrs)
      end
    end)
  end

  # Compare-and-set commit. The node-local lock serializes writers on one
  # node; these guards make the write itself refuse a lost update:
  #   * create: the (namespace, task_id) primary key rejects a concurrent
  #     creator, mapped to `{:error, :version_conflict}`.
  #   * update: the changeset carries a `version == current` filter, so a
  #     writer whose read is stale matches no row (StaleRecord) and is
  #     refused with `{:error, :version_conflict}` instead of overwriting.
  # F12: fetch_row/2, columns_for/2 and commit/5 stay public because
  # test/task_store_ash_policy_test.exs and test/ash_a2a_l08_task_store_ash_test.exs
  # call them (court seams); they are hidden from docs.
  @doc false
  # Court seam: reads the raw row (nil when absent) so a test can drive
  # `commit/5` directly with a deliberately stale `current`.
  def fetch_row(ref, task_id), do: fetch(ref, task_id)

  @doc false
  # Court seam: the column map `do_put/3` hands to `commit/5`.
  def columns_for(%Task{} = task, version), do: columns(task, version)

  @doc false
  # Court seam: `commit(existing_row_or_nil, ref, task_id, current_version, attrs)`.
  #
  # `Ash.DataLayer.Ets` performs the filter check and the write as separate
  # ETS get/put steps (no CAS), so the compare-and-set is made atomic here by
  # running the filter check + write under the per-task lock. `with_lock/3`
  # is re-entrant for the same process, so `do_put/3` (already holding it)
  # nests safely.
  def commit(nil, ref, task_id, _current, attrs) do
    # version is set by the :create action (starts at 1), never by the caller.
    attrs = Map.delete(attrs, :version)

    with_lock(ref, task_id, fn ->
      result =
        Domain.create_task_row(
          Map.merge(attrs, %{namespace: ns(ref), task_id: task_id}),
          @ash_opts
        )

      case result do
        {:ok, _} -> :ok
        {:error, err} -> conflict_or_raise(err, :put, task_id)
      end
    end)
  end

  def commit(row, ref, task_id, current, attrs) do
    # `version` is bumped atomically by the :update action (current + 1).
    attrs = Map.delete(attrs, :version)

    with_lock(ref, task_id, fn ->
      result =
        row
        |> Ash.Changeset.for_update(:update, attrs, @ash_opts)
        |> Ash.Changeset.filter(expr(version == ^current))
        |> Ash.update(@ash_opts)

      case result do
        {:ok, _} -> :ok
        {:error, err} -> conflict_or_raise(err, :put, task_id)
      end
    end)
  end

  defp conflict_or_raise(err, op, task_id) do
    if conflict_error?(err),
      do: {:error, :version_conflict},
      else: raise(WriteError, operation: op, task_id: task_id, reason: err)
  end

  defp conflict_error?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &conflict_error?/1)

  defp conflict_error?(%Ash.Error.Changes.StaleRecord{}), do: true

  # Only the unique-constraint shape counts as a conflict; any other
  # InvalidAttribute on :namespace/:task_id (nil, wrong type) is a real error.
  defp conflict_error?(%Ash.Error.Changes.InvalidAttribute{
         field: f,
         message: "has already been taken"
       })
       when f in [:namespace, :task_id],
       do: true

  defp conflict_error?(%Ash.Error.Changes.InvalidChanges{
         fields: fields,
         message: "has already been taken"
       })
       when is_list(fields),
       do: :namespace in fields and :task_id in fields

  defp conflict_error?(_), do: false

  defp terminal_immutable?(%TaskRow{payload: %Task{} = stored}, %Task{} = incoming),
    do: AshA2A.Protocol.TaskStore.terminal_immutable?(stored, incoming)

  defp terminal_immutable?(_, _), do: false

  defp stale_generation?(%TaskRow{payload: %Task{generation: stored}}, %Task{generation: new})
       when is_integer(stored) and is_integer(new),
       do: new <= stored

  defp stale_generation?(_, _), do: false

  defp identical?(%TaskRow{payload: %Task{} = stored}, %Task{} = incoming),
    do: stored == at_rest(incoming)

  defp identical?(_, _), do: false

  defp columns(%Task{} = task, version) do
    stored = at_rest(task)
    status = task.status

    %{
      owner: owner(task),
      context_id: task.context_id,
      status_state: status && status.state && Atom.to_string(status.state),
      last_updated: status && status.timestamp,
      protocol_version: @protocol_version,
      version: version,
      payload: stored
    }
  end

  defp owner(%Task{metadata: metadata}) when is_map(metadata) do
    case Map.get(metadata, AshA2A.Transport.Runtime.owner_key()) do
      nil -> nil
      other -> normalize_owner(other)
    end
  end

  defp owner(_), do: nil

  defp at_rest(%Task{metadata: m} = task) when is_map(m),
    do: %{task | metadata: Map.drop(m, @not_persisted)}

  defp at_rest(task), do: task

  defp fetch(ref, task_id, opts \\ []) do
    query = scope_owner(Ash.Query.new(TaskRow), opts)
    Domain.get_task_row!(ns(ref), task_id, [query: query] ++ @ash_opts)
  end

  defp fetch_push(ref, task_id, config_id, opts) do
    query = scope_owner(Ash.Query.new(PushRow), opts)
    Domain.get_push_row!(ns(ref), task_id, config_id, [query: query] ++ @ash_opts)
  end

  # Keyset-paginated read loops: memory per page is bounded by @page_size.
  defp read_task_pages(query) do
    page_all(
      &Domain.list_task_rows!([query: &1, page: &2] ++ @ash_opts),
      query,
      :task_id
    )
  end

  defp read_push_pages(query) do
    page_all(
      &Domain.list_push_rows!([query: &1, page: &2] ++ @ash_opts),
      query,
      :config_id
    )
  end

  defp page_all(fun, query, sort_field) do
    # Sort once: re-applying Ash.Query.sort per page appends a duplicate sort
    # key, so the previous page's keyset no longer matches the query.
    page_loop(fun, Ash.Query.sort(query, [{sort_field, :asc}]), nil, [])
  end

  defp page_loop(fun, query, after_key, acc) do
    page_opts = [limit: @page_size] ++ if(after_key, do: [after: after_key], else: [])
    page = fun.(query, page_opts)
    acc = [page.results | acc]

    if page.more? and page.results != [] do
      next = List.last(page.results).__metadata__.keyset
      page_loop(fun, query, next, acc)
    else
      acc |> Enum.reverse() |> Enum.concat()
    end
  end

  defp all_tasks(ref, opts) do
    ns = ns(ref)

    query =
      TaskRow
      |> Ash.Query.filter(namespace == ^ns)
      |> scope_owner(opts)

    query =
      case Keyword.get(opts, :context_id) do
        nil -> query
        cid -> Ash.Query.filter(query, context_id == ^cid)
      end

    query =
      case Keyword.get(opts, :status) do
        s when is_atom(s) and not is_nil(s) ->
          st = Atom.to_string(s)
          Ash.Query.filter(query, status_state == ^st)

        _ ->
          query
      end

    query
    |> read_task_pages()
    |> Enum.map(& &1.payload)
    |> Enum.filter(&match?(%Task{}, &1))
  end

  # Owner scoping: absent `:owner` = unscoped (Handover, admin); nil/:anonymous
  # match rows with no owner; binaries match exactly; anything else is matched
  # via `inspect/1`, the same encoding `owner/1` stamps at write time.
  defp scope_owner(query, opts) do
    case Keyword.fetch(opts, :owner) do
      :error ->
        query

      {:ok, o} ->
        case normalize_owner(o) do
          nil -> Ash.Query.filter(query, is_nil(owner))
          o -> Ash.Query.filter(query, owner == ^o)
        end
    end
  end

  # Only nil and :anonymous are ownerless (same rule as OwnerCheck); the
  # encoding itself lives in `OwnerCheck.encode_owner/1`.
  defp normalize_owner(o), do: AshA2A.TaskStore.Ash.OwnerCheck.normalize_owner(o)

  # Decide the owner stamped on a push row. A given owner must match the
  # parent task's owner (and any existing row's owner); otherwise refuse.
  # Fail closed: a missing parent task is refused unless the trusted
  # `allow_orphan: true` opt is passed (never derived from request data).
  defp resolve_push_owner(nil, existing, opts) do
    if Keyword.get(opts, :allow_orphan, false) == true do
      resolve_push_owner_orphan(existing, opts)
    else
      :refused
    end
  end

  defp resolve_push_owner(parent, existing, opts),
    do: resolve_push_owner_parent(parent, existing, opts)

  defp resolve_push_owner_orphan(existing, opts),
    do: resolve_push_owner_parent(nil, existing, opts)

  defp resolve_push_owner_parent(parent, existing, opts) do
    parent_owner = parent && parent.owner

    case Keyword.fetch(opts, :owner) do
      :error ->
        {:ok, if(parent, do: parent_owner, else: existing && existing.owner)}

      {:ok, o} ->
        given = normalize_owner(o)

        cond do
          parent != nil and parent_owner != given -> :refused
          existing != nil and existing.owner != given -> :refused
          true -> {:ok, given}
        end
    end
  end

  defp upsert_push(nil, ns, config, owner) do
    %{
      namespace: ns,
      task_id: config.task_id,
      config_id: config.id,
      payload: config,
      owner: owner
    }
    |> Domain.create_push_row(@ash_opts)
    |> ok_or_raise(:set_push_config, config.task_id)
  end

  # Owner is immutable on update (resolve_push_owner already refused any
  # mismatch), so only the payload changes.
  defp upsert_push(row, _ns, config, _owner), do: commit_push(row, config)

  @doc false
  # Court seam: version-guarded push update. A row read before another writer
  # bumped `version` matches no row and yields `{:error, :version_conflict}`.
  def commit_push(%PushRow{version: current} = row, %PushNotificationConfig{} = config) do
    result =
      row
      |> Ash.Changeset.for_update(:update, %{payload: config}, @ash_opts)
      |> Ash.Changeset.filter(expr(version == ^current))
      |> Ash.update(@ash_opts)

    case result do
      {:ok, v} -> v
      {:error, err} -> conflict_or_raise(err, :set_push_config, config.task_id)
    end
  end

  @doc false
  # Court seam: raw push row (nil when absent).
  def fetch_push_row(ref, task_id, config_id), do: fetch_push(ref, task_id, config_id, [])

  defp destroy!(row, op, id) do
    case row do
      %PushRow{} -> Domain.destroy_push_row(row, @ash_opts)
      %TaskRow{} -> Domain.destroy_task_row(row, @ash_opts)
    end
    |> ok_or_raise(op, id)

    :ok
  end

  defp ok_or_raise({:ok, v}, _op, _id), do: v
  defp ok_or_raise(:ok, _op, _id), do: :ok

  defp ok_or_raise({:error, reason}, op, id),
    do: raise(WriteError, operation: op, task_id: id, reason: reason)

  defp with_lock(ref, key, fun) do
    case :global.trans(
           {{__MODULE__, ns(ref), key}, self()},
           fn -> {:ok, fun.()} end,
           [node()],
           @lock_retries
         ) do
      {:ok, result} -> result
      :aborted -> raise WriteError, operation: :lock, task_id: key, reason: :lock_timeout
    end
  end

  defp ns(ref) when is_binary(ref), do: ref
  defp ns(ref), do: inspect(ref)
end
