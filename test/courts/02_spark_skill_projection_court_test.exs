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

  # W-C2 lane L1-HOR-CARDS — RFC-HOR-0001 §5 card admission (sections 1-4):
  # AshA2A.Protocol.HumanOracleCard.validate/2 over the hor_oracle_cards.ttl
  # vocabulary. Every refusal law below carries a RED WITNESS through the same
  # public function as the positive admission leg.
  describe "RFC-HOR-0001 human-oracle card validation" do
    @now ~U[2027-06-01 00:00:00Z]

    # TTL span for the CPA profile: 2026-01-01T00:00:00Z .. 2028-01-01T00:00:00Z.
    @ttl_span_start 1_767_225_600
    @ttl_span_end 1_830_297_600

    defp valid_card do
      %{
        "agentDid" => "did:key:zCpaOracleHardwareKey01",
        "credentialStatus" => "ACTIVE_GOOD_STANDING",
        "spanStartUtcSec" => @ttl_span_start,
        "spanEndUtcSec" => @ttl_span_end,
        "coverageMinorUnits" => 500_000_000,
        "platformFeeSplitBps" => 0,
        "feeStructure" => "FlatDirectRetainer",
        "custodyBalanceMinorUnits" => 0,
        "envelopeByteLength" => 768,
        "zeroVaultDisclosure" => true,
        "digestAlg" => "SHA-512",
        "signatureAlg" => "ML-DSA-87"
      }
    end

    defp admit?(card), do: match?({:ok, _}, AshA2A.Protocol.HumanOracleCard.validate(card, now: @now))

    test "admits a valid card whose credential interval covers the injected :now" do
      assert {:ok, admitted} = AshA2A.Protocol.HumanOracleCard.validate(valid_card(), now: @now)
      assert admitted["agentDid"] == "did:key:zCpaOracleHardwareKey01"
    end

    test "admits a card presented under the snake_case alias vocabulary" do
      aliased =
        valid_card()
        |> Map.drop(["custodyBalanceMinorUnits", "digestAlg", "signatureAlg"])
        |> Map.merge(%{
          "custody_balance_minor_units" => 0,
          "digest_alg" => "SHA-512",
          "signature_alg" => "ML-DSA-87"
        })

      assert {:ok, _} = AshA2A.Protocol.HumanOracleCard.validate(aliased, now: @now)
    end

    test "RED WITNESS: expired licensure (span end before :now) refuses HOR-E002" do
      expired = %{valid_card() | "spanEndUtcSec" => 1_767_225_599}

      assert {:error, {:hor_e002, %{field: "spanEndUtcSec", reason: :expired_credential}}} =
               AshA2A.Protocol.HumanOracleCard.validate(expired, now: @now)
    end

    test "RED WITNESS: not-yet-valid interval (start after :now) refuses HOR-E002" do
      future = %{valid_card() | "spanStartUtcSec" => @ttl_span_end}

      assert {:error, {:hor_e002, %{field: "spanStartUtcSec", reason: :credential_interval_not_covering_now}}} =
               AshA2A.Protocol.HumanOracleCard.validate(future, now: @now)
    end

    test "RED WITNESS: unknown credential status refuses HOR-E002" do
      suspended = %{valid_card() | "credentialStatus" => "SUSPENDED"}

      assert {:error, {:hor_e002, %{field: "credentialStatus", reason: :credential_status_not_active}}} =
               AshA2A.Protocol.HumanOracleCard.validate(suspended, now: @now)
    end

    test "RED WITNESS: non-did: signer refuses HOR-E002" do
      no_did = %{valid_card() | "agentDid" => "https://oracle.example.com"}

      assert {:error, {:hor_e002, %{field: "agentDid", reason: :invalid_agent_did}}} =
               AshA2A.Protocol.HumanOracleCard.validate(no_did, now: @now)
    end

    test "RED WITNESS: platformFeeSplitBps = 500 refuses HOR-E003" do
      split = %{valid_card() | "platformFeeSplitBps" => 500}

      assert {:error, {:hor_e003, %{field: "platformFeeSplitBps", reason: :rule54_or_custody_breach, value: 500}}} =
               AshA2A.Protocol.HumanOracleCard.validate(split, now: @now)
    end

    test "RED WITNESS: custody_balance_minor_units = 100 refuses HOR-E003 (via the snake_case alias key)" do
      escrowed =
        valid_card()
        |> Map.drop(["custodyBalanceMinorUnits"])
        |> Map.put("custody_balance_minor_units", 100)

      assert {:error, {:hor_e003, %{field: "custodyBalanceMinorUnits", reason: :rule54_or_custody_breach, value: 100}}} =
               AshA2A.Protocol.HumanOracleCard.validate(escrowed, now: @now)
    end

    test "RED WITNESS: non-flat fee structure refuses HOR-E003" do
      marketplace = %{valid_card() | "feeStructure" => "PlatformPercentCut"}

      assert {:error, {:hor_e003, %{field: "feeStructure", reason: :rule54_or_custody_breach, value: "PlatformPercentCut"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(marketplace, now: @now)
    end

    test "RED WITNESS: envelopeByteLength != 768 refuses pccf_len_not_768" do
      short = %{valid_card() | "envelopeByteLength" => 512}

      assert {:error, {:pccf_len_not_768, %{field: "envelopeByteLength"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(short, now: @now)
    end

    test "RED WITNESS: envelope overflow past 768 refuses pccf_len_vault_spill" do
      spilled = %{valid_card() | "envelopeByteLength" => 1024}

      assert {:error, {:pccf_len_vault_spill, %{field: "envelopeByteLength"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(spilled, now: @now)
    end

    test "RED WITNESS: zeroVaultDisclosure = false refuses pccf_len_vault_spill" do
      vault = %{valid_card() | "zeroVaultDisclosure" => false}

      assert {:error,
              {:pccf_len_vault_spill,
               %{reason: :pccfv2_envelope_or_vault_violation, value: nil, field: "zeroVaultDisclosure"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(vault, now: @now)
    end

    test "RED WITNESS: non-integer (float) coverage refuses BCR-E012 before the field's own law" do
      float_coverage = %{valid_card() | "coverageMinorUnits" => 500_000_000.0}

      assert {:error, {:bcr_e012, %{field: "coverageMinorUnits", reason: :exact_integer_required, value: 5.0e8}}} =
               AshA2A.Protocol.HumanOracleCard.validate(float_coverage, now: @now)
    end

    test "RED WITNESS: float envelopeByteLength refuses BCR-E012 ahead of the 768-byte law" do
      float_env = %{valid_card() | "envelopeByteLength" => 768.0}

      assert {:error, {:bcr_e012, %{field: "envelopeByteLength", reason: :exact_integer_required, value: 768.0}}} =
               AshA2A.Protocol.HumanOracleCard.validate(float_env, now: @now)
    end

    test "RED WITNESS: digest_alg downgrade via alias key refuses HOR-E002" do
      downgraded =
        valid_card()
        |> Map.drop(["digestAlg"])
        |> Map.put("digest_alg", "SHA-256")

      assert {:error, {:hor_e002, %{field: "digestAlg", reason: :algorithm_downgrade, value: "SHA-256"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(downgraded, now: @now)
    end

    test "RED WITNESS: signature_alg downgrade refuses HOR-E002" do
      downgraded = %{valid_card() | "signatureAlg" => "ECDSA-P256"}

      assert {:error, {:hor_e002, %{field: "signatureAlg", reason: :algorithm_downgrade, value: "ECDSA-P256"}}} =
               AshA2A.Protocol.HumanOracleCard.validate(downgraded, now: @now)
    end

    test "RED WITNESS: unknown card key refuses closed-world admission with HOR-E001" do
      smuggled = Map.put(valid_card(), "marketplaceCutBps", 25)

      assert {:error, {:hor_e001, %{field: "marketplaceCutBps", reason: :unknown_card_key}}} =
               AshA2A.Protocol.HumanOracleCard.validate(smuggled, now: @now)
    end

    test "RED WITNESS: missing injected :now refuses HOR-E001 (the module never reads a wall clock)" do
      assert {:error, {:hor_e001, %{reason: :missing_injected_now}}} =
               AshA2A.Protocol.HumanOracleCard.validate(valid_card())
    end

    test "RED WITNESS: non-map card input refuses HOR-E001" do
      assert {:error, {:hor_e001, %{reason: :invalid_input}}} =
               AshA2A.Protocol.HumanOracleCard.validate("did:key:zNotAMap", now: @now)
    end

    test "negative control: the valid base card admits, so every red leg above flipped exactly one field" do
      assert admit?(valid_card())
    end
  end
end
