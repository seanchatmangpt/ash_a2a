# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Telemetry.OcelSink do
  @moduledoc """
  Non-HTTP OCEL sinks for `AshA2A.Telemetry.OcelForwarder`.

  `config :ash_a2a, :ocel_sinks` is a list of:

    * `:http` -- existing POST to `/ocel/events` (handled by the forwarder).
    * `:accumulator` -- direct `BeamPM.OcelAccumulator.ingest/2`, guarded with
      `Code.ensure_loaded?/1`. `{:duplicate_record, _}` counts as success, so
      redelivery of a deterministic `event_id` is idempotent.
    * `:jsonl` -- append one JSON line per event to
      `config :ash_a2a, :ocel_jsonl_path`; `{:jsonl, path}` names the path.

  Default sinks: `[:http]`. An event is the OCEL map the forwarder builds:
  `"event_id"`, `"event_type"`, `"event_time"`, `"attributes"`,
  `"relationships"` (list of `%{"object_id", "qualifier"}`) and `"objects"`
  (list of `%{"object_id", "object_type"}`).
  """

  require Logger

  alias AshA2A.Telemetry.OcelConsumer
  alias AshA2A.Telemetry.Redact

  @doc "Configured sinks."
  @spec sinks() :: [atom() | {:jsonl, Path.t()}]
  def sinks do
    case Application.get_env(:ash_a2a, :ocel_sinks, [:http]) do
      list when is_list(list) ->
        list

      invalid ->
        Logger.warning(
          "AshA2A.Telemetry.OcelSink: invalid :ocel_sinks config (#{inspect(Redact.term_shape(invalid))}); falling back to [:http]"
        )

        [:http]
    end
  end

  @doc "Delivers to one non-HTTP sink. Returns `:ok | {:error, term()}`."
  @spec deliver(atom() | {:jsonl, Path.t()}, map()) :: :ok | {:error, term()}
  def deliver(:jsonl, event) when is_map(event) do
    case Application.get_env(:ash_a2a, :ocel_jsonl_path) do
      path when is_binary(path) and path != "" -> deliver({:jsonl, path}, event)
      _ -> {:error, :ocel_jsonl_path_unset}
    end
  end

  def deliver({:jsonl, ""}, event) when is_map(event), do: {:error, :ocel_jsonl_path_unset}

  def deliver({:jsonl, path}, event)
      when is_binary(path) and path != "" and is_map(event) do
    case OcelConsumer.protect(fn ->
           with {:ok, json} <- Jason.encode(event),
                :ok <- File.write(path, json <> "\n", [:append]) do
             :ok
           else
             {:error, reason} -> {:error, {:jsonl_failed, Redact.error_summary(reason)}}
           end
         end) do
      {:ok, result} ->
        result

      {:raised, error} ->
        {:error, {:jsonl_failed, Redact.error_summary(error)}}

      {:caught, kind, reason} ->
        {:error, {:jsonl_failed, {kind, Redact.error_summary(reason)}}}
    end
  end

  def deliver(:accumulator, event) when is_map(event) do
    case OcelConsumer.protect(fn -> deliver_accumulator(event) end) do
      {:ok, result} ->
        result

      {:raised, error} ->
        {:error, {:accumulator_failed, Redact.error_summary(error)}}

      {:caught, kind, reason} ->
        {:error, {:accumulator_failed, {kind, Redact.error_summary(reason)}}}
    end
  end

  def deliver(_sink, event) when not is_map(event),
    do: {:error, {:invalid_event, Redact.term_shape(event)}}

  def deliver(other, _event), do: {:error, {:unknown_sink, Redact.term_shape(other)}}

  defp deliver_accumulator(event) do
    acc = BeamPM.OcelAccumulator
    event_mod = BeamPM.Types.OcelEvent
    object_mod = BeamPM.Types.OcelObject
    rel_mod = BeamPM.Types.OcelRelationship

    if Enum.all?([acc, event_mod, object_mod, rel_mod], &Code.ensure_loaded?/1) do
      rels =
        for r <- Map.get(event, "relationships", []) do
          struct(rel_mod, qualifier: r["qualifier"], object_id: r["object_id"])
        end

      ev =
        struct(event_mod,
          event_id: event["event_id"],
          event_type: event["event_type"],
          event_time: event["event_time"],
          attributes: event["attributes"]
        )

      objects =
        for o <- Map.get(event, "objects", []) do
          {struct(object_mod,
             object_id: o["object_id"],
             object_type: o["object_type"],
             attributes: %{}
           ), []}
        end

      ingest_event(acc, [{ev, rels}], objects)
    else
      {:error, :accumulator_unavailable}
    end
  end

  # The accumulator refuses the WHOLE call on any duplicate key, and an
  # object shared by several events of one command is a duplicate after the
  # first. Duplicate event => idempotent redelivery (:ok). Duplicate object =>
  # retry once with objects stripped (the objects already exist), so the event
  # is never swallowed. This is reset-safe: no sink-side seen-set can go stale.
  defp ingest_event(acc, events, objects) do
    # credo:disable-for-next-line
    case apply(acc, :ingest, [events, objects]) do
      {:ok, _} ->
        :ok

      {:error, {:duplicate_record, {:event, _}}} ->
        :ok

      {:error, {:duplicate_record, {:object, _}}} when objects != [] ->
        ingest_event(acc, events, [])

      {:error, _} = error ->
        error

      other ->
        {:error, {:accumulator_unexpected_reply, Redact.error_summary(other)}}
    end
  end

  @doc """
  Deterministic OCEL event id: `"sha512:"`-prefixed 128-char lowercase hex
  SHA-512 over the length-prefixed fields `command_id, capability_id, stage, seq`
  (`"<byte_size>:<field>"`, so fields containing separators cannot alias).
  Boundary ids are deterministic per `(command, stage)`; observe ids are unique
  per invocation (the dispatcher supplies a unique `seq` when the message has
  no id).
  """
  @spec event_id(term(), term(), term(), term()) :: String.t()
  def event_id(command_id, capability_id, stage, seq) do
    digest =
      [command_id, capability_id, stage, seq]
      |> Enum.map_join(fn field ->
        s = field_to_string(field)
        "#{byte_size(s)}:#{s}"
      end)
      |> then(&:crypto.hash(:sha512, &1))
      |> Base.encode16(case: :lower)

    "sha512:" <> digest
  end

  defp field_to_string(nil), do: "nil"
  defp field_to_string(field) when is_atom(field), do: "atom:" <> Atom.to_string(field)
  defp field_to_string(field) when is_binary(field), do: "bin:" <> field
  defp field_to_string(field) when is_number(field), do: "num:" <> to_string(field)

  defp field_to_string(field),
    do: "term:" <> :erlang.term_to_binary(field, [:deterministic])
end
