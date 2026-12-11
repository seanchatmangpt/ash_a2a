# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C09 do
  @moduledoc """
  Court C09 data builders. Pure data over the real `AshA2A.Evidence.Ocel2`
  builders; no processes, no stand-in collaborators.
  """

  alias AshA2A.Evidence.Ocel2

  @time ~U[2026-01-02 03:04:05Z]

  @doc "Fixed timestamp so projections are byte-reproducible."
  def time, do: @time

  @doc "A core/v1-shaped receipt carrying all four FR-06.3 object types."
  def receipt do
    %{
      "format_version" => "core/v1",
      "chain_hash" => "c09-chain",
      "events" => [
        %{
          "id" => "ev-1",
          "seq" => 0,
          "event_type" => "start",
          "payload_commitment" => "aa11",
          "objects" => [
            "wo-1:WorkOrder:subject",
            "ag-1:Agent:actor",
            %{"id" => "pk-1", "obj_type" => "EvidencePackage", "qualifier" => "sealed"},
            %{"id" => "rs-1", "obj_type" => "Resource"}
          ]
        },
        %{
          "id" => "ev-2",
          "seq" => 1,
          "event_type" => "finish",
          "payload_commitment" => "bb22",
          "objects" => ["wo-1:WorkOrder"]
        }
      ]
    }
  end

  @doc "A valid, closed OCEL v2 stream (event and object lines)."
  def stream do
    {:ok, lines} = Ocel2.from_receipt(receipt(), time: @time)
    lines
  end

  @doc "The stream after a JSON round-trip (string keys everywhere, as on the wire)."
  def wire_stream do
    {:ok, ndjson} = Ocel2.encode_ndjson(stream())
    {:ok, lines} = Ocel2.decode_ndjson(ndjson)
    lines
  end

  @doc "Applies `fun` to every event line, leaving object lines untouched."
  def map_events(lines, fun) do
    Enum.map(lines, fn
      %{"event_id" => _} = line -> fun.(line)
      other -> other
    end)
  end

  @doc "Applies `fun` to every object line, leaving event lines untouched."
  def map_objects(lines, fun) do
    Enum.map(lines, fn
      %{"object_id" => _} = line -> fun.(line)
      other -> other
    end)
  end

  @doc "Drops the object line declaring `object_id`."
  def drop_object(lines, object_id) do
    Enum.reject(lines, &(&1["object_id"] == object_id))
  end
end
