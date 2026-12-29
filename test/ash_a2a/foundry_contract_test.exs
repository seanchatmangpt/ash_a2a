# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FoundryContractTest do
  use ExUnit.Case, async: true

  alias AshA2A.Foundry.AgentCard, as: FoundryAgentCard
  alias AshA2A.Foundry.McpManifest
  alias AshA2A.Foundry.QuarantineContract
  alias AshA2A.Protocol.Version
  alias AshA2A.Wire.Jcs

  @one_mib 1_048_576
  @json_schema_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @handle_refusal_codes [:"0xE840", :"0xE841", :"0xE842", :"0xE843", :"0xE844"]

  describe "AshA2A.Foundry.AgentCard" do
    test "positive control: valid card, all 6 skills, protocolVersion 1.0, and no stateTransitionHistory" do
      card = FoundryAgentCard.build_card()

      assert :ok == FoundryAgentCard.validate_card(card)
      assert length(card["skills"]) == 6

      for iface <- card["supportedInterfaces"] do
        assert iface["protocolVersion"] == Version.protocol_version()
        assert iface["protocolVersion"] == "1.0"
      end

      capabilities = Map.get(card, "capabilities", %{})
      refute Map.has_key?(capabilities, "stateTransitionHistory")
      refute Map.has_key?(card, "stateTransitionHistory")

      bad_card = put_in(card, ["capabilities", "stateTransitionHistory"], true)
      assert {:error, {:forbidden_capability, "stateTransitionHistory"}} =
               FoundryAgentCard.validate_card(bad_card)
    end

    test "RFC 8785 (JCS) canonicalization is deterministic across key insertion orders" do
      card_a = FoundryAgentCard.build_card()
      card_b = card_a |> Enum.reverse() |> Map.new()

      assert {:ok, jcs_a} = Jcs.encode(card_a)
      assert {:ok, jcs_b} = Jcs.encode(card_b)
      assert jcs_a == jcs_b
      assert {:ok, ^jcs_a} = FoundryAgentCard.canonical_json(card_a)
      assert {:ok, ^jcs_a} = FoundryAgentCard.canonical_json(card_b)
    end

    test "0x0014 accepts ML-DSA-87 and RED WITNESS rejects RSA/EdDSA (0xE401/0xE820) and 0x0015 mix (0xE824)" do
      card = FoundryAgentCard.build_card()

      valid_protected =
        %{"alg" => "ML-DSA-87", "kid" => "foundry-mldsa87-2026", "typ" => "JOSE", "profile" => "0x0014"}
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      assert {:ok, %{profile: 0x0014, alg: "ML-DSA-87", kids: ["foundry-mldsa87-2026"]}} =
               FoundryAgentCard.verify_signature_profile(
                 %{"protected" => valid_protected, "signature" => Base.url_encode64(<<"sig">>, padding: false)},
                 0x0014
               )

      for forbidden_alg <- ["RSA-2048", "RS256", "EdDSA", "Ed25519"] do
        assert {:error, err} = FoundryAgentCard.sign_card_jws(card, "dummy-key", alg: forbidden_alg)
        assert err.code in [0xE401, 0xE820]
      end

      assert {:error, mix_err} =
               FoundryAgentCard.sign_card_jws(card, "dummy-key", profile: [0x0014, 0x0015], alg: "ML-DSA-87")

      assert mix_err.code == 0xE824
    end
  end

  describe "AshA2A.Foundry.McpManifest" do
    test "positive control: discover_result/0 advertises 2026-07-28 and all 4 tools use 2020-12 schemas" do
      discover = McpManifest.discover_result()

      assert is_map(discover)
      assert "2026-07-28" in discover.supportedVersions
      assert discover.resultType == "complete"

      tools = McpManifest.tools()
      assert length(tools) == 4

      for tool <- tools do
        schema = Map.get(tool, :inputSchema) || Map.get(tool, "inputSchema")
        assert is_map(schema)
        assert schema["$schema"] == @json_schema_2020_12
      end
    end

    test "RED WITNESS: stateless _meta rejects ambient session state and missing clientCapabilities" do
      valid_meta = %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientInfo" => %{"name" => "foundry-client", "version" => "1.0.0"},
        "io.modelcontextprotocol/clientCapabilities" => %{}
      }

      valid_req = %{
        "jsonrpc" => "2.0",
        "method" => "tools/call",
        "id" => 1,
        "params" => %{"_meta" => valid_meta}
      }

      assert {:ok, %{protocol_version: "2026-07-28"}} = McpManifest.validate_stateless_request(valid_req)

      for bad_key <- ["session_id", "session_state", "session", "ambient_session"] do
        bad_req = put_in(valid_req, ["params", "_meta", bad_key], "sess-123")
        assert {:error, _reason} = McpManifest.validate_stateless_request(bad_req)
      end

      missing_caps_req = update_in(valid_req, ["params", "_meta"], &Map.delete(&1, "io.modelcontextprotocol/clientCapabilities"))
      assert {:error, _reason} = McpManifest.validate_stateless_request(missing_caps_req)
    end

    test "MRTR halts on input_required vs resolves cleanly to task" do
      request = %{id: "mrtr-1", method: "tools/call", missing_facts: ["repo_url"]}

      assert %{resultType: "input_required", inputRequests: [%{id: "repo_url"}]} =
               McpManifest.evaluate_mrtr(request, %{})

      assert %{resultType: "task", status: "ready", resolvedInputs: %{"repo_url" => "urn:uuid:12345678-1234-1234-1234-123456789abc"}} =
               McpManifest.evaluate_mrtr(request, %{"repo_url" => "urn:uuid:12345678-1234-1234-1234-123456789abc"})
    end
  end

  describe "AshA2A.Foundry.QuarantineContract" do
    test ":G_QUARANTINE isolation refuses ash_graphlaw reads from :G_QUARANTINE and foreign graphs (0xE409)" do
      assert :ok == QuarantineContract.check_graph_isolation(:ash_graphlaw, :G_TBOX)
      assert {:error, :"0xE409"} = QuarantineContract.check_graph_isolation(:ash_graphlaw, :G_QUARANTINE)

      for foreign_graph <- [:G_VAULT, :G_CANONICAL, :G_PUBLIC] do
        assert {:error, :"0xE409"} = QuarantineContract.check_graph_isolation(:ash_graphlaw, foreign_graph)
      end
    end

    test "handle and path guards accept clean inputs and RED WITNESS refuses ../ and newline bypasses (0xE840..0xE844)" do
      assert {:ok, _} = QuarantineContract.validate_handle("urn:uuid:12345678-1234-1234-1234-123456789abc")

      for bad_handle <- ["../etc/passwd", "urn:uuid:12345678-1234-1234-1234-123456789abc\nInjected: 1"] do
        assert {:error, code} = QuarantineContract.validate_handle(bad_handle)
        assert code in @handle_refusal_codes
      end

      root = Path.join(System.tmp_dir!(), "foundry_path_test_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      assert {:ok, _} = QuarantineContract.validate_path(root, "foundry/artifact-01.json")

      for bad_path <- ["../etc/passwd", "dir/../secret"] do
        assert {:error, code} = QuarantineContract.validate_path(root, bad_path)
        assert code in @handle_refusal_codes
      end
    end

    test "payload guard enforces 1 MiB ceiling and rejects bool-as-int (0xE210)" do
      chunk_ok = :binary.copy(<<0>>, @one_mib)
      chunk_too_big = :binary.copy(<<0>>, @one_mib + 1)

      assert {:ok, _} = QuarantineContract.validate_chunk_and_int(chunk_ok, 1)
      assert {:error, :"0xE210"} = QuarantineContract.validate_chunk_and_int(chunk_too_big, 1)
      assert {:error, :"0xE210"} = QuarantineContract.validate_chunk_and_int(<<1, 2, 3>>, true)
    end

    test "URI guard refuses https:// URIs (0xE102) while permitting ni:///sha-512; digests" do
      digest = "ni:///sha-512;" <> Base.url_encode64(:crypto.hash(:sha512, "foundry"), padding: false)
      assert {:ok, ^digest} = QuarantineContract.validate_instance_uri(digest)
      assert {:error, :"0xE102"} = QuarantineContract.validate_instance_uri("https://example.org/payload.json")
    end

    test "decidability fence admits bounded decidable queries and refuses undecidable constructs (0xE301)" do
      assert :ok == QuarantineContract.check_decidability(%{bounded: true, recursion_depth: 0})
      assert {:error, :"0xE301"} = QuarantineContract.check_decidability(%{unbounded: true})
      assert {:error, :"0xE301"} = QuarantineContract.check_decidability("SELECT * FROM users")
    end

    test "error boundary distinguishes JSON-RPC -32602 invalid params from domain refusal isError: true" do
      assert -32_602 == QuarantineContract.classify_error(:invalid_params)
      assert %{isError: true, code: "0xE409"} = QuarantineContract.classify_error(:"0xE409")
    end

    test "Wave 0..5 mapping covers all 6 waves deterministically" do
      mapping = QuarantineContract.projection_waves()
      assert mapping.pccf_v2_bytes == 768
      assert mapping.ga_eligible == false
      assert mapping.pushed == false
      assert Enum.map(mapping.waves, & &1.wave) == [0, 1, 2, 3, 4, 5]
    end
  end
end
