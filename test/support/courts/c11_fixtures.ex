# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C11 do
  @moduledoc """
  Data vectors for court C11 (Chicago verification library harvest).

  Pure data builders only: an OCEL 2.0 base document and its single-defect
  corruptions, source snippets for the zero-mock AST scan, and the on-disk
  `mix.lock` / `Cargo.toml` bytes for the composition lock.
  """

  @rev_a String.duplicate("a", 40)
  @rev_b String.duplicate("b", 40)

  @doc "Minimal hand-checked OCEL 2.0 document that validates with zero errors."
  def ocel_base_doc do
    %{
      "objectTypes" => [
        %{"name" => "order", "attributes" => [%{"name" => "price", "type" => "float"}]},
        %{"name" => "item", "attributes" => [%{"name" => "fragile", "type" => "boolean"}]}
      ],
      "eventTypes" => [
        %{"name" => "place", "attributes" => [%{"name" => "seq", "type" => "integer"}]},
        %{
          "name" => "ship",
          "attributes" => [
            %{"name" => "carrier", "type" => "string"},
            %{"name" => "eta", "type" => "time"}
          ]
        }
      ],
      "objects" => [
        %{
          "id" => "o1",
          "type" => "order",
          "attributes" => [%{"name" => "price", "time" => "1970-01-01T00:00:00Z", "value" => 9.5}],
          "relationships" => [%{"objectId" => "i1", "qualifier" => "contains"}]
        },
        %{
          "id" => "i1",
          "type" => "item",
          "attributes" => [
            %{"name" => "fragile", "time" => "2026-09-16T09:00:00+02:00", "value" => true}
          ]
        }
      ],
      "events" => [
        %{
          "id" => "e1",
          "type" => "place",
          "time" => "2026-09-16T09:00:00.123456Z",
          "attributes" => [%{"name" => "seq", "value" => 1}],
          "relationships" => [
            %{"objectId" => "o1", "qualifier" => "order"},
            %{"objectId" => "i1", "qualifier" => "item"}
          ]
        },
        %{
          "id" => "e2",
          "type" => "ship",
          "time" => "2026-09-16T10:00:00Z",
          "attributes" => [
            %{"name" => "carrier", "value" => "dhl"},
            %{"name" => "eta", "value" => "2026-09-17T10:00:00Z"}
          ],
          "relationships" => [%{"objectId" => "o1", "qualifier" => "order"}]
        }
      ]
    }
  end

  @doc "`{code, path, corrupted_doc}` vectors, one defect each."
  def ocel_defects do
    doc = ocel_base_doc()

    [
      {"dangling_object_reference", "/events/0/relationships/0/objectId",
       put_in(
         doc,
         ["events", Access.at(0), "relationships", Access.at(0), "objectId"],
         "o-missing"
       )},
      {"dangling_object_reference", "/objects/0/relationships/0/objectId",
       put_in(
         doc,
         ["objects", Access.at(0), "relationships", Access.at(0), "objectId"],
         "o-missing"
       )},
      {"undeclared_attribute", "/events/0/attributes/1/name",
       update_in(
         doc,
         ["events", Access.at(0), "attributes"],
         &(&1 ++ [%{"name" => "x", "value" => "y"}])
       )},
      {"attribute_value_type_mismatch", "/events/0/attributes/0/value",
       put_in(doc, ["events", Access.at(0), "attributes", Access.at(0), "value"], "12x")},
      {"invalid_time", "/events/0/time",
       put_in(doc, ["events", Access.at(0), "time"], "2026-13-45T99:99:99Z")},
      {"duplicate_object_id", "/objects/2/id", update_in(doc, ["objects"], &(&1 ++ [hd(&1)]))},
      {"duplicate_event_id", "/events/1/id", put_in(doc, ["events", Access.at(1), "id"], "e1")},
      {"missing_top_level_key", "/objects", Map.delete(doc, "objects")},
      {"undeclared_event_type", "/events/0/type",
       put_in(doc, ["events", Access.at(0), "type"], "nope")},
      {"undeclared_object_type", "/objects/1/type",
       put_in(doc, ["objects", Access.at(1), "type"], "nope")},
      {"invalid_qualifier", "/events/0/relationships/0/qualifier",
       put_in(doc, ["events", Access.at(0), "relationships", Access.at(0), "qualifier"], 7)},
      {"invalid_attribute_type", "/eventTypes/0/attributes/0/type",
       put_in(doc, ["eventTypes", Access.at(0), "attributes", Access.at(0), "type"], "datetime")},
      {"duplicate_type_name", "/objectTypes/2/name",
       update_in(doc, ["objectTypes"], &(&1 ++ [%{"name" => "order", "attributes" => []}]))},
      {"duplicate_event_attribute", "/events/0/attributes/1/name",
       update_in(
         doc,
         ["events", Access.at(0), "attributes"],
         &(&1 ++ [%{"name" => "seq", "value" => 2}])
       )},
      {"empty_identifier", "/events/0/id", put_in(doc, ["events", Access.at(0), "id"], "")},
      {"missing_required_field", "/events/0/time",
       update_in(doc, ["events", Access.at(0)], &Map.delete(&1, "time"))},
      {"invalid_type", "/events", Map.put(doc, "events", %{})}
    ]
  end

  @doc "Extra error codes a defect legitimately cascades into."
  def ocel_cascades, do: %{"missing_top_level_key" => ["dangling_object_reference"]}

  @m "Mo" <> "x"
  @mox_use "use " <> @m
  @mk "me" <> "ck"
  @meck ":" <> @mk

  @doc "`{label, source, expected_call_strings}` vectors for the zero-mock AST scan."
  def mock_sources do
    [
      {"use directive", "defmodule A do\n  #{@mox_use}\nend\n", ["use #{@m}"]},
      {"remote call", "defmodule A do\n  def f, do: #{@m}.expect(M, :f, fn -> 1 end)\nend\n",
       ["#{@m}.expect/3"]},
      {"erlang meck call", "defmodule A do\n  def f, do: #{@meck}.new(M)\nend\n",
       [":#{@mk}.new/1"]},
      {"capture", "defmodule A do\n  def f, do: &#{@meck}.new/2\nend\n", ["&:#{@mk}.new/2"]},
      {"apply shape", "defmodule A do\n  def f, do: apply(#{@m}, :expect, [1])\nend\n",
       ["apply(#{@m}, :expect, ...)"]},
      {"defmock macro", "defmodule A do\n  defmock(ClockMock, for: Clock)\nend\n",
       ["defmock/2"]},
      {"patch shape", "defmodule A do\n  def f, do: patch(Clock, :now, 1)\nend\n", ["patch/3"]},
      {"comment string and phoenix patch are not violations",
       "defmodule A do\n  # use #{@m} here\n  @doc \"#{@m}.expect(1)\"\n  def f(conn), do: patch(conn, \"/path\")\nend\n",
       []}
    ]
  end

  def unparseable_source, do: "defmodule Broken do\n  def f(\n"

  @doc "mix.lock bytes with one hex entry for `ash`."
  def mix_lock_bytes do
    ~s(%{\n  "ash": {:hex, :ash, "3.4.0", "outer-checksum", [:mix], [], "hexpm", "inner-checksum"},\n})
  end

  @doc "Cargo.toml bytes carrying the two ferroplan git-rev pins."
  def cargo_bytes do
    "[dependencies]\n" <>
      ~s(ferroplan = { git = "https://example.invalid/f", rev = "#{@rev_a}" }\n) <>
      ~s(ferroplan-hddl = { git = "https://example.invalid/f", rev = "#{@rev_b}" }\n)
  end

  def rev_a, do: @rev_a
  def rev_b, do: @rev_b
end
