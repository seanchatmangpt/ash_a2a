defmodule AshA2A.Protocol.Task.Filter do
  @moduledoc false

  @doc """
  Filters, paginates, and transforms a list of tasks.

  Tasks are sorted by `status.timestamp` descending, then filtered by the
  given options. Pagination uses task IDs as opaque cursor tokens.

  ## Options

  - `:context_id` — keep only tasks with this context ID
  - `:status` — keep only tasks in this state (atom)
  - `:status_timestamp_after` — keep only tasks updated after this DateTime
  - `:page_size` — max tasks per page (default 50)
  - `:page_token` — task ID to start after. If that task no longer exists
    (deleted between pages, or filtered out) the result is
    `{:error, :invalid_page_token}` -- never a silent restart from page one.
  - `:history_length` — truncate history (default 0 = clear)
  - `:timeline_length` — truncate timeline (nil = keep all, 0 = none, N = last N)
  - `:include_artifacts` — keep artifacts (default false)
  """
  @spec apply([AshA2A.Protocol.Task.t()], keyword()) ::
          {:ok, map()} | {:error, :invalid_page_token | :invalid_filter}
  def apply(tasks, opts \\ []) do
    case normalize_timestamp(Keyword.get(opts, :status_timestamp_after)) do
      {:ok, timestamp_after} -> do_apply(tasks, opts, timestamp_after)
      :error -> {:error, :invalid_filter}
    end
  end

  # `status_timestamp_after` is a DateTime, an ISO8601 string, or nil.
  defp normalize_timestamp(nil), do: {:ok, nil}
  defp normalize_timestamp(%DateTime{} = dt), do: {:ok, dt}

  defp normalize_timestamp(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp normalize_timestamp(_), do: :error

  defp do_apply(tasks, opts, timestamp_after) do
    context_id = Keyword.get(opts, :context_id)
    status = Keyword.get(opts, :status)
    page_size =
      case Keyword.get(opts, :page_size) do
        n when is_integer(n) and n > 0 -> min(n, 100)
        _ -> 50
      end

    page_token = Keyword.get(opts, :page_token)
    history_length = Keyword.get(opts, :history_length, 0)
    include_artifacts = Keyword.get(opts, :include_artifacts, false)
    # ListTasksRequest.timeline_length: nil (unset) keeps the whole timeline.
    timeline_length = Keyword.get(opts, :timeline_length)

    filtered =
      tasks
      |> Enum.sort_by(&sort_key/1, :desc)
      |> maybe_filter(&(&1.context_id == context_id), context_id)
      |> maybe_filter(&(status_state(&1) == status), status)
      |> maybe_filter_timestamp(timestamp_after)

    total_size = length(filtered)

    case paginate(filtered, page_token) do
      {:error, _} = err ->
        err

      {:ok, remaining} ->
        page = Enum.take(remaining, page_size)

        next_token =
          if length(remaining) > page_size do
            page |> List.last() |> encode_cursor()
          else
            ""
          end

        tasks =
          Enum.map(page, fn task ->
            task
            |> AshA2A.Protocol.Task.truncate_history(history_length)
            |> AshA2A.Protocol.Task.Generation.truncate_timeline(timeline_length)
            |> maybe_strip_artifacts(include_artifacts)
          end)

        {:ok,
         %{
           tasks: tasks,
           total_size: total_size,
           page_size: page_size,
           next_page_token: next_token
         }}
    end
  end

  # Deterministic total order: status timestamp descending, then id descending
  # as the tie-breaker. A nil status or timestamp sorts last (epoch 0).
  defp sort_key(task), do: {timestamp_us(task), task.id || ""}

  defp timestamp_us(%{status: %{timestamp: %DateTime{} = ts}}),
    do: DateTime.to_unix(ts, :microsecond)

  defp timestamp_us(_task), do: 0

  defp status_state(%{status: %{state: state}}), do: state
  defp status_state(_task), do: nil

  defp maybe_filter(tasks, _fun, nil), do: tasks
  defp maybe_filter(tasks, fun, _val), do: Enum.filter(tasks, fun)

  defp maybe_filter_timestamp(tasks, nil), do: tasks

  defp maybe_filter_timestamp(tasks, after_dt) do
    Enum.filter(tasks, fn task ->
      case task do
        %{status: %{timestamp: %DateTime{} = ts}} -> DateTime.compare(ts, after_dt) in [:gt, :eq]
        _ -> false
      end
    end)
  end

  defp paginate(tasks, nil), do: {:ok, tasks}
  defp paginate(tasks, ""), do: {:ok, tasks}

  # Opaque cursor: url-safe base64 of "<timestamp_us>:<id>". Resumes strictly
  # after that sort key, so it stays valid when the cursor task itself was
  # filtered out or deleted between pages. A legacy raw task-id token is still
  # honoured when that task is present.
  defp paginate(tasks, token) when is_binary(token) do
    case decode_cursor(token) do
      {:ok, key} ->
        {:ok, Enum.filter(tasks, &(sort_key(&1) < key))}

      :error ->
        # Not a validly signed cursor: only a raw task id present in the
        # (filtered) list is honoured; a forged or tampered cursor never is.
        case Enum.split_while(tasks, &(&1.id != token)) do
          {_before, [_match | rest]} -> {:ok, rest}
          {_, []} -> {:error, :invalid_page_token}
        end
    end
  end

  defp paginate(_tasks, _token), do: {:error, :invalid_page_token}

  # Signed cursor: `base64url("<timestamp_us>:<id>") <> "." <> base64url(HMAC)`.
  defp encode_cursor(task) do
    {ts, id} = sort_key(task)
    payload = Base.url_encode64("#{ts}:#{id}", padding: false)
    payload <> "." <> Base.url_encode64(mac(payload), padding: false)
  end

  defp decode_cursor(token) do
    case String.split(token, ".", parts: 2) do
      [payload, sig] -> verify_and_decode_cursor(payload, sig)
      [_missing_sig] -> :error
    end
  end

  defp verify_and_decode_cursor(payload, sig) do
    expected = mac(payload)

    case Base.url_decode64(sig, padding: false) do
      {:ok, sig_raw} when byte_size(sig_raw) == byte_size(expected) ->
        if :crypto.hash_equals(sig_raw, expected) do
          decode_cursor_payload(payload)
        else
          :error
        end

      {:ok, _wrong_length_sig} ->
        :error

      :error ->
        :error
    end
  end

  defp decode_cursor_payload(payload) do
    case Base.url_decode64(payload, padding: false) do
      {:ok, raw} -> parse_cursor_payload(raw)
      :error -> :error
    end
  end

  defp parse_cursor_payload(raw) do
    case String.split(raw, ":", parts: 2) do
      [ts, id] when id != "" ->
        case Integer.parse(ts) do
          {ts_int, ""} -> {:ok, {ts_int, id}}
          {_ts_int, _trailing} -> :error
          :error -> :error
        end

      [_ts, ""] ->
        :error

      [_missing_id] ->
        :error
    end
  end

  defp mac(payload), do: :crypto.mac(:hmac, :sha256, page_token_key(), payload)

  # Per-node HMAC key: `config :ash_a2a, :page_token_key`, else a key generated
  # once per BEAM boot (cursors then do not survive a restart).
  defp page_token_key do
    case Application.get_env(:ash_a2a, :page_token_key) do
      key when is_binary(key) and key != "" ->
        key

      _ ->
        case :persistent_term.get({__MODULE__, :page_token_key}, nil) do
          nil -> init_key()
          key -> key
        end
    end
  end

  # Single-writer init: the lock serializes racers and the in-lock re-check
  # means exactly one key is ever generated and put per boot.
  defp init_key do
    pt_key = {__MODULE__, :page_token_key}

    {:global, result} =
      {:global,
       :global.trans({{__MODULE__, :page_token_key_init}, self()}, fn ->
         case :persistent_term.get(pt_key, nil) do
           nil ->
             key = :crypto.strong_rand_bytes(32)
             :persistent_term.put(pt_key, key)
             key

           key ->
             key
         end
       end, [node()], :infinity)}

    result
  end

  defp maybe_strip_artifacts(task, true), do: task
  defp maybe_strip_artifacts(task, _), do: %{task | artifacts: []}
end
