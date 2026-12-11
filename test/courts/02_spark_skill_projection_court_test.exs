defmodule AshA2A.Courts.SparkSkillProjectionCourtTest do
  use ExUnit.Case, async: false

  alias AshA2A.Courts.Fixtures.SparkNotes, as: Notes
  alias AshA2A.Protocol.{AgentCard, CardSigning, JSON}

  @url "http://127.0.0.1:4999"

  defp card, do: AshA2A.Info.agent_card(Notes, url: @url, name: "notes-agent", version: "1.2.3")

  defp flip_first_byte(<<b, rest::binary>>), do: <<Bitwise.bxor(b, 1), rest::binary>>

  describe "Spark DSL -> A2A skill projection" do
    test "declared actions project to skills on a real AgentCard" do
      %AgentCard{skills: skills} = card()
      ids = Enum.map(skills, & &1.id)

      assert "#{inspect(Notes)}.read" in ids
      assert "#{inspect(Notes)}.create" in ids

      for skill <- skills do
        assert is_binary(skill.name) and skill.name != ""
        assert is_binary(skill.description)
        assert is_list(skill.tags)
      end
    end

    test "wire projection carries the A2A v1 required fields" do
      wire = card() |> JSON.encode_agent_card(url: @url) |> Jason.encode!() |> Jason.decode!()

      for key <-
            ~w(name description version skills capabilities defaultInputModes defaultOutputModes supportedInterfaces) do
        assert Map.has_key?(wire, key), "missing required member #{key}"
      end

      assert wire["name"] == "notes-agent"
      assert wire["version"] == "1.2.3"
      assert [_ | _] = wire["supportedInterfaces"]
      assert Enum.all?(wire["supportedInterfaces"], &is_binary(&1["url"]))
      assert length(wire["skills"]) >= 2
      assert Enum.all?(wire["skills"], &(is_binary(&1["id"]) and is_binary(&1["name"])))
    end
  end

  describe "card signing round trip" do
    test "sign then verify returns :ok, including after a wire codec round trip" do
      key = :crypto.strong_rand_bytes(32)
      signed = CardSigning.sign(card(), key, kid: "court-key")

      assert [%{"protected" => _, "signature" => _}] = signed.signatures
      assert CardSigning.verify(signed, key) == :ok

      wire = signed |> JSON.encode_agent_card(url: @url) |> Jason.encode!() |> Jason.decode!()
      assert {:ok, decoded} = JSON.decode_agent_card(wire)
      assert CardSigning.verify(decoded, key, url: @url) == :ok
    end

    test "RED WITNESS: one changed byte in the card is refused" do
      key = :crypto.strong_rand_bytes(32)
      signed = CardSigning.sign(card(), key)

      tampered = %{signed | description: flip_first_byte(signed.description)}
      refute tampered.description == signed.description

      assert {:error, {:digest_mismatch, %{index: 0}}} = CardSigning.verify(tampered, key)
    end

    test "RED WITNESS: a changed byte in a projected skill is refused" do
      key = :crypto.strong_rand_bytes(32)
      signed = CardSigning.sign(card(), key)

      [first | rest] = signed.skills
      mutated = %{first | name: flip_first_byte(first.name)}
      tampered = %{signed | skills: [mutated | rest]}

      assert {:error, {:digest_mismatch, %{index: 0}}} = CardSigning.verify(tampered, key)
    end

    test "RED WITNESS: wrong key is refused as bad_signature" do
      signed = CardSigning.sign(card(), :crypto.strong_rand_bytes(32))

      assert {:error, {:bad_signature, %{index: 0}}} =
               CardSigning.verify(signed, :crypto.strong_rand_bytes(32))
    end

    test "RED WITNESS: an unsigned card is refused, not vacuously admitted" do
      assert {:error, {:malformed, :no_signatures}} =
               CardSigning.verify(card(), :crypto.strong_rand_bytes(32))
    end
  end
end
