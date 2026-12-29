# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Telemetry.OcelConsumer do
  @moduledoc """
  Shared lifecycle and isolation helpers for OCEL `:telemetry` consumers.

  Provides serialized, idempotent handler attachment (`attach_once!/4` and
  transactional `attach!/2` with rollback on failure), bulk detachment
  (`detach/1`), and non-discarding exception/catch isolation (`protect/1`) for
  delivery callbacks.
  """

  require Logger

  alias AshA2A.Telemetry.Redact

  @typedoc "A `:telemetry` handler attachment specification `{id, event, config}`."
  @type handler_spec ::
          {:telemetry.handler_id(), :telemetry.event_name(), :telemetry.handler_config()}

  @doc """
  Attaches `handler_fun` to each `{id, event, config}` tuple in `specs` via
  `attach_once!/4`.

  If attaching any spec fails, rolls back all handlers already attached by
  earlier specs in `specs` before re-raising.
  """
  @spec attach!([handler_spec()], :telemetry.handler_function()) :: :ok
  def attach!(specs, handler_fun) when is_list(specs) and is_function(handler_fun, 4) do
    attach_all(specs, handler_fun, [])
  end

  @doc """
  Atomically attaches `handler_fun` to `event` under `id` with `config`,
  serialized across callers via `:global.trans/2`.

  Checks `:telemetry.list_handlers/1` inside the lock for an exact
  `{id, event, handler_fun, config}` match before detaching or re-attaching.
  Raises `ArgumentError` if attachment or re-attachment fails.
  """
  @spec attach_once!(
          :telemetry.handler_id(),
          :telemetry.event_name(),
          :telemetry.handler_function(),
          :telemetry.handler_config()
        ) :: :ok
  def attach_once!(id, event, handler_fun, config)
      when is_list(event) and is_function(handler_fun, 4) do
    :global.trans({__MODULE__, id}, fn ->
      do_attach_once!(id, event, handler_fun, config)
    end)
  end

  defp attach_all([], _handler_fun, _attached_ids), do: :ok

  defp attach_all([spec | rest], handler_fun, attached_ids) do
    id =
      try do
        {id, event, config} = spec
        attach_once!(id, event, handler_fun, config)
        id
      rescue
        error ->
          rollback_attached(attached_ids)
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          rollback_attached(attached_ids)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    attach_all(rest, handler_fun, [id | attached_ids])
  end

  defp do_attach_once!(id, event, handler_fun, config) do
    if exact_handler_attached?(id, event, handler_fun, config) do
      :ok
    else
      case :telemetry.attach(id, event, handler_fun, config) do
        :ok ->
          :ok

        {:error, :already_exists} ->
          Logger.debug(
            "AshA2A.Telemetry.OcelConsumer: handler #{redact_handler_id(id)} already exists for #{inspect(event)}; re-attaching"
          )

          detach_if_present(id)

          case :telemetry.attach(id, event, handler_fun, config) do
            :ok ->
              :ok

            {:error, reason} ->
              raise ArgumentError, attach_error_message(id, event, reason)
          end

        {:error, reason} ->
          raise ArgumentError, attach_error_message(id, event, reason)
      end
    end
  end

  defp exact_handler_attached?(id, event, handler_fun, config) do
    event
    |> :telemetry.list_handlers()
    |> Enum.any?(fn
      %{id: ^id, event_name: ^event, function: ^handler_fun, config: ^config} -> true
      _ -> false
    end)
  end

  defp rollback_attached(attached_ids) do
    attached_ids
    |> Enum.uniq()
    |> Enum.each(&detach_if_present/1)
  end

  defp detach_if_present(id) do
    case :telemetry.detach(id) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end
  end

  defp attach_error_message(id, event, reason) do
    "failed to attach telemetry handler #{redact_handler_id(id)} for #{inspect(event)}: #{inspect(Redact.error_summary(reason))}"
  end

  defp redact_handler_id(id) when is_atom(id), do: inspect(id)

  defp redact_handler_id(id) when is_tuple(id) do
    if id |> Tuple.to_list() |> Enum.all?(&is_atom/1) do
      inspect(id)
    else
      inspect(Redact.term_shape(id))
    end
  end

  defp redact_handler_id(id), do: inspect(Redact.term_shape(id))

  @doc """
  Detaches each `:telemetry` handler in `handler_ids`.

  Returns `:ok` if at least one handler was detached, or `{:error, :not_found}`
  otherwise.
  """
  @spec detach([:telemetry.handler_id()]) :: :ok | {:error, :not_found}
  def detach(handler_ids) when is_list(handler_ids) do
    results = Enum.map(handler_ids, &:telemetry.detach/1)
    if :ok in results, do: :ok, else: {:error, :not_found}
  end

  @doc """
  Executes `fun` while capturing raised exceptions and thrown/exited/errored
  catches without discarding the caught `reason`.
  """
  @spec protect((-> result)) ::
          {:ok, result}
          | {:raised, Exception.t()}
          | {:caught, :throw | :exit | :error, term()}
        when result: var
  def protect(fun) when is_function(fun, 0) do
    try do
      {:ok, fun.()}
    rescue
      error -> {:raised, error}
    catch
      kind, reason -> {:caught, kind, reason}
    end
  end
end
