# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.A2ATransport.Ownership do
  @moduledoc """
  Task ownership and credential hygiene for `AshA2A.A2ATransport.Plug`.

  The vendored `AshA2A.Protocol.Plug` stores the caller's verified identity in the call
  metadata as `"a2a.auth"`, and `AshA2A.Protocol.Agent` copies call metadata verbatim into
  `task.metadata`. Two consequences this module closes for the methods the
  transport implements itself:

    * **Owner scope.** `tasks/resubscribe`, `tasks/pushNotificationConfig/*`
      and continuation (`message/*` naming an existing task) only act on a
      task owned by the verified caller. Ownership is
      `AshA2A.Transport.Runtime.owner/1` (the recorded `"ash_a2a.owner"` key,
      else the principal of the atom-keyed `"a2a.auth"` identity -- the shape
      a JSON caller cannot forge), compared with
      `AshA2A.Transport.Principal.key/1` of the conn's verified identity. A
      foreign task is reported exactly like a missing one (`-32001`), so its
      existence is not revealed.
    * **No credential echo.** Every payload the transport publishes (SSE
      frames to any subscriber, webhook bodies to third-party receivers) is
      stripped of `"a2a.auth"`, the owner key and the raw stream reference.
  """

  alias AshA2A.Protocol.JSONRPC.Error
  alias AshA2A.Transport.{Principal, Runtime}

  @internal_keys ["a2a.auth", "ash_a2a.owner", :stream]
  @envelope_keys ["task", "statusUpdate", "artifactUpdate", "messageUpdate"]

  @doc "Principal key of the verified caller on `conn` (`:anonymous` when none)."
  @spec caller(Plug.Conn.t()) :: Principal.key()
  def caller(conn) do
    case AshA2A.Protocol.Plug.Auth.get_identity(conn) do
      %{identity: identity} -> Principal.key(identity)
      _ -> :anonymous
    end
  end

  @doc """
  Fetches `task_id` from `agent` when `principal` owns it. A foreign task is
  `{:error, :not_found}`, indistinguishable from a missing one.
  """
  @spec fetch(GenServer.server(), term(), Principal.key()) ::
          {:ok, AshA2A.Protocol.Task.t()} | {:error, :not_found}
  def fetch(agent, task_id, principal) do
    case fetch_strict(agent, task_id, principal) do
      {:ok, task} -> {:ok, task}
      {:error, _} -> {:error, :not_found}
    end
  end

  @doc """
  Like `fetch/3` but distinguishes an unreachable agent (`GenServer.call`
  exit: timeout, noproc, a bare agent without the clause) as
  `{:error, :unavailable}` instead of crashing the connection process.
  """
  @spec fetch_strict(GenServer.server(), term(), Principal.key()) ::
          {:ok, AshA2A.Protocol.Task.t()} | {:error, :not_found | :unavailable}
  def fetch_strict(agent, task_id, principal) when is_binary(task_id) do
    with {:ok, task} <- GenServer.call(agent, {:get_task, task_id}),
         true <- Runtime.owned_by?(task, principal) do
      {:ok, task}
    else
      false -> {:error, :not_found}
      {:error, _reason} -> {:error, :not_found}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def fetch_strict(_agent, _task_id, _principal), do: {:error, :not_found}

  @doc """
  Applies the vendored plug's `:authorize_task` seam (`{auth, context}` as built
  by the transport plug). A denial is -32001 unless the authorizer returns its
  own typed `%Error{}`.
  """
  @spec authorize(nil | {term(), map()}, atom(), term()) :: :ok | {:error, Error.t()}
  def authorize(nil, _operation, _task), do: :ok

  def authorize({auth, context}, operation, task) do
    result =
      try do
        case auth do
          fun when is_function(fun, 3) -> fun.(operation, task, context)
          fun when is_function(fun, 2) -> fun.(operation, task)
          {m, f} -> apply(m, f, [operation, task, context])
        end
      rescue
        _ -> :denied
      end

    case result do
      ok when ok in [:ok, true] -> :ok
      {:ok, _} -> :ok
      {:error, %Error{} = error} -> {:error, error}
      _deny -> {:error, Error.task_not_found()}
    end
  end

  @doc """
  Removes verified auth, owner key and stream ref from a task's metadata --
  from `status.message.metadata`, from `artifacts`, and from every
  history/timeline message's metadata (EV10-F1: caller-supplied
  `message.metadata` rides into the stored history and must not be echoed).
  """
  @spec strip_task(AshA2A.Protocol.Task.t()) :: AshA2A.Protocol.Task.t()
  def strip_task(%AshA2A.Protocol.Task{} = task) do
    task
    |> drop_from()
    |> drop_from_status()
    |> drop_from_artifacts()
    |> drop_from_history()
    |> drop_from_timeline()
  end

  def strip_task(task), do: task

  @doc """
  Removes the same keys from an already-encoded (wire) task or stream-response
  envelope (`"task"`, `"statusUpdate"`, `"artifactUpdate"`, `"messageUpdate"`),
  including nested `status.message.metadata`, `artifact.metadata`,
  `artifacts[*].metadata`, and `message.metadata`.
  """
  @spec strip_wire(map()) :: map()
  def strip_wire(%{} = wire) do
    wire
    |> strip_wire_envelope()
    |> drop_wire_metadata()
    |> drop_wire_status()
    |> drop_wire_message()
    |> drop_wire_artifact()
    |> drop_wire_artifacts()
    |> drop_wire_history()
    |> drop_wire_timeline()
  end

  def strip_wire(wire), do: wire

  defp strip_wire_envelope(wire) do
    Enum.reduce(@envelope_keys, wire, fn key, acc ->
      case acc do
        %{^key => %{} = inner} -> %{acc | key => strip_wire(inner)}
        _ -> acc
      end
    end)
  end

  # The v1.1 timeline mirrors history messages; its entries echo the same
  # caller-supplied message metadata and must be scrubbed identically.
  defp drop_from_timeline(%{timeline: timeline} = task) when is_list(timeline),
    do: %{task | timeline: Enum.map(timeline, &strip_entry/1)}

  defp drop_from_timeline(task), do: task

  defp drop_wire_timeline(%{"timeline" => timeline} = wire) when is_list(timeline),
    do: %{wire | "timeline" => Enum.map(timeline, &strip_entry/1)}

  defp drop_wire_timeline(wire), do: wire

  defp strip_entry(%{message: %{} = message} = entry),
    do: %{entry | message: strip_message(message)}

  defp strip_entry(%{"message" => %{} = message} = entry),
    do: %{entry | "message" => strip_message(message)}

  defp strip_entry(entry), do: entry

  defp drop_from(%{metadata: metadata} = task) when is_map(metadata),
    do: %{task | metadata: Map.drop(metadata, @internal_keys)}

  defp drop_from(task), do: task

  defp drop_from_status(%{status: %{message: %{} = message} = status} = task),
    do: %{task | status: %{status | message: strip_message(message)}}

  defp drop_from_status(task), do: task

  defp drop_from_artifacts(%{artifacts: artifacts} = task) when is_list(artifacts),
    do: %{task | artifacts: Enum.map(artifacts, &strip_metadata/1)}

  defp drop_from_artifacts(task), do: task

  defp drop_from_history(%{history: history} = task) when is_list(history),
    do: %{task | history: Enum.map(history, &strip_message/1)}

  defp drop_from_history(task), do: task

  # A metadata Struct left empty by the scrub is dropped, not sent as `{}`:
  # the other bindings omit an unset `Task.metadata`, and one task must be
  # the same message on every binding (spec 5.1).
  defp drop_wire_metadata(%{"metadata" => %{} = metadata} = wire) do
    case Map.drop(metadata, @internal_keys) do
      empty when empty == %{} -> Map.delete(wire, "metadata")
      kept -> %{wire | "metadata" => kept}
    end
  end

  defp drop_wire_metadata(wire), do: wire

  defp drop_wire_status(%{"status" => %{"message" => %{} = message} = status} = wire),
    do: %{wire | "status" => %{status | "message" => strip_message(message)}}

  defp drop_wire_status(wire), do: wire

  defp drop_wire_message(%{"message" => %{} = message} = wire),
    do: %{wire | "message" => strip_message(message)}

  defp drop_wire_message(wire), do: wire

  defp drop_wire_artifact(%{"artifact" => %{} = artifact} = wire),
    do: %{wire | "artifact" => drop_wire_metadata(artifact)}

  defp drop_wire_artifact(wire), do: wire

  defp drop_wire_artifacts(%{"artifacts" => artifacts} = wire) when is_list(artifacts),
    do: %{wire | "artifacts" => Enum.map(artifacts, &drop_wire_metadata/1)}

  defp drop_wire_artifacts(wire), do: wire

  defp drop_wire_history(%{"history" => history} = wire) when is_list(history),
    do: %{wire | "history" => Enum.map(history, &strip_message/1)}

  defp drop_wire_history(wire), do: wire

  defp strip_message(message), do: strip_metadata(message)

  defp strip_metadata(%{metadata: metadata} = item) when is_map(metadata),
    do: %{item | metadata: Map.drop(metadata, @internal_keys)}

  defp strip_metadata(%{"metadata" => %{} = metadata} = item),
    do: %{item | "metadata" => Map.drop(metadata, @internal_keys)}

  defp strip_metadata(item), do: item

  @doc """
  Drops the caller-forgeable internal keys from JSON-RPC `params.metadata` and
  `params.message.metadata` so a caller can neither overwrite the verified
  `"a2a.auth"` nor claim an owner.
  """
  @spec sanitize_params(map()) :: map()
  def sanitize_params(%{} = params) do
    params
    |> drop_param_metadata()
    |> drop_param_message_metadata()
  end

  def sanitize_params(params), do: params

  defp drop_param_metadata(%{"metadata" => %{} = metadata} = params),
    do: %{params | "metadata" => Map.drop(metadata, @internal_keys)}

  defp drop_param_metadata(params), do: params

  defp drop_param_message_metadata(%{"message" => %{} = message} = params),
    do: %{params | "message" => strip_message(message)}

  defp drop_param_message_metadata(params), do: params
end
