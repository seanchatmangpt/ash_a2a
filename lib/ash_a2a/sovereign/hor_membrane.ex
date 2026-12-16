# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Sovereign.HorMembrane do
  @moduledoc """
  `RFC-HOR-0001` Asynchronous Credentialed Human-Oracle Membrane (`W-C2` / `COURT-06`).

  Composes `AshA2A.Protocol.AgentCard`, `AshA2A.Genesis.Ingress` (768-byte
  `PccfV2` fixed envelope bound / `0xE549`), `AshA2A.Sovereign.ReceiptSeal`,
  and read-only `:rdf` parsing of `priv/ontology/sovereign/hor_oracle_cards.ttl`.
  Covers `HOR-E001`..`HOR-E005`, `0xE549`, and Red Witnesses `RW-HOR-01`..`RW-HOR-05`
  plus `RW-HOR-VAULT`.
  """

  alias AshA2A.Genesis.Ingress
  alias AshA2A.Protocol.AgentCard
  alias AshA2A.Sovereign.ReceiptSeal

  @ttl_min_sec 60
  @ttl_max_sec 604_800
  @pccfv2_bytes 768

  @doc "Parses `priv/ontology/sovereign/hor_oracle_cards.ttl` via `:rdf`."
  @spec load_hor_cards_ttl(String.t()) :: {:ok, %{triples: pos_integer(), ni: String.t()}} | {:error, term()}
  def load_hor_cards_ttl(path) when is_binary(path) do
    raw = File.read!(path)

    case RDF.Turtle.read_string(raw) do
      {:ok, graph} ->
        {:ok, %{triples: RDF.Graph.triple_count(graph), ni: ReceiptSeal.ni_sha512(raw)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Validates and registers a Human-Oracle A2A Agent Card (`HOR-E002`, `HOR-E003`,
  `0xE549`), projecting an `AshA2A.Protocol.AgentCard` struct on admission.
  """
  @spec register_card(map(), integer()) :: {:ok, %{card: map(), a2a_card: AgentCard.t()}} | {:error, atom(), map()}
  def register_card(card, now_utc_sec) when is_map(card) and is_integer(now_utc_sec) do
    did = Map.get(card, :agent_did)
    cred = Map.get(card, :licensure_credential, %{})
    eo = Map.get(cred, :liability_coverage, %{})
    split_bps = Map.get(card, :platform_fee_split_bps)
    fee_struct = Map.get(card, :fee_structure)
    custody = Map.get(card, :custody_balance_minor_units, 0)
    env_len = Map.get(card, :envelope_byte_length, @pccfv2_bytes)
    zero_vault? = Map.get(card, :zero_vault_disclosure, false)

    cond do
      ReceiptSeal.contains_float?(card) ->
        {:error, :hor_e001, %{reason: :float_forbidden}}

      # 0xE549 envelope size & zero vault disclosure law
      env_len != @pccfv2_bytes or not zero_vault? ->
        code = if is_integer(env_len) and env_len > @pccfv2_bytes, do: :pccf_len_vault_spill, else: :pccf_len_not_768
        {:error, code, %{reason: :pccfv2_768_or_vault_disclosure_violation}}

      # HOR-E003: ABA Rule 5.4 / AICPA zero fee-split & zero custody law
      split_bps != 0 or fee_struct != :flat_direct_retainer or custody != 0 or
          Map.get(card, :directs_independent_judgment, false) == true ->
        {:error, :hor_e003, %{reason: :rule54_or_custody_breach}}

      # HOR-E002: Hardware DID + active licensure + E&O + CNSA 2.0 crypto policy
      not (is_binary(did) and String.starts_with?(did, "did:")) or
        Map.get(cred, :status) != :active_good_standing or
        not is_binary(Map.get(cred, :registry_verification_ni)) or
        now_utc_sec < Map.get(cred, :valid_from_utc_sec, 0) or
        now_utc_sec > Map.get(cred, :valid_to_utc_sec, -1) or
        not (is_integer(Map.get(eo, :coverage_minor_units, 0)) and Map.get(eo, :coverage_minor_units, 0) > 0) or
        Map.get(card, :digest_alg, "SHA-512") not in ["SHA-512", "SHA3-512"] or
          Map.get(card, :sig_alg, "ML-DSA-87") != "ML-DSA-87" ->
        {:error, :hor_e002, %{reason: :credential_or_card_invalid}}

      true ->
        a2a_card = %AgentCard{
          name: Map.get(card, :name, "Human-Oracle"),
          description: Map.get(card, :description, "Credentialed Human-Oracle Agent Card (RFC-HOR-0001)"),
          url: Map.get(card, :url, "urn:a2a:hor:" <> did),
          version: "1.0.0",
          capabilities: %{streaming: false, push_notifications: false, state_transition_history: true},
          default_input_modes: ["application/n-quads"],
          default_output_modes: ["application/n-quads"],
          skills: [
            %{
              "id" => to_string(Map.get(card, :skill_oid, "urn:oid:2.999.hor.card.skill.ContemporaneousAuditAttestation")),
              "name" => to_string(Map.get(card, :oracle_role, :licensed_cpa))
            }
          ]
        }

        {:ok, %{card: card, a2a_card: a2a_card}}
    end
  end

  @doc """
  Wave 1 (`hs101`) Pre-Call LLM Firewall (`HOR-E001`): rejects incomplete,
  float-bearing, or over-budget quarantined LLM requests at `$0` oracle spend
  (`pages_sent: 0`).
  """
  @spec precall_firewall(map(), map()) :: {:ok, map()} | {:error, atom(), map()}
  def precall_firewall(llm_req, policy) when is_map(llm_req) and is_map(policy) do
    budget_cap = Map.get(policy, :direct_firm_budget_cap_cents, 500_000)
    fee_cents = Map.get(llm_req, :direct_firm_fee_cents)
    required_fields = Map.get(policy, :required_fields, [:entity_lei, :statute_oid, :amount_minor_units])
    complete? = Enum.all?(required_fields, fn f -> Map.get(llm_req, f) != nil end)

    cond do
      ReceiptSeal.contains_float?(llm_req) ->
        {:error, :hor_e001, %{pages_sent: 0, oracle_spend_cents: 0, reason: :float_in_llm_request}}

      not complete? ->
        {:error, :hor_e001, %{pages_sent: 0, oracle_spend_cents: 0, reason: :incomplete_llm_request}}

      not is_integer(fee_cents) or fee_cents <= 0 or fee_cents > budget_cap ->
        {:error, :hor_e001, %{pages_sent: 0, oracle_spend_cents: 0, reason: :budget_cap_exceeded}}

      true ->
        {:ok, Map.put(llm_req, :firewall_status, :admitted_oracle_intent)}
    end
  end

  @doc """
  Waves 2–5 (`hs201`..`hs501`): Minimal 768B `PccfV2` Dossier projection (`0xE549`),
  async `INPUT_REQUIRED` bounded lease TTL (`HOR-E005`), live credential verification
  at signing time (`HOR-E002` tripping breaker `OPEN_TRIPPED`), and `k-of-n` distinct
  hardware `did:` quorum reconciliation (`HOR-E004`).
  """
  @spec dispatch_and_reconcile(map(), map(), keyword()) ::
          {:ok, %{outcome: :attest_approved, dossier_ni: String.t(), receipt: map(), lease_epoch: pos_integer()}}
          | {:error, atom(), map()}
  def dispatch_and_reconcile(handshake, state, opts \\ []) when is_map(handshake) and is_map(state) do
    ttl = Map.get(handshake, :async_lease_ttl_sec, 86_400)
    dispatched_at = Map.get(handshake, :dispatched_at_utc_sec, 1_797_861_600)
    evaluated_at = Map.get(handshake, :evaluated_at_utc_sec, dispatched_at + 60)
    quorum_k = Map.get(handshake, :quorum_k, 2)
    oracles = Map.get(handshake, :oracles, [])
    verdicts = Map.get(handshake, :verdicts, [])
    dossier_facts = Map.get(handshake, :dossier_facts, %{})
    explicit_env = Map.get(handshake, :proof_envelope)
    epoch_seq = Map.get(state, :epoch_seq, 0)
    prev_ni = Map.get(state, :prev_receipt_ni)

    with {:ok, _intent} <- precall_firewall(Map.get(handshake, :llm_request, %{}), Map.get(handshake, :policy, %{})),
         :ok <- validate_envelope_boundary(explicit_env),
         {:ok, %{dossier_ni: dossier_ni}} <- ReceiptSeal.compile_pccfv2_dossier(dossier_facts, max_clearance_rank: 2) do
      cond do
        # Bounded TTL law (60..604800) + expiry fail-closed EXPIRED_DENIED (HOR-E005)
        not is_integer(ttl) or ttl < @ttl_min_sec or ttl > @ttl_max_sec ->
          seal_non_attestation(:hor_e005, "EXPIRED_DENIED", nil, epoch_seq, prev_ni, opts)

        # Live credential re-check at signing time (HOR-E002 + breaker OPEN_TRIPPED)
        oracles == [] or not Enum.all?(oracles, &match?({:ok, _}, register_card(&1, evaluated_at))) ->
          {:ok, receipt} =
            ReceiptSeal.seal_receipt(
              "RFC-HOR-0001|NON-ATTESTATION|v1|",
              %{
                "spec_id" => "RFC-HOR-0001",
                "lease" => %{"epoch_seq" => epoch_seq, "prev_receipt_ni" => prev_ni},
                "terminal_outcome" => "POLICY_OR_LICENSE_REFUSED",
                "refusal_code" => "HOR-E002",
                "breaker_state" => "OPEN_TRIPPED",
                "dossier_ni" => dossier_ni
              },
              opts
            )

          {:error, :hor_e002,
           %{
             outcome: :policy_or_license_refused,
             breaker_state: :open_tripped,
             receipt: receipt,
             lease_epoch: epoch_seq
           }}

        # Async TTL expiration with missing verdict -> EXPIRED_DENIED (HOR-E005)
        evaluated_at > dispatched_at + ttl or length(verdicts) < quorum_k ->
          seal_non_attestation(:hor_e005, "EXPIRED_DENIED", nil, epoch_seq, prev_ni, opts)

        # Quorum reconciliation: distinct signer did:, exact dossier digest match, unanimous ATTEST_APPROVED
        not quorum_valid?(verdicts, quorum_k, dossier_ni) ->
          counter_bounds =
            verdicts
            |> Enum.filter(&(Map.get(&1, :verdict) == :counter_bound))
            |> Enum.map(&Map.get(&1, :counter_bound))

          seal_non_attestation(:hor_e004, "QUORUM_CONTRADICTION_HALTED", counter_bounds, epoch_seq, prev_ni, opts)

        true ->
          next_epoch = epoch_seq + 1

          {:ok, receipt} =
            ReceiptSeal.seal_receipt(
              "RFC-HOR-0001|ORACLE-RECEIPT|v1|",
              %{
                "spec_id" => "RFC-HOR-0001",
                "lease" => %{"epoch_seq" => next_epoch, "prev_receipt_ni" => prev_ni},
                "terminal_outcome" => "ATTEST_APPROVED",
                "dossier_ni" => dossier_ni,
                "quorum_k" => quorum_k,
                "signer_dids" => Enum.map(verdicts, & &1.signer_did)
              },
              opts
            )

          {:ok, %{outcome: :attest_approved, dossier_ni: dossier_ni, receipt: receipt, lease_epoch: next_epoch}}
      end
    else
      {:error, code, detail} -> {:error, code, Map.put(detail, :lease_epoch, epoch_seq)}
      {:error, code} -> {:error, code, %{lease_epoch: epoch_seq}}
    end
  end

  defp validate_envelope_boundary(nil), do: :ok

  defp validate_envelope_boundary(explicit_env) do
    case Ingress.check_proof_envelope(explicit_env) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp quorum_valid?(verdicts, k, expected_dossier_ni) do
    signers = verdicts |> Enum.map(&Map.get(&1, :signer_did)) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    length(verdicts) >= k and length(signers) >= k and
      Enum.all?(verdicts, fn v ->
        Map.get(v, :verdict) == :attest_approved and
          Map.get(v, :earl_outcome) == :passed and
          Map.get(v, :dossier_ni) == expected_dossier_ni and
          Map.get(v, :alg, "ML-DSA-87") == "ML-DSA-87" and
          Map.get(v, :digest_alg, "SHA-512") in ["SHA-512", "SHA3-512"]
      end)
  end

  defp seal_non_attestation(code, outcome_str, counter_bounds, epoch_seq, prev_ni, opts) do
    wire =
      case code do
        :hor_e004 -> "HOR-E004"
        :hor_e005 -> "HOR-E005"
      end

    {:ok, receipt} =
      ReceiptSeal.seal_receipt(
        "RFC-HOR-0001|NON-ATTESTATION|v1|",
        %{
          "spec_id" => "RFC-HOR-0001",
          "lease" => %{"epoch_seq" => epoch_seq, "prev_receipt_ni" => prev_ni},
          "terminal_outcome" => outcome_str,
          "refusal_code" => wire,
          "zero_sovereign_mutation" => true
        },
        opts
      )

    {:error, code,
     %{
       outcome: outcome_str,
       counter_bounds: counter_bounds,
       receipt: receipt,
       lease_epoch: epoch_seq
     }}
  end
end
