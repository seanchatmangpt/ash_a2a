defmodule AshA2A.PQC.ChatmanConservationTest do
  use ExUnit.Case, async: true

  alias AshA2A.{Authority, Command, CommandBus, Identity, ReceiptStore}
  alias AshA2A.PQC.ChatmanConservation
  alias AshA2A.Test.Fixture.Item
  import AshA2A.Test.MessageHelpers

  describe "real Ed25519 cryptographic suite and keypair verification" do
    test "generates real Ed25519 keypair, signs receipt, and verifies conservation" do
      {pub_key, priv_key} = ChatmanConservation.generate_keypair()
      assert byte_size(pub_key) == 32
      assert byte_size(priv_key) == 32

      modulus = 997

      {:ok, r_receipt} =
        ChatmanConservation.sign_receipt("tenant-alpha", 600, 500, modulus, priv_key)

      assert byte_size(r_receipt.signature) == 64

      input = %{
        delta_s_admitted: %{tenant_id: "tenant-alpha", value: 600},
        phi_lease: %{tenant_id: "tenant-alpha", value: 500},
        r_receipt: r_receipt,
        sigma_pqc: %{algorithm: :ed25519, public_key: pub_key, modulus: modulus}
      }

      assert {:ok, receipt} = ChatmanConservation.verify(input)
      assert receipt.status == :conserved
      assert receipt.equation == "ΔS_admitted + Φ_lease ≡ R_receipt (mod Σ_PQC)"
      assert receipt.tenant_id == "tenant-alpha"
      assert receipt.lhs_mod == 103
      assert receipt.rhs_mod == 103
      assert receipt.digest == r_receipt.digest
      assert receipt.verified_by == :ed25519
      assert is_binary(receipt.public_key_fingerprint)
      assert byte_size(receipt.public_key_fingerprint) == 64
    end

    test "refuses tampered signature (flipped bit in Ed25519 signature)" do
      input = valid_signed_input()
      <<first_byte, rest::binary>> = input.r_receipt.signature
      tampered_sig = <<Bitwise.bxor(first_byte, 0x01), rest::binary>>
      tampered = put_in(input, [:r_receipt, :signature], tampered_sig)

      assert {:error, {:refused, :invalid_signature, %{algorithm: :ed25519}}} =
               ChatmanConservation.verify(tampered)
    end

    test "refuses signature verified against a different public key" do
      input = valid_signed_input()
      {other_pub_key, _other_priv_key} = ChatmanConservation.generate_keypair()
      wrong_key_input = put_in(input, [:sigma_pqc, :public_key], other_pub_key)

      assert {:error, {:refused, :invalid_signature, %{algorithm: :ed25519}}} =
               ChatmanConservation.verify(wrong_key_input)
    end

    test "refuses unsigned receipt (missing or empty signature or digest)" do
      input = valid_signed_input()

      no_sig = update_in(input, [:r_receipt], &Map.delete(&1, :signature))

      assert {:error, {:refused, :unsigned_receipt, %{tenant_id: "tenant-alpha"}}} =
               ChatmanConservation.verify(no_sig)

      empty_sig = put_in(input, [:r_receipt, :signature], "")

      assert {:error, {:refused, :unsigned_receipt, %{tenant_id: "tenant-alpha"}}} =
               ChatmanConservation.verify(empty_sig)

      no_digest = update_in(input, [:r_receipt], &Map.delete(&1, :digest))

      assert {:error, {:refused, :unsigned_receipt, %{tenant_id: "tenant-alpha"}}} =
               ChatmanConservation.verify(no_digest)
    end

    test "refuses unsupported algorithms and missing/invalid public keys" do
      input = valid_signed_input()

      assert {:error, {:refused, :unsupported_crypto_algorithm, %{observed: "RSA-2048"}}} =
               ChatmanConservation.verify(put_in(input, [:sigma_pqc, :algorithm], "RSA-2048"))

      assert {:error, {:refused, :missing_or_invalid_public_key, _}} =
               ChatmanConservation.verify(
                 put_in(input, [:sigma_pqc, :public_key], "arbitrary-string")
               )

      assert {:error, {:refused, :missing_or_invalid_public_key, _}} =
               ChatmanConservation.verify(Map.delete(input, :sigma_pqc))
    end
  end

  describe "Chatman Conservation Law: ΔS_admitted + Φ_lease ≡ R_receipt (mod Σ)" do
    test "refuses when ΔS_admitted + Φ_lease ≢ R_receipt (mod Σ)" do
      {pub_key, priv_key} = ChatmanConservation.generate_keypair()
      {:ok, r_receipt} = ChatmanConservation.sign_receipt("tenant-alpha", 40, 15, 97, priv_key)

      input = %{
        delta_s_admitted: %{tenant_id: "tenant-alpha", value: 40},
        phi_lease: %{tenant_id: "tenant-alpha", value: 15},
        r_receipt: %{r_receipt | value: 54},
        sigma_pqc: %{algorithm: :ed25519, public_key: pub_key, modulus: 97}
      }

      assert {:error, {:refused, :conservation_law_violated, details}} =
               ChatmanConservation.verify(input)

      assert details.lhs_mod == 55
      assert details.rhs_mod == 54
      assert details.sigma_modulus == 97
    end

    test "refuses when receipt digest is tampered" do
      input = valid_signed_input()
      tampered = put_in(input, [:r_receipt, :digest], "deadbeef")

      assert {:error, {:refused, :receipt_digest_mismatch, %{observed_digest: "deadbeef"}}} =
               ChatmanConservation.verify(tampered)
    end
  end

  describe "TenantLaw cross-tenant isolation refusal" do
    test "refuses when delta_s_admitted, phi_lease, or r_receipt cross tenant boundaries" do
      cross_lease = put_in(valid_signed_input(), [:phi_lease, :tenant_id], "tenant-beta")

      assert {:error, {:refused, :tenant_law_cross_tenant_violation, details}} =
               ChatmanConservation.verify(cross_lease)

      assert details.law == "TenantLaw"
      assert details.delta_s_tenant == "tenant-alpha"
      assert details.phi_lease_tenant == "tenant-beta"

      cross_receipt = put_in(valid_signed_input(), [:r_receipt, :tenant_id], "tenant-gamma")

      assert {:error,
              {:refused, :tenant_law_cross_tenant_violation, %{r_receipt_tenant: "tenant-gamma"}}} =
               ChatmanConservation.verify(cross_receipt)

      cross_actor = Map.put(valid_signed_input(), :actor_tenant_id, "tenant-intruder")

      assert {:error,
              {:refused, :tenant_law_cross_tenant_violation, %{actor_tenant: "tenant-intruder"}}} =
               ChatmanConservation.verify(cross_actor)
    end

    test "refuses when any required tenant_id is missing or blank" do
      missing = put_in(valid_signed_input(), [:r_receipt, :tenant_id], "")

      assert {:error, {:refused, :tenant_law_missing_tenant, %{missing_fields: [:r_receipt]}}} =
               ChatmanConservation.verify(missing)
    end
  end

  describe "CommandBus conservation guard before actuation" do
    setup do
      name = Module.concat(__MODULE__, "Store#{System.unique_integer([:positive])}")
      start_supervised!({ReceiptStore.Memory, name: name})
      %{store_opts: [name: name]}
    end

    test "refuses unsigned command before actuation and claims no receipt", %{
      store_opts: store_opts
    } do
      command = authorized_item_command("conservation-unsigned-1")
      unsigned = update_in(valid_signed_input(), [:r_receipt], &Map.delete(&1, :signature))

      assert {:error, %{code: :conservation_refused, reason: :unsigned_receipt}} =
               CommandBus.run(command, data_message(%{"label" => "widget"}), Item,
                 store_opts: store_opts,
                 conservation: unsigned
               )

      assert :error = ReceiptStore.Memory.fetch(command.command_id, store_opts)
    end

    test "refuses cross-tenant command before actuation and claims no receipt", %{
      store_opts: store_opts
    } do
      command = authorized_item_command("conservation-cross-tenant-1")
      cross_tenant = put_in(valid_signed_input(), [:phi_lease, :tenant_id], "tenant-beta")

      assert {:error,
              %{
                code: :conservation_refused,
                reason: :tenant_law_cross_tenant_violation,
                details: %{law: "TenantLaw", phi_lease_tenant: "tenant-beta"}
              }} =
               CommandBus.run(command, data_message(%{"label" => "widget"}), Item,
                 store_opts: store_opts,
                 conservation: cross_tenant
               )

      assert :error = ReceiptStore.Memory.fetch(command.command_id, store_opts)
    end

    test "admits and actuates valid signed same-tenant command", %{store_opts: store_opts} do
      command = authorized_item_command("conservation-valid-1")
      signed = valid_signed_input()

      assert {:ok, receipt} =
               CommandBus.run(command, data_message(%{"label" => "widget"}), Item,
                 store_opts: store_opts,
                 conservation: signed
               )

      assert receipt.status == :completed
      assert receipt.consequence == :change
      assert {:ok, stored} = ReceiptStore.Memory.fetch(command.command_id, store_opts)
      assert stored.receipt_id == receipt.receipt_id
    end

    test "refuses replayed command with duplicate nonce before actuation and claims no receipt",
         %{
           store_opts: store_opts
         } do
      nonce_store = ChatmanConservation.new_nonce_store()
      signed = valid_signed_input(nonce: "nonce-cmd-replay-1", nonce_store: nonce_store)

      cmd1 = authorized_item_command("conservation-nonce-1")

      assert {:ok, receipt1} =
               CommandBus.run(cmd1, data_message(%{"label" => "widget"}), Item,
                 store_opts: store_opts,
                 conservation: signed
               )

      assert receipt1.status == :completed

      cmd2 = authorized_item_command("conservation-nonce-replay-2")

      assert {:error,
              %{
                code: :conservation_refused,
                reason: :replay_attack_duplicate_nonce,
                details: %{tenant_id: "tenant-alpha", nonce: "nonce-cmd-replay-1"}
              }} =
               CommandBus.run(cmd2, data_message(%{"label" => "widget"}), Item,
                 store_opts: store_opts,
                 conservation: signed
               )

      assert :error = ReceiptStore.Memory.fetch(cmd2.command_id, store_opts)
    end
  end

  describe "replay-attack and duplicate-nonce refusal" do
    test "admits first signed receipt with nonce and refuses replayed duplicate nonce" do
      nonce_store = ChatmanConservation.new_nonce_store()
      input = valid_signed_input(nonce: "nonce-unique-001", nonce_store: nonce_store)

      assert {:ok, receipt} = ChatmanConservation.verify(input)
      assert receipt.status == :conserved

      assert {:error,
              {:refused, :replay_attack_duplicate_nonce,
               %{tenant_id: "tenant-alpha", nonce: "nonce-unique-001"}}} =
               ChatmanConservation.verify(input)
    end

    test "refuses missing or blank nonce when nonce_store is active" do
      nonce_store = ChatmanConservation.new_nonce_store()
      no_nonce = Map.put(valid_signed_input(), :nonce_store, nonce_store)

      assert {:error, {:refused, :invalid_nonce, _}} = ChatmanConservation.verify(no_nonce)

      blank_nonce = put_in(no_nonce, [:r_receipt, :nonce], "   ")
      assert {:error, {:refused, :invalid_nonce, _}} = ChatmanConservation.verify(blank_nonce)
    end

    test "failed signature verification does not burn a legitimate nonce" do
      nonce_store = ChatmanConservation.new_nonce_store()
      input = valid_signed_input(nonce: "nonce-unburned-001", nonce_store: nonce_store)

      <<first_byte, rest::binary>> = input.r_receipt.signature

      tampered =
        put_in(input, [:r_receipt, :signature], <<Bitwise.bxor(first_byte, 0x01), rest::binary>>)

      assert {:error, {:refused, :invalid_signature, %{algorithm: :ed25519}}} =
               ChatmanConservation.verify(tampered)

      assert {:ok, %{status: :conserved}} = ChatmanConservation.verify(input)
    end
  end

  defp authorized_item_command(command_id) do
    principal = Identity.principal("subject-1")
    capability = "AshA2A.Test.Fixture.Item.create"
    authority = Authority.new(principal, capability, token_id: "auth-#{command_id}")

    Command.new(capability,
      command_id: command_id,
      agent_id: "agent-1",
      principal_id: principal,
      authority: authority,
      input: %{label: "widget"}
    )
  end

  defp valid_signed_input(opts \\ []) do
    {pub_key, priv_key} = ChatmanConservation.generate_keypair()
    modulus = ChatmanConservation.default_sigma_modulus()
    nonce = Keyword.get(opts, :nonce)
    nonce_store = Keyword.get(opts, :nonce_store)

    sign_opts = if is_nil(nonce), do: [], else: [nonce: nonce]

    {:ok, r_receipt} =
      ChatmanConservation.sign_receipt("tenant-alpha", 120, 30, modulus, priv_key, sign_opts)

    input = %{
      delta_s_admitted: %{tenant_id: "tenant-alpha", value: 120},
      phi_lease: %{tenant_id: "tenant-alpha", value: 30},
      r_receipt: r_receipt,
      sigma_pqc: %{algorithm: :ed25519, public_key: pub_key, modulus: modulus}
    }

    if is_nil(nonce_store), do: input, else: Map.put(input, :nonce_store, nonce_store)
  end
end
