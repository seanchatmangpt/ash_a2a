defmodule AshA2AProtocolTotal11Test do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{ClientArtifacts, FetchPolicy, ID}

  doctest AshA2A.Protocol.ID

  describe "ClientArtifacts.decode_updates/1 totality (D4)" do
    test "non-map element returns typed error" do
      assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates(["not-a-map"])
    end

    test "non-list returns typed error" do
      assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates("nope")
      assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates(%{})
      assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates(nil)
    end

    test "map without artifact returns typed error; empty list is ok" do
      assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates([%{}])
      assert {:ok, []} = ClientArtifacts.decode_updates([])
    end
  end

  describe "FetchPolicy.policy/1 config shapes (D6)" do
    setup do
      prev = Application.get_env(:ash_a2a, :fetch_policy)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:ash_a2a, :fetch_policy),
          else: Application.put_env(:ash_a2a, :fetch_policy, prev)
      end)
    end

    test "empty map config yields defaults" do
      Application.put_env(:ash_a2a, :fetch_policy, %{})
      pol = FetchPolicy.policy(:card_cache)
      assert pol[:require_https] == true
      assert pol[:block_private_ips] == true
    end

    test "map config with per-module override is honored" do
      Application.put_env(:ash_a2a, :fetch_policy, %{oidc_discovery: [require_https: false]})
      assert FetchPolicy.policy(:oidc_discovery)[:require_https] == false
      assert FetchPolicy.policy(:card_cache)[:require_https] == true
    end

    test "garbage config yields defaults" do
      Application.put_env(:ash_a2a, :fetch_policy, "bogus")
      assert FetchPolicy.policy(:card_cache)[:block_private_ips] == true
    end

    test "empty resolved address list never raises" do
      Application.put_env(:ash_a2a, :fetch_policy, resolver: fn _host, _family -> {:ok, []} end)

      assert match?(
               {:error, _, _},
               FetchPolicy.admit_pinned("https://example.test/x", :card_cache)
             )
    end
  end

  describe "ID.generator/0 validation (D9)" do
    setup do
      prev = Application.get_env(:ash_a2a, :id_generator)

      on_exit(fn ->
        if prev == nil,
          do: Application.delete_env(:ash_a2a, :id_generator),
          else: Application.put_env(:ash_a2a, :id_generator, prev)
      end)
    end

    test "invalid generator values fall back to default" do
      for bad <- ["string", 42, NoSuchModuleTotal11, String] do
        Application.put_env(:ash_a2a, :id_generator, bad)
        assert ID.generator() == AshA2A.Protocol.Id.Generator.Default
        assert "tsk-" <> _ = ID.generate("tsk")
      end
    end

    test "valid generator is used" do
      Application.put_env(:ash_a2a, :id_generator, AshA2A.Protocol.Id.Generator.Default)
      assert ID.generator() == AshA2A.Protocol.Id.Generator.Default
    end
  end
end
