# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Evidence.Ocel2 do
  @moduledoc """
  IEEE OCEL v2 ndjson serialization for affidavit-sealed evidence (PRD
  v26.10.4 §4.6, FR-06.3).

  A receipt sealed by the real Affidavit WASM engine
  (`AshA2A.Evidence.Affidavit.assemble_receipt/1`, format `core/v1`:
  `{format_version, events, chain_hash}` with a SHA-512 rolling chain over
  `{id, seq, event_type, objects, payload_commitment}`) is projected into an
  OCEL v2 ndjson stream of event lines and object lines that correlates the
  four FR-06.3 object types: `WorkOrder`, `Agent`, `EvidencePackage`,
  `Resource`.

  ## Line shapes

  An *event line* carries the same five keys the repo's existing OCEL
  egress (`AshA2A.Telemetry.OcelForwarder`) already emits:
  `event_id`, `event_type`, `event_time` (ISO 8601 UTC), `attributes`
  (string-keyed map), and `relationships` (a list of
  `{qualifier, object_id, object_type}`).

  An *object line* carries `object_id`, `object_type` and `attributes` (a
  list of `{name, time, value}` rows — the OCEL v2 object-attribute form,
  where every attribute value is a timed row, not a fixed field).

  ## Validation

  `validate/2` checks the stream structurally and returns the repo's typed
  refusal shape `{:error, %{code: atom, detail: String.t()}}` — never a
  crash — for:

    * a line that is neither a well-formed event line nor a well-formed
      object line (`:bad_field`, `:missing_field`);
    * an `event_time` that is not ISO 8601 (`:bad_field`);
    * a relationship that does not name a declared object in the same
      stream (`:undeclared_object`) — the correlation closure FR-06.3
      requires;
    * an object whose `object_type` is outside the configured object-type
      vocabulary (`:unknown_object_type`).

  The default vocabulary is exactly the FR-06.3 four.
  """

  @object_types ~w(WorkOrder Agent EvidencePackage Resource)

  @typedoc "Typed refusal, matching the shape used across AshA2A."
  @type refusal :: {:error, %{code: atom(), detail: String.t()}}

  @doc "The FR-06.3 correlated object-type vocabulary."
  @spec object_types() :: [String.t()]
  def object_types, do: @object_types

  @doc """
  Builds one OCEL v2 object line.

  `attributes` is a map or keyword of object attribute values; each becomes a
  timed row `{name, time, value}` stamped at `time` (default: now, UTC).
  """
  @spec object(String.t(), String.t(), map() | keyword(), DateTime.t()) :: map()
  def object(object_id, object_type, attributes \\ %{}, time \\ DateTime.utc_now())
      when is_binary(object_id) and is_binary(object_type) do
    %{
      "object_id" => object_id,
      "object_type" => object_type,
      "attributes" =>
        attributes
        |> Map.new(fn {name, value} ->
          {to_string(name),
           %{"name" => to_string(name), "time" => iso8601(time), "value" => value}}
        end)
        |> Map.values()
    }
  end

  @doc """
  Builds one OCEL v2 event line (the same five-key shape
  `AshA2A.Telemetry.OcelForwarder` emits).
  """
  @spec event(String.t(), String.t(), DateTime.t(), map(), [map()]) :: map()
  def event(
        event_id,
        event_type,
        event_time \\ DateTime.utc_now(),
        attributes \\ %{},
        relationships \\ []
      )
      when is_binary(event_id) and is_binary(event_type) and is_map(attributes) and
             is_list(relationships) do
    %{
      "event_id" => event_id,
      "event_type" => event_type,
      "event_time" => iso8601(event_time),
      "attributes" => attributes,
      "relationships" => relationships
    }
  end

  @doc """
  Projects a sealed `core/v1` receipt into an OCEL v2 stream (a list of
  event lines and object lines) that correlates `object_types/0`.

  Each receipt event becomes one OCEL event line whose relationships name the
  receipt event's own objects (`"id:type[:qualifier]"` refs — the assemble
  op's own normal form); each distinct object becomes one OCEL object line.
  Attributes carried on the OCEL event line: `seq`, `payload_commitment` and
  the receipt's format version, so the stream carries everything needed to
  replay to the same receipt bytes.

  `opts`: `:time` — the OCEL `event_time`/attribute timestamps (the receipt
  itself carries no wall-clock stamps; supply a fixed `DateTime` to make the
  projection byte-reproducible).

  Refuses `{:error, %{code: :bad_field}}` if the argument is not a `core/v1`
  receipt shape.
  """
  @spec from_receipt(map(), keyword()) :: {:ok, [map()]} | refusal()
  def from_receipt(receipt, opts \\ [])

  def from_receipt(%{} = receipt, opts) do
    time = resolve_timestamp(opts)

    with {:ok, {format_version, events}} <- validate_receipt_header(receipt),
         {:ok, {event_lines, object_refs}} <- project_events(events, format_version, time) do
      object_lines =
        object_refs
        |> Enum.map(fn {id, type, _qualifier} -> {id, type} end)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.map(fn {id, type} -> object(id, type, %{"sealed" => true}, time) end)

      {:ok, Enum.sort_by(event_lines ++ object_lines, &line_sort_key/1)}
    end
  end

  def from_receipt(other, _opts),
    do:
      {:error,
       %{
         code: :bad_field,
         detail: "not a core/v1 receipt: expected map, got #{value_summary(other)}"
       }}

  defp resolve_timestamp(opts) do
    Keyword.get(opts, :time) || Keyword.get(opts, :timestamp) || DateTime.utc_now()
  end

  defp validate_receipt_header(%{"format_version" => "core/v1"} = receipt) do
    with {:ok, events} <- validate_receipt_events(Map.get(receipt, "events")),
         {:ok, _chain_hash} <-
           validate_digest_commitment(Map.get(receipt, "chain_hash"), "chain_hash") do
      {:ok, {"core/v1", events}}
    end
  end

  defp validate_receipt_header(%{"format_version" => other}) do
    {:error,
     %{
       code: :bad_field,
       detail: "not a core/v1 receipt: unsupported format_version (#{value_summary(other)})"
     }}
  end

  defp validate_receipt_header(_receipt) do
    {:error, %{code: :bad_field, detail: "not a core/v1 receipt: missing format_version"}}
  end

  defp validate_receipt_events(events) when is_list(events) and events != [] do
    {:ok, events}
  end

  defp validate_receipt_events([]) do
    {:error, %{code: :bad_field, detail: "not a core/v1 receipt: events must be non-empty"}}
  end

  defp validate_receipt_events(other) do
    {:error,
     %{
       code: :bad_field,
       detail: "not a core/v1 receipt: events must be a non-empty list, got #{value_summary(other)}"
     }}
  end

  defp validate_digest_commitment(value, field_name) when is_binary(value) and value != "" do
    if sha256_prefixed?(value) do
      {:error,
       %{
         code: :bad_field,
         detail: "#{field_name} rejects sha256: prefix (#{byte_size(value)}B)"
       }}
    else
      {:ok, value}
    end
  end

  defp validate_digest_commitment(other, field_name) do
    {:error,
     %{
       code: :bad_field,
       detail: "#{field_name} must be a non-empty string, got #{value_summary(other)}"
     }}
  end

  defp sha256_prefixed?(value) when is_binary(value) and byte_size(value) >= 7 do
    String.downcase(binary_part(value, 0, 7)) == "sha256:"
  end

  defp sha256_prefixed?(_value), do: false

  defp project_events(events, format_version, time) do
    Enum.reduce_while(events, {:ok, {[], []}}, fn event, {:ok, {lines_acc, refs_acc}} ->
      case project_event(event, format_version, time) do
        {:ok, line, refs} ->
          {:cont, {:ok, {[line | lines_acc], refs ++ refs_acc}}}

        {:error, _} = refusal ->
          {:halt, refusal}
      end
    end)
    |> case do
      {:ok, {lines, refs}} -> {:ok, {Enum.reverse(lines), refs}}
      refusal -> refusal
    end
  end

  defp project_event(%{} = event, format_version, time) do
    with {:ok, event_id} <- validate_non_empty_string(Map.get(event, "id"), "id"),
         {:ok, event_type} <-
           validate_non_empty_string(Map.get(event, "event_type"), "event_type"),
         {:ok, seq} <- validate_non_neg_int(Map.get(event, "seq"), "seq"),
         {:ok, payload_commitment} <-
           validate_digest_commitment(
             Map.get(event, "payload_commitment"),
             "payload_commitment"
           ),
         {:ok, refs} <- receipt_object_refs(Map.get(event, "objects", [])) do
      line =
        event(
          event_id,
          event_type,
          time,
          %{
            "seq" => seq,
            "payload_commitment" => payload_commitment,
            "format_version" => format_version
          },
          Enum.map(refs, fn {oid, otype, qualifier} ->
            %{"qualifier" => qualifier || "related", "object_id" => oid, "object_type" => otype}
          end)
        )

      {:ok, line, refs}
    end
  end

  defp project_event(other, _format_version, _time) do
    {:error,
     %{
       code: :bad_field,
       detail: "not a core/v1 receipt event: expected map, got #{value_summary(other)}"
     }}
  end

  defp validate_non_empty_string(value, _field_name) when is_binary(value) and value != "" do
    {:ok, value}
  end

  defp validate_non_empty_string(other, field_name) do
    {:error,
     %{
       code: :bad_field,
       detail:
         "not a core/v1 receipt event: #{field_name} must be a non-empty string, got #{value_summary(other)}"
     }}
  end

  defp validate_non_neg_int(value, _field_name) when is_integer(value) and value >= 0 do
    {:ok, value}
  end

  defp validate_non_neg_int(other, field_name) do
    {:error,
     %{
       code: :bad_field,
       detail:
         "not a core/v1 receipt event: #{field_name} must be a non-negative integer, got #{value_summary(other)}"
     }}
  end

  # Receipt object refs arrive from the real engine as `%{"id" => ..., "obj_type" => ...}`
  # maps (the serialized `ObjectRef`); qualifiers are nullable.
  defp receipt_object_refs(nil), do: {:ok, []}

  defp receipt_object_refs(objects) when is_list(objects) do
    Enum.reduce_while(objects, {:ok, []}, fn ref, {:ok, acc} ->
      case parse_object_ref(ref) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, _} = refusal -> {:halt, refusal}
      end
    end)
    |> case do
      {:ok, refs} -> {:ok, Enum.reverse(refs)}
      refusal -> refusal
    end
  end

  defp receipt_object_refs(other) do
    {:error,
     %{code: :bad_field, detail: "event objects must be a list, got #{value_summary(other)}"}}
  end

  defp parse_object_ref(%{"id" => id, "obj_type" => type} = ref)
       when is_binary(id) and id != "" and is_binary(type) and type != "" do
    case Map.fetch(ref, "qualifier") do
      {:ok, nil} ->
        {:ok, {id, type, nil}}

      {:ok, qualifier} when is_binary(qualifier) and qualifier != "" ->
        {:ok, {id, type, qualifier}}

      :error ->
        {:ok, {id, type, nil}}

      {:ok, invalid} ->
        {:error,
         %{
           code: :bad_field,
           detail: "invalid OCEL object ref qualifier: got #{value_summary(invalid)}"
         }}
    end
  end

  defp parse_object_ref(ref) when is_binary(ref) do
    case String.split(ref, ":", parts: 3) do
      [id, type] when id != "" and type != "" ->
        {:ok, {id, type, nil}}

      [id, type, qualifier] when id != "" and type != "" and qualifier != "" ->
        {:ok, {id, type, qualifier}}

      _ ->
        {:error,
         %{
           code: :bad_field,
           detail: "invalid OCEL object ref: expected id:type[:qualifier] (#{byte_size(ref)}B)"
         }}
    end
  end

  defp parse_object_ref(ref) do
    {:error, %{code: :bad_field, detail: "invalid OCEL object ref: got #{value_summary(ref)}"}}
  end

  # A relationship target that is qualified differently per event still names
  # one object line, so qualifiers do not participate in object identity.
  @doc """
  Encodes a stream of OCEL v2 lines to ndjson (one compact JSON object per
  line, `\n`-terminated).

  Lines are sorted with events before objects, by id, so the same stream
  always encodes to the same bytes.
  """
  @spec encode_ndjson([map()]) :: {:ok, String.t()} | refusal()
  def encode_ndjson(lines) when is_list(lines) do
    lines
    |> Enum.sort_by(&line_sort_key/1)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case Jason.encode(line) do
        {:ok, encoded} ->
          {:cont, {:ok, [encoded, "\n" | acc]}}

        {:error, _reason} ->
          {:halt, {:error, %{code: :bad_field, detail: "line does not JSON-encode"}}}
      end
    end)
    |> case do
      {:ok, iodata} ->
        case IO.iodata_to_binary(iodata) do
          "" -> {:ok, ""}
          ndjson -> {:ok, ndjson}
        end

      refusal ->
        refusal
    end
  end

  def encode_ndjson(_other),
    do: {:error, %{code: :bad_field, detail: "ndjson payload must be a list of lines"}}

  # Line sort key: events before objects, then by id.
  defp line_sort_key(%{"event_id" => id}) when is_binary(id), do: {0, id}
  defp line_sort_key(%{"object_id" => id}) when is_binary(id), do: {1, id}
  defp line_sort_key(_other), do: {2, ""}

  @doc """
  Decodes ndjson (one JSON object per line) into a list of line maps.

  Blank lines are skipped. Every line must decode as a JSON object;
  anything else is a typed refusal, never a crash.
  """
  @spec decode_ndjson(binary()) :: {:ok, [map()]} | refusal()
  def decode_ndjson(ndjson) when is_binary(ndjson) do
    ndjson
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, %{} = line_map} ->
          {:cont, {:ok, [line_map | acc]}}

        {:ok, _other} ->
          {:halt,
           {:error,
            %{
              code: :bad_field,
              detail: "ndjson line is not a JSON object (#{byte_size(line)}B)"
            }}}

        {:error, _reason} ->
          {:halt,
           {:error,
            %{
              code: :bad_json,
              detail: "ndjson line does not parse (#{byte_size(line)}B)"
            }}}
      end
    end)
    |> case do
      {:ok, lines} -> {:ok, Enum.reverse(lines)}
      refusal -> refusal
    end
  end

  def decode_ndjson(_other),
    do: {:error, %{code: :bad_field, detail: "ndjson payload must be a binary"}}

  @doc """
  Validates a decoded OCEL v2 stream: every line is a well-formed event or
  object line, every relationship names a declared object, and every object
  type is inside the configured vocabulary (default: `object_types/0`).
  """
  @spec validate([map()], keyword()) :: :ok | refusal()
  def validate(lines, opts \\ []) when is_list(lines) do
    with {:ok, vocabulary} <- resolve_vocabulary(opts),
         {:ok, declared} <- collect_declared_objects(lines) do
      validate_lines(lines, declared, vocabulary)
    end
  end

  defp resolve_vocabulary(opts) do
    case Keyword.fetch(opts, :object_types) do
      :error ->
        {:ok, @object_types}

      {:ok, vocabulary} ->
        if is_list(vocabulary) and Enum.all?(vocabulary, &(is_binary(&1) and &1 != "")) do
          {:ok, vocabulary}
        else
          {:error,
           %{
             code: :bad_field,
             detail:
               "object_types must be a list of non-empty strings, got #{value_summary(vocabulary)}"
           }}
        end
    end
  end

  defp collect_declared_objects(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn
      %{"event_id" => _}, acc ->
        {:cont, acc}

      %{"object_id" => oid} = line, {:ok, acc} when is_binary(oid) and oid != "" ->
        if Map.has_key?(acc, oid) do
          {:halt,
           {:error,
            %{code: :bad_field, detail: "duplicate object_id (#{byte_size(oid)}B)"}}}
        else
          {:cont, {:ok, Map.put(acc, oid, Map.get(line, "object_type"))}}
        end

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp validate_lines(lines, declared, vocabulary) do
    Enum.reduce_while(lines, {:ok, MapSet.new()}, fn
      %{"event_id" => _, "object_id" => _}, {:ok, _seen_events} ->
        {:halt,
         {:error,
          %{
            code: :bad_field,
            detail: "line cannot contain both event_id and object_id"
          }}}

      %{"event_id" => event_id} = line, {:ok, seen_events} ->
        if is_binary(event_id) and event_id != "" and MapSet.member?(seen_events, event_id) do
          {:halt, {:error, %{code: :bad_field, detail: "duplicate event_id"}}}
        else
          case validate_event(line, declared, vocabulary) do
            :ok -> {:cont, {:ok, MapSet.put(seen_events, event_id)}}
            refusal -> {:halt, refusal}
          end
        end

      %{"object_id" => _} = line, {:ok, seen_events} ->
        case validate_object(line, vocabulary) do
          :ok -> {:cont, {:ok, seen_events}}
          refusal -> {:halt, refusal}
        end

      other, {:ok, _seen_events} ->
        {:halt,
         {:error,
          %{
            code: :missing_field,
            detail:
              "line is neither an OCEL event line nor an object line, got #{value_summary(other)}"
          }}}
    end)
    |> case do
      {:ok, _seen_events} -> :ok
      {:error, _} = refusal -> refusal
    end
  end

  defp validate_event(line, declared, vocabulary) do
    with :ok <- string_field(line, "event_id"),
         :ok <- string_field(line, "event_type"),
         :ok <- time_field(line, "event_time"),
         :ok <- attributes_field(line),
         :ok <- relationships_field(line, declared, vocabulary) do
      :ok
    end
  end

  defp validate_object(line, vocabulary) do
    with :ok <- string_field(line, "object_id"),
         :ok <- object_type_field(line, vocabulary),
         :ok <- timed_attribute_rows_field(line) do
      :ok
    end
  end

  defp string_field(line, key) do
    case Map.get(line, key) do
      value when is_binary(value) and value != "" ->
        :ok

      value ->
        {:error,
         %{
           code: :missing_field,
           detail: "#{key} must be a non-empty string, got #{value_summary(value)}"
         }}
    end
  end

  defp object_type_field(line, vocabulary) do
    case Map.get(line, "object_type") do
      value when is_binary(value) and value != "" ->
        if value in vocabulary do
          :ok
        else
          {:error,
           %{
             code: :unknown_object_type,
             detail:
               "object_type (#{byte_size(value)}B) is outside the OCEL vocabulary (size=#{length(vocabulary)})"
           }}
        end

      value ->
        {:error,
         %{
           code: :missing_field,
           detail: "object_type must be a non-empty string, got #{value_summary(value)}"
         }}
    end
  end

  defp time_field(line, key) do
    case Map.get(line, key) do
      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, _dt, _offset} ->
            :ok

          {:error, _reason} ->
            {:error, %{code: :bad_field, detail: "#{key} is not valid ISO 8601"}}
        end

      value ->
        {:error,
         %{
           code: :bad_field,
           detail: "#{key} must be an ISO 8601 string, got #{value_summary(value)}"
         }}
    end
  end

  defp attributes_field(line) do
    case Map.get(line, "attributes") do
      value when is_map(value) ->
        if Enum.all?(Map.keys(value), &is_binary/1) do
          :ok
        else
          {:error, %{code: :bad_field, detail: "attributes keys must be strings"}}
        end

      value ->
        {:error,
         %{
           code: :bad_field,
           detail: "attributes must be a string-keyed map, got #{value_summary(value)}"
         }}
    end
  end

  defp relationships_field(line, declared, vocabulary) do
    case Map.get(line, "relationships") do
      relationships when is_list(relationships) ->
        Enum.reduce_while(relationships, :ok, fn relationship, :ok ->
          with {:ok, q, oid, otype} <- extract_relationship_fields(relationship),
               {:valid_types, true} <-
                 {:valid_types,
                  is_binary(q) and q != "" and is_binary(oid) and oid != "" and
                    otype in vocabulary},
               {:declared, true} <-
                 {:declared, Map.has_key?(declared, oid) and Map.get(declared, oid) == otype} do
            {:cont, :ok}
          else
            {:error, :bad_shape} ->
              relationship_halt(relationship, declared, vocabulary)

            {:valid_types, false} ->
              relationship_halt(relationship, declared, vocabulary)

            {:declared, false} ->
              relationship_halt(relationship, declared, vocabulary)
          end
        end)

      value ->
        {:error,
         %{code: :bad_field, detail: "relationships must be a list, got #{value_summary(value)}"}}
    end
  end

  defp extract_relationship_fields(%{
         "qualifier" => q,
         "object_id" => oid,
         "object_type" => otype
       }),
       do: {:ok, q, oid, otype}

  defp extract_relationship_fields(_other), do: {:error, :bad_shape}

  defp relationship_halt(relationship, declared, vocabulary) do
    {:halt,
     {:error,
      %{
        code: relationship_refusal_code(relationship, declared, vocabulary),
        detail:
          "relationship is not a well-formed {qualifier, object_id, object_type} naming a " <>
            "declared object of the stream (#{value_summary(relationship)})"
      }}}
  end

  # The typed code for a refused relationship, in precedence order: malformed
  # shape (:bad_field), object type outside the vocabulary
  # (:unknown_object_type), or a well-formed relationship naming an object the
  # stream never declares (:undeclared_object).
  defp relationship_refusal_code(relationship, declared, vocabulary) do
    case relationship do
      %{"object_id" => oid, "object_type" => otype}
      when is_binary(oid) and oid != "" and is_binary(otype) ->
        cond do
          otype not in vocabulary -> :unknown_object_type
          not Map.has_key?(declared, oid) -> :undeclared_object
          true -> :bad_field
        end

      _ ->
        :bad_field
    end
  end

  defp timed_attribute_rows_field(line) do
    case Map.get(line, "attributes") do
      rows when is_list(rows) ->
        if Enum.all?(rows, fn
             %{"name" => n, "time" => t, "value" => _v} ->
               is_binary(n) and n != "" and is_binary(t) and
                 match?({:ok, _, _}, DateTime.from_iso8601(t))

             _ ->
               false
           end) do
          :ok
        else
          {:error,
           %{code: :bad_field, detail: "object attributes must be {name, time, value} rows"}}
        end

      value ->
        {:error,
         %{
           code: :bad_field,
           detail: "object attributes must be a list of timed rows, got #{value_summary(value)}"
         }}
    end
  end

  defp value_summary(v) when is_binary(v), do: "binary(#{byte_size(v)}B)"
  defp value_summary(v) when is_list(v), do: "list(len=#{length(v)})"
  defp value_summary(v) when is_map(v), do: "map(size=#{map_size(v)})"
  defp value_summary(v) when is_integer(v), do: "integer"
  defp value_summary(v) when is_float(v), do: "float"
  defp value_summary(nil), do: "nil"
  defp value_summary(v) when is_boolean(v), do: "boolean"
  defp value_summary(v) when is_atom(v), do: "atom"
  defp value_summary(v) when is_tuple(v), do: "tuple(size=#{tuple_size(v)})"
  defp value_summary(_v), do: "term"

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
