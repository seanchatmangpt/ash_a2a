# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.V27Membrane do
  @moduledoc """
  `ash_a2a v27.1.1` Clean-Room Async Agent Membrane (`PPLAN-SAGA-RFC-0001`):
  - Bijective 8-state A2A v1.0 <-> 5-state MCP 2026-07-28 (`SEP-2663`) task projection,
  - `ni:///sha-512;` idempotency conflict detection (`0xE896`),
  - Causal POWL 2.0 frontier enforcement (`0xE898`),
  - `G_VAULT` private-triple egress firewall (`:pccf_len_vault_spill`, `0xE549` semantics) & 4-char ISO 20275 GLEIF ELF bulkhead (`0xE885`),
  - Refusal of legacy A2A v0.3.0, MCP 2025-11-25, `:legacy_compat`, pubsub notifier side effects, and `notifications/progress`.
  """

  alias AshA2A.Cluster.Handover
  alias AshA2A.Foundry.QuarantineContract
  alias AshA2A.Genesis.{DigestCanon, HeuristicQuarantine, Ingress}

  @a2a_states [
    :submitted,
    :working,
    :input_required,
    :auth_required,
    :completed,
    :failed,
    :canceled,
    :rejected
  ]

  @mcp_states [:working, :input_required, :completed, :failed, :cancelled]

  @spec a2a_states() :: [atom()]
  def a2a_states, do: @a2a_states

  @spec mcp_states() :: [atom()]
  def mcp_states, do: @mcp_states

  @doc "Bijective projection from 8 A2A v1.0 states to 5 MCP 2026-07-28 states preserving substate metadata."
  @spec a2a_to_mcp(atom()) :: {:ok, %{mcp_state: atom(), a2a_substate: atom()}} | {:error, atom()}
  def a2a_to_mcp(:submitted), do: {:ok, %{mcp_state: :working, a2a_substate: :submitted}}
  def a2a_to_mcp(:working), do: {:ok, %{mcp_state: :working, a2a_substate: :working}}
  def a2a_to_mcp(:input_required), do: {:ok, %{mcp_state: :input_required, a2a_substate: :input_required}}
  def a2a_to_mcp(:auth_required), do: {:ok, %{mcp_state: :input_required, a2a_substate: :auth_required}}
  def a2a_to_mcp(:completed), do: {:ok, %{mcp_state: :completed, a2a_substate: :completed}}
  def a2a_to_mcp(:failed), do: {:ok, %{mcp_state: :failed, a2a_substate: :failed}}
  def a2a_to_mcp(:rejected), do: {:ok, %{mcp_state: :failed, a2a_substate: :rejected}}
  def a2a_to_mcp(:canceled), do: {:ok, %{mcp_state: :cancelled, a2a_substate: :canceled}}
  def a2a_to_mcp(_), do: {:error, :"0xE898"}

  @doc "Inverse bijective projection from MCP 2026-07-28 envelope back to exact A2A v1.0 state."
  @spec mcp_to_a2a(%{mcp_state: atom(), a2a_substate: atom()}) :: {:ok, atom()} | {:error, atom()}
  def mcp_to_a2a(%{mcp_state: mcp, a2a_substate: sub}) when mcp in @mcp_states and sub in @a2a_states do
    case a2a_to_mcp(sub) do
      {:ok, %{mcp_state: ^mcp}} -> {:ok, sub}
      _ -> {:error, :"0xE898"}
    end
  end

  def mcp_to_a2a(_), do: {:error, :"0xE898"}

  @doc """
  Admit an inbound MCP 2026-07-28 / A2A v1.0 request against:
  1. Wire protocol version (`"a2a/1.0"` or `"mcp/2026-07-28"` only; forbids `notifications/progress` & legacy shims),
  2. Causal POWL 2.0 enabled frontier (`step in enabled_frontier`, else `0xE898`),
  3. 86-char `ni:///sha-512;` idempotency key conflict table (`0xE896`),
  4. `G_VAULT` private-triple egress firewall (`:pccf_len_vault_spill`, `0xE549` semantics) & 4-char GLEIF ELF bulkhead (`0xE885`).
  """
  @spec admit_call(map(), map()) :: {:ok, map(), map()} | {:error, atom()}
  def admit_call(req, idempotency_store \\ %{}) when is_map(req) and is_map(idempotency_store) do
    with {:ok, proto} <- fetch_binary(req, :protocol, :"0xE898"),
         {:ok, method} <- fetch_binary(req, :method, :"0xE898"),
         {:ok, gleif_elf} <- fetch_binary(req, :gleif_elf, :"0xE885"),
         {:ok, vault_leak?} <- fetch_optional_boolean(req, :contains_g_vault_triples, false, :"0xE898") do
      step = Map.get(req, :powl2_step)
      frontier = Map.get(req, :enabled_frontier, [])
      idem_key = Map.get(req, :idempotency_key)
      payload_hash = hash_ni_sha512(:erlang.term_to_binary(Map.get(req, :payload, %{}), [:deterministic]))

      cond do
        proto not in ["a2a/1.0", "mcp/2026-07-28"] ->
          {:error, :"0xE898"}

        method == "" or method == "notifications/progress" ->
          {:error, :"0xE898"}

        Map.get(req, :uses_pubsub_notifier, false) == true ->
          {:error, :"0xE898"}

        vault_leak? ->
          {:error, :pccf_len_vault_spill}

        not Regex.match?(~r/\A[A-Z0-9]{4}\z/, gleif_elf) ->
          {:error, :"0xE885"}

        not is_list(frontier) or is_nil(step) or step not in frontier ->
          {:error, :"0xE898"}

        not valid_ni_sha512?(idem_key) ->
          {:error, :"0xE882"}

        Map.has_key?(idempotency_store, idem_key) and Map.fetch!(idempotency_store, idem_key) != payload_hash ->
          {:error, :"0xE896"}

        true ->
          next_store = Map.put(idempotency_store, idem_key, payload_hash)

          {:ok,
           %{
             verb: method,
             a2a_state: :working,
             mcp_state: :working,
             powl2_step: step,
             idempotency_key: idem_key,
             payload_digest_ni: payload_hash,
             gleif_elf: gleif_elf
           }, next_store}
      end
    end
  end

  defp fetch_binary(req, key, refusal_code) do
    case Map.fetch(req, key) do
      {:ok, value} when is_binary(value) -> {:ok, value}
      {:ok, _non_binary} -> {:error, refusal_code}
      :error -> {:error, refusal_code}
    end
  end

  defp fetch_optional_boolean(req, key, default, refusal_code) do
    case Map.fetch(req, key) do
      :error -> {:ok, default}
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _non_boolean} -> {:error, refusal_code}
    end
  end

  defp valid_ni_sha512?("ni:///sha-512;" <> b64) when byte_size(b64) == 86 do
    Regex.match?(~r/\A[A-Za-z0-9_-]{86}\z/, b64)
  end

  defp valid_ni_sha512?(_), do: false

  defp hash_ni_sha512(bytes) do
    "ni:///sha-512;" <> Base.url_encode64(:crypto.hash(:sha512, bytes), padding: false)
  end

  @sensitive_elicitation_kinds [
    :credential,
    :secret,
    :signing_key,
    :banking_token,
    :hsm_ceremony,
    :legal_deed,
    :tax_id
  ]

  @allowed_fiduciary_schemes ["did:", "urn:oid:", "urn:uuid:", "ni:///sha-512;"]

  @doc """
  Enforce MCP `2026-07-28` elicitation mode separation (`CHG-RFC-A2A-HAM-0001` §6, §9, RW-12).

  - `:form` is allowed only for non-sensitive structured inputs (`sensitive?: false`).
  - `:url` is required for sensitive credentials/legal/HSM acts and MUST NOT enable `auto_prefetch?: true`.
  """
  @spec check_elicitation(map()) ::
          {:ok, :form | :url} | {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}
  def check_elicitation(req) when is_map(req) do
    mode = Map.get(req, :mode)
    sensitive? = Map.get(req, :sensitive?, false)
    kind = Map.get(req, :kind)
    auto_prefetch? = Map.get(req, :auto_prefetch?, false)
    url = Map.get(req, :url)

    cond do
      not is_boolean(sensitive?) ->
        {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}

      not is_boolean(auto_prefetch?) ->
        {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}

      mode == :form and (sensitive? or kind in @sensitive_elicitation_kinds) ->
        {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}

      mode == :form ->
        {:ok, :form}

      mode == :url and auto_prefetch? ->
        {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}

      mode == :url and is_binary(url) and String.starts_with?(url, "https://") ->
        {:ok, :url}

      true ->
        {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}
    end
  end

  def check_elicitation(_invalid), do: {:error, {:"0xE84B", :OUT_OF_BAND_CREDENTIAL_LEAK}}

  @doc """
  Enforce bonded fiduciary enrollment (`CHG-RFC-A2A-HAM-0001` §6, §9, RW-11).

  An irreducible fiduciary task (`irreducible?: true`) MUST target a pre-enrolled,
  bonded actor URI pinned in `g_charter_roster` using an allowed URI scheme
  (`did:`, `urn:oid:`, `urn:uuid:`, or `ni:///sha-512;`).
  """
  @spec check_fiduciary_actuator(map(), MapSet.t(String.t()) | [String.t()]) ::
          {:ok, String.t()} | {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}}
  def check_fiduciary_actuator(req, g_charter_roster) when is_map(req) do
    actor_uri = Map.get(req, :actor_uri)
    irreducible? = Map.get(req, :irreducible?, true)
    bonded? = Map.get(req, :bonded?, false)
    enrolled? = is_binary(actor_uri) and Enum.member?(g_charter_roster, actor_uri)
    allowed_scheme? = is_binary(actor_uri) and Enum.any?(@allowed_fiduciary_schemes, &String.starts_with?(actor_uri, &1))

    cond do
      not is_boolean(irreducible?) or not is_boolean(bonded?) ->
        {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}}

      not allowed_scheme? ->
        {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}}

      irreducible? and (not enrolled? or bonded? != true) ->
        {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}}

      true ->
        {:ok, actor_uri}
    end
  end

  def check_fiduciary_actuator(_invalid, _opts),
    do: {:error, {:"0xE84A", :UNVERIFIED_CROWD_ACTUATOR}}

  @v27_refusal_codes [
    :"0xE201",
    :"0xE210",
    :"0xE409",
    :"0xE605",
    :"0xE840",
    :"0xE841",
    :"0xE842",
    :"0xE843",
    :"0xE844",
    :"0xE845",
    :"0xE846",
    :"0xE847",
    :"0xE84A",
    :"0xE84B",
    :"0xE885",
    :"0xE896",
    :"0xE898"
  ]

  @default_charter_roster MapSet.new([
                            "did:key:z6MkBondedTrustee",
                            "urn:oid:1.3.6.1.4.1.0.20.1",
                            "urn:uuid:00000000-0000-4000-8000-000000000001"
                          ])

  @graph_string_map %{
    "G_TBOX" => :G_TBOX,
    "G_CHARTER" => :G_CHARTER,
    "G_TELEMETRY" => :G_TELEMETRY,
    "G_DESIGN" => :G_DESIGN,
    "G_VERDICT" => :G_VERDICT,
    "G_QUARANTINE" => :G_QUARANTINE
  }

  @a2a_state_string_map Map.new(@a2a_states, &{Atom.to_string(&1), &1})

  @elicitation_mode_map %{
    :form => :form,
    "form" => :form,
    :url => :url,
    "url" => :url
  }

  @elicitation_kind_map %{
    :credential => :credential,
    "credential" => :credential,
    :secret => :secret,
    "secret" => :secret,
    :signing_key => :signing_key,
    "signing_key" => :signing_key,
    :banking_token => :banking_token,
    "banking_token" => :banking_token,
    :hsm_ceremony => :hsm_ceremony,
    "hsm_ceremony" => :hsm_ceremony,
    :legal_deed => :legal_deed,
    "legal_deed" => :legal_deed,
    :tax_id => :tax_id,
    "tax_id" => :tax_id
  }

  @forbidden_skill_refusal_slots [0xE541, 0xE920, 0xE921]

  @secret_token_patterns [
    ~r/AKIA[0-9A-Z]{16}/,
    ~r/sk-ant-[A-Za-z0-9_-]{6,}/,
    ~r/ghp_[A-Za-z0-9_]{6,}/,
    ~r/xox[baprs]-[A-Za-z0-9-]{6,}/,
    ~r/(?:\A|\s)Bearer\s+[A-Za-z0-9._-]{6,}/,
    ~r/-----BEGIN (?:RSA |EC |OPENSSH |PGP )?PRIVATE KEY-----/
  ]

  @secret_path_regex ~r/(?:\A|\/)(?:\.env(?:\..+)?|id_rsa|id_ed25519|[^\/]+\.(?:pem|key))\z/i

  @secret_path_keys [
    :path,
    "path",
    :file,
    "file",
    :file_path,
    "file_path",
    :filename,
    "filename",
    :filepath,
    "filepath",
    :target,
    "target"
  ]

  @envelope_control_submap_keys [
    :elicitation,
    :lease,
    :red_witness,
    :mcp_pin,
    :mcp_stateless,
    :task_transition,
    :delegation,
    :quarantine_obs,
    :attestation,
    :affordance,
    :fiduciary
  ]

  @doc """
  Canonical list of all 17 refusal codes enforced by `admit_v27_envelope/2`.
  """
  @spec v27_refusal_codes() :: [atom()]
  def v27_refusal_codes, do: @v27_refusal_codes

  @doc """
  Unified v27.1.1 fail-closed admission membrane over all 17 refusal codes:
  `0xE201`, `0xE210`, `0xE409`, `0xE605`, `0xE840..0xE847`, `0xE84A`,
  `0xE84B`, `0xE885`, `0xE896`, and `0xE898`.

  Delegates directly to the owning AshA2A invariant modules:
  - `AshA2A.Foundry.QuarantineContract` (`0xE210`, `0xE409`)
  - `AshA2A.Cluster.Handover` (`0xE201`)
  - `AshA2A.Genesis.Ingress` & `AshA2A.Genesis.HeuristicQuarantine` (`0xE605`, `0xE840..0xE847`)
  - `AshA2A.V27Membrane` (`0xE84A`, `0xE84B`, `0xE885`, `0xE896`, `0xE898`, `:pccf_len_vault_spill`, `0xE882`)

  Returns `{:ok, receipt, next_state}` on admission or `{:error, refusal}` on refusal.
  """
  @spec admit_v27_envelope(term(), term()) :: {:ok, map(), map()} | {:error, map()}
  def admit_v27_envelope(envelope, state \\ %{})

  def admit_v27_envelope(envelope, state) when is_map(envelope) and is_map(state) do
    with {:ok, epochs} <- fetch_state_map(state, :epochs, %{}),
         {:ok, idempotency_store} <- fetch_state_map(state, :idempotency_store, %{}),
         {:ok, charter_roster} <- fetch_state_roster(state, @default_charter_roster),
         :ok <- check_envelope_dual_keys(envelope),
         :ok <- check_payload_ceiling_and_int(envelope),
         :ok <- check_secret_and_elicitation(envelope),
         :ok <- check_graph_lattice_isolation(envelope),
         {:ok, next_epochs, lease_id, new_epoch} <- check_and_advance_lease(envelope, epochs),
         :ok <- check_red_witness_proof(envelope),
         :ok <- check_mcp_pin_guard(envelope),
         :ok <- check_mcp_stateless_guard(envelope),
         :ok <- check_task_transition_guard(envelope),
         :ok <- check_delegation_guard(envelope),
         :ok <- check_quarantine_obs_guard(envelope),
         :ok <- check_a2a_attestation_guard(envelope),
         :ok <- check_affordance_guard(envelope),
         :ok <- check_fiduciary_guard(envelope, charter_roster),
         {:ok, call_admitted, next_idem_store} <- check_admit_call_guard(envelope, idempotency_store) do
      next_state =
        state
        |> Map.delete("epochs")
        |> Map.delete("idempotency_store")
        |> Map.put(:epochs, next_epochs)
        |> Map.put(:idempotency_store, next_idem_store)

      receipt = %{
        admissible: true,
        code: "ADMITTED",
        reason: "admitted",
        verb: call_admitted.verb,
        a2a_state: call_admitted.a2a_state,
        mcp_state: call_admitted.mcp_state,
        powl2_step: call_admitted.powl2_step,
        idempotency_key: call_admitted.idempotency_key,
        payload_digest_ni: call_admitted.payload_digest_ni,
        gleif_elf: call_admitted.gleif_elf,
        lease_id: lease_id,
        lease_epoch: new_epoch,
        sha512:
          envelope_sha512(
            true,
            :admitted,
            :admitted,
            lease_id,
            call_admitted.idempotency_key,
            call_admitted.payload_digest_ni
          )
      }

      {:ok, receipt, next_state}
    else
      {:error, code, reason, stage} ->
        {:error,
         %{
           admissible: false,
           code: code,
           reason: reason,
           stage: stage,
           sha512:
             envelope_sha512(
               false,
               code,
               stage,
               extract_lease_id(envelope),
               field(envelope, :idempotency_key),
               reason
             )
         }}
    end
  end

  def admit_v27_envelope(_envelope, _state) do
    {:error,
     %{
       admissible: false,
       code: :"0xE898",
       reason: "0xE898: envelope and state must be maps",
       stage: :envelope_shape,
       sha512: envelope_sha512(false, :"0xE898", :envelope_shape, nil, nil, "non_map_envelope")
     }}
  end

  # -- Unified Envelope Gate Steps -------------------------------------------

  defp check_payload_ceiling_and_int(envelope) do
    raw_chunk = field(envelope, :chunk)

    chunk_bytes =
      cond do
        is_binary(raw_chunk) ->
          raw_chunk

        true ->
          case field(envelope, :payload, %{}) do
            p when is_binary(p) -> p
            p -> :erlang.term_to_binary(p, [:deterministic])
          end
      end

    int_val = field(envelope, :int_val, 1)

    case QuarantineContract.validate_chunk_and_int(chunk_bytes, int_val) do
      {:ok, _} ->
        :ok

      {:error, :"0xE210"} ->
        {:error, :"0xE210", "0xE210: payload exceeds 1 MiB ceiling or invalid boolean-as-int",
         :payload_ceiling}
    end
  end

  defp check_secret_and_elicitation(envelope) do
    cond do
      contains_injected_secret?(envelope) ->
        {:error, :"0xE84B", "0xE84B: secret token or credential path injection detected",
         :secret_injection}

      has_field?(envelope, :elicitation) or has_field?(envelope, :mode) ->
        raw_elicitation =
          case field(envelope, :elicitation) do
            %{} = m -> m
            nil when is_map(envelope) -> envelope
            other -> other
          end

        if is_map(raw_elicitation) do
          normalized = %{
            mode: Map.get(@elicitation_mode_map, field(raw_elicitation, :mode)),
            sensitive?: field_any(raw_elicitation, [:sensitive?, :sensitive], false),
            kind: normalize_elicitation_kind(field(raw_elicitation, :kind)),
            auto_prefetch?: field_any(raw_elicitation, [:auto_prefetch?, :auto_prefetch], false),
            url: field(raw_elicitation, :url)
          }

          case check_elicitation(normalized) do
            {:ok, _mode} ->
              :ok

            {:error, {:"0xE84B", reason}} ->
              {:error, :"0xE84B", "0xE84B: #{reason}", :elicitation}
          end
        else
          {:error, :"0xE84B", "0xE84B: OUT_OF_BAND_CREDENTIAL_LEAK", :elicitation}
        end

      true ->
        :ok
    end
  end

  defp check_graph_lattice_isolation(envelope) do
    reader = normalize_graph_reader(field(envelope, :graph_reader, :ash_graphlaw))
    graph = normalize_graph(field(envelope, :graph, :G_DESIGN))

    with :ok <- QuarantineContract.check_graph_isolation(reader, graph),
         :ok <- check_optional_source_graph(reader, field(envelope, :source_graph)) do
      :ok
    else
      {:error, :"0xE409"} ->
        {:error, :"0xE409", "0xE409: G_QUARANTINE or non-lattice graph read refused",
         :graph_isolation}
    end
  end

  defp check_optional_source_graph(_reader, nil), do: :ok

  defp check_optional_source_graph(reader, source_graph) do
    QuarantineContract.check_graph_isolation(reader, normalize_graph(source_graph))
  end

  defp check_and_advance_lease(envelope, epochs) do
    lease = field(envelope, :lease)

    with true <- is_map(lease),
         lease_id when is_binary(lease_id) and byte_size(lease_id) > 0 <-
           field(lease, :lease_id),
         :ok <- check_lease_expiry(lease, envelope),
         expected_epoch when is_integer(expected_epoch) <- field(lease, :expected_epoch),
         new_epoch when is_integer(new_epoch) <- field(lease, :new_epoch) do
      entry = %{lease_id: lease_id, epoch: new_epoch}

      if Map.has_key?(epochs, lease_id) do
        case Handover.put_if_match(epochs, lease_id, {expected_epoch, new_epoch, entry}) do
          {:ok, next_epochs} ->
            {:ok, next_epochs, lease_id, new_epoch}

          {:error, :"0xE201"} ->
            {:error, :"0xE201", "0xE201: stale or replayed CAS lease epoch", :lease_cas}
        end
      else
        current_epoch = field(lease, :current_epoch)

        case Handover.cas_epoch_put(current_epoch, expected_epoch, new_epoch, entry) do
          {:ok, next_entry} ->
            {:ok, Map.put(epochs, lease_id, next_entry), lease_id, new_epoch}

          {:error, :"0xE201"} ->
            {:error, :"0xE201", "0xE201: invalid or non-monotonic CAS lease epoch", :lease_cas}
        end
      end
    else
      {:error, :"0xE201"} ->
        {:error, :"0xE201", "0xE201: expired CAS lease", :lease_cas}

      false ->
        {:error, :"0xE201", "0xE201: missing or invalid CAS lease", :lease_cas}

      reason ->
        {:error, :"0xE201", "0xE201: invalid CAS lease (#{inspect(reason)})", :lease_cas}
    end
  end

  defp check_lease_expiry(lease, envelope) do
    if has_field?(lease, :expires_at_ms) do
      exp = field(lease, :expires_at_ms)
      now_ms = field(envelope, :now_ms, System.system_time(:millisecond))

      if is_integer(exp) and is_integer(now_ms) and exp > now_ms do
        :ok
      else
        {:error, :"0xE201"}
      end
    else
      :ok
    end
  end

  defp check_red_witness_proof(envelope) do
    rw = field(envelope, :red_witness)

    with true <- is_map(rw),
         true <- field(rw, :earl_outcome) in [:passed, "passed"],
         true <- field(rw, :rw_killed) == true,
         digest when is_binary(digest) <- field(rw, :proof_digest),
         :ok <- verify_red_witness_digest(digest),
         :ok <- check_skill_refusal_slots(envelope, rw) do
      :ok
    else
      {:error, reason} ->
        {:error, :"0xE605", "0xE605: Red Witness proof verification failed (#{inspect(reason)})",
         :red_witness}

      false ->
        {:error, :"0xE605", "0xE605: missing or unverified Red Witness proof", :red_witness}

      reason ->
        {:error, :"0xE605",
         "0xE605: missing or unverified Red Witness proof / refusal slots (#{inspect(reason)})",
         :red_witness}
    end
  end

  defp verify_red_witness_digest("sha512:" <> _ = digest) do
    case HeuristicQuarantine.admit(%{earl_outcome: :passed, proof_digest: digest}) do
      {:admit, _} -> :ok
      {:error, _} -> {:error, :"0xE605"}
    end
  end

  defp verify_red_witness_digest("ni:///sha-512;" <> _ = digest) do
    case DigestCanon.decode(digest) do
      {:ok, _raw} -> :ok
      {:error, _} -> {:error, :"0xE605"}
    end
  end

  defp verify_red_witness_digest(_other), do: {:error, :"0xE605"}

  defp check_skill_refusal_slots(envelope, rw) do
    has_slots? = has_field?(envelope, :skill_refusals) or has_field?(rw, :skill_refusals)

    if not has_slots? do
      :ok
    else
      slots =
        if has_field?(envelope, :skill_refusals),
          do: field(envelope, :skill_refusals),
          else: field(rw, :skill_refusals)

      if is_list(slots) and slots != [] and
           Enum.all?(slots, fn code ->
             is_integer(code) and not is_boolean(code) and code in 0xE000..0xEFFF and
               code not in @forbidden_skill_refusal_slots
           end) do
        :ok
      else
        {:error, :"0xE605"}
      end
    end
  end

  defp check_mcp_pin_guard(envelope) do
    pin = field(envelope, :mcp_pin)

    descriptor =
      if is_map(pin) do
        %{d_disc: field(pin, :d_disc), d_exec: field(pin, :d_exec)}
      else
        pin
      end

    case Ingress.check_mcp_pin(descriptor) do
      :ok ->
        :ok

      {:error, :"0xE840"} ->
        {:error, :"0xE840", "0xE840: MCP descriptor pin drift or malformed pin", :mcp_pin}
    end
  end

  defp check_mcp_stateless_guard(envelope) do
    sub =
      case field(envelope, :mcp_stateless) do
        %{} = m -> m
        nil -> %{}
        _ -> %{stateless: false}
      end

    stateless_flag =
      if has_field?(sub, :stateless),
        do: field(sub, :stateless),
        else: field(envelope, :stateless)

    stateless_env =
      %{stateless: stateless_flag}
      |> put_if_present(:session_id, field(sub, :session_id) || field(envelope, :session_id))
      |> put_if_present(
        :session_state,
        field(sub, :session_state) || field(envelope, :session_state)
      )
      |> put_if_present(:session, field(sub, :session) || field(envelope, :session))
      |> put_if_present(
        :ambient_session,
        field(sub, :ambient_session) || field(envelope, :ambient_session)
      )

    case Ingress.check_mcp_stateless(stateless_env) do
      :ok ->
        :ok

      {:error, :"0xE841"} ->
        {:error, :"0xE841", "0xE841: ambient session state or missing stateless flag",
         :mcp_stateless}
    end
  end

  defp check_task_transition_guard(envelope) do
    {from_raw, to_raw} =
      case field(envelope, :task_transition) do
        %{} = m -> {field(m, :from), field(m, :to)}
        nil -> {field(envelope, :from_state), field(envelope, :to_state)}
        _ -> {nil, nil}
      end

    from_atom = normalize_a2a_state(from_raw)
    to_atom = normalize_a2a_state(to_raw)

    case Ingress.check_task_transition(from_atom, to_atom) do
      :ok ->
        :ok

      {:error, :"0xE842"} ->
        {:error, :"0xE842", "0xE842: illegal A2A task FSM transition", :task_fsm}
    end
  end

  defp check_delegation_guard(envelope) do
    deleg = field(envelope, :delegation)

    {raw_edges, max_depth} =
      cond do
        is_map(deleg) ->
          {field(deleg, :edges, []), field(deleg, :max_depth)}

        has_field?(envelope, :delegation_edges) ->
          {field(envelope, :delegation_edges), field(envelope, :max_delegation_depth)}

        true ->
          {[], field(envelope, :max_delegation_depth)}
      end

    edges = normalize_delegation_edges(raw_edges)
    opts = if is_nil(max_depth), do: [], else: [max_depth: max_depth]

    case Ingress.check_delegation(edges, opts) do
      :ok ->
        :ok

      {:error, :"0xE843"} ->
        {:error, :"0xE843", "0xE843: delegation cycle or malformed edge", :a2a_delegation}

      {:error, :"0xE844"} ->
        {:error, :"0xE844", "0xE844: delegation chain exceeded maxDepth", :a2a_delegation}
    end
  end

  defp check_quarantine_obs_guard(envelope) do
    obs = field(envelope, :quarantine_obs)

    obs_norm =
      if is_map(obs) do
        %{
          verified: field(obs, :verified),
          quarantine_status: normalize_quarantine_status(field(obs, :quarantine_status)),
          digest: field(obs, :digest),
          payload: field(obs, :payload)
        }
      else
        obs
      end

    case Ingress.check_quarantine_obs(obs_norm) do
      :ok ->
        :ok

      {:error, :"0xE845"} ->
        {:error, :"0xE845", "0xE845: unverified or tampered quarantine observation",
         :quarantine_obs}
    end
  end

  defp check_a2a_attestation_guard(envelope) do
    att = field(envelope, :attestation)
    min_ver = field(envelope, :min_protocol_version, "1.0.0")

    att_norm =
      if is_map(att) do
        %{
          peer_id: field(att, :peer_id),
          attested: field(att, :attested),
          attestation_digest: field(att, :attestation_digest),
          protocol_version: field(att, :protocol_version)
        }
        |> put_if_present(:ttl_ms, field(att, :ttl_ms))
        |> put_if_present(:expires_at_ms, field(att, :expires_at_ms))
      else
        att
      end

    opts =
      case field(envelope, :now_ms) do
        now_ms when is_integer(now_ms) -> [now_ms: now_ms]
        _ -> []
      end

    case Ingress.check_a2a_guard(att_norm, min_ver, opts) do
      :ok ->
        :ok

      {:error, :"0xE846"} ->
        {:error, :"0xE846", "0xE846: peer attestation invalid or protocol downgraded",
         :a2a_guard}
    end
  end

  defp check_affordance_guard(envelope) do
    aff = field(envelope, :affordance)

    if is_map(aff) do
      pinned = field(aff, :pinned)
      presented = field(aff, :presented)
      task_state = normalize_a2a_state(field(aff, :task_state))

      case Ingress.check_affordance(pinned, %{presented: presented, task_state: task_state}) do
        :ok ->
          :ok

        {:error, :"0xE847"} ->
          {:error, :"0xE847", "0xE847: affordance divergence or post-terminal mutation",
           :mcp_affordance}
      end
    else
      {:error, :"0xE847", "0xE847: missing or malformed affordance descriptor", :mcp_affordance}
    end
  end

  defp check_fiduciary_guard(envelope, roster) do
    fid = field(envelope, :fiduciary)

    fid_req =
      if is_map(fid) do
        %{
          actor_uri: field(fid, :actor_uri),
          irreducible?: field_any(fid, [:irreducible?, :irreducible], true),
          bonded?: field_any(fid, [:bonded?, :bonded], false)
        }
      else
        fid
      end

    case check_fiduciary_actuator(fid_req, roster) do
      {:ok, _actor} ->
        :ok

      {:error, {:"0xE84A", reason}} ->
        {:error, :"0xE84A", "0xE84A: #{reason}", :fiduciary_actuator}
    end
  end

  defp check_admit_call_guard(envelope, idempotency_store) do
    call_req = %{
      protocol: field(envelope, :protocol),
      method: field(envelope, :method),
      gleif_elf: field(envelope, :gleif_elf),
      powl2_step: field(envelope, :powl2_step),
      enabled_frontier: field(envelope, :enabled_frontier, []),
      idempotency_key: field(envelope, :idempotency_key),
      payload: field(envelope, :payload, %{}),
      contains_g_vault_triples: field(envelope, :contains_g_vault_triples, false),
      uses_pubsub_notifier: field(envelope, :uses_pubsub_notifier, false)
    }

    case admit_call(call_req, idempotency_store) do
      {:ok, admitted, next_store} ->
        {:ok, admitted, next_store}

      {:error, :"0xE885"} ->
        {:error, :"0xE885", "0xE885: GLEIF ELF bulkhead violation", :gleif_elf}

      {:error, :"0xE896"} ->
        {:error, :"0xE896", "0xE896: idempotency key payload conflict", :idempotency}

      {:error, :"0xE898"} ->
        {:error, :"0xE898", "0xE898: protocol, pubsub, or POWL2 frontier violation", :protocol_powl2}

      {:error, :"0xE882"} ->
        {:error, :"0xE882", "0xE882: invalid ni:///sha-512; idempotency key", :idempotency}

      {:error, :pccf_len_vault_spill} ->
        {:error, :pccf_len_vault_spill, "pccf_len_vault_spill: G_VAULT egress refused", :g_vault}
    end
  end

  # -- Helpers ---------------------------------------------------------------

  defp fetch_unique_key(map, atom_key, default) when is_map(map) and is_atom(atom_key) do
    str_key = Atom.to_string(atom_key)

    case {Map.fetch(map, atom_key), Map.fetch(map, str_key)} do
      {{:ok, val}, :error} -> {:ok, val}
      {:error, {:ok, val}} -> {:ok, val}
      {:error, :error} -> {:ok, default}
      {{:ok, _atom_val}, {:ok, _str_val}} -> {:error, :conflicting_dual_key}
    end
  end

  defp fetch_state_map(state, atom_key, default) do
    case fetch_unique_key(state, atom_key, default) do
      {:ok, nil} ->
        {:ok, default}

      {:ok, val} when is_map(val) ->
        {:ok, val}

      {:ok, _other} ->
        {:error, :"0xE898", "0xE898: state.#{atom_key} must be a map", :envelope_shape}

      {:error, :conflicting_dual_key} ->
        {:error, :"0xE898", "0xE898: conflicting atom/string keys for state.#{atom_key}",
         :dual_key_conflict}
    end
  end

  defp fetch_state_roster(state, default) do
    case fetch_unique_key(state, :charter_roster, default) do
      {:ok, nil} ->
        {:ok, default}

      {:ok, roster} when is_list(roster) or is_struct(roster, MapSet) ->
        {:ok, roster}

      {:ok, _other} ->
        {:error, :"0xE898", "0xE898: state.charter_roster must be a list or MapSet",
         :envelope_shape}

      {:error, :conflicting_dual_key} ->
        {:error, :"0xE898", "0xE898: conflicting atom/string keys for state.charter_roster",
         :dual_key_conflict}
    end
  end

  defp check_envelope_dual_keys(envelope) when is_map(envelope) do
    cond do
      has_dual_key_collision?(envelope) ->
        {:error, :"0xE898", "0xE898: conflicting atom/string keys in envelope", :dual_key_conflict}

      Enum.any?(@envelope_control_submap_keys, fn key ->
        sub =
          case fetch_unique_key(envelope, key, nil) do
            {:ok, val} -> val
            {:error, :conflicting_dual_key} -> :__conflicting_dual_key__
          end

        is_map(sub) and has_dual_key_collision?(sub)
      end) ->
        {:error, :"0xE898", "0xE898: conflicting atom/string keys in envelope sub-map",
         :dual_key_conflict}

      true ->
        :ok
    end
  end

  defp has_dual_key_collision?(map) when is_map(map) and not is_struct(map) do
    Enum.any?(map, fn
      {k, _v} when is_atom(k) -> Map.has_key?(map, Atom.to_string(k))
      _ -> false
    end)
  end

  defp has_dual_key_collision?(_other), do: false

  defp field(map, atom_key, default \\ nil) when is_map(map) and is_atom(atom_key) do
    case fetch_unique_key(map, atom_key, default) do
      {:ok, val} -> val
      {:error, :conflicting_dual_key} -> :__conflicting_dual_key__
    end
  end

  defp has_field?(map, atom_key) when is_map(map) and is_atom(atom_key) do
    Map.has_key?(map, atom_key) or Map.has_key?(map, Atom.to_string(atom_key))
  end

  defp field_any(map, keys, default) when is_map(map) and is_list(keys) do
    matches =
      Enum.flat_map(keys, fn key ->
        str_key = Atom.to_string(key)
        atom_match = if Map.has_key?(map, key), do: [Map.fetch!(map, key)], else: []
        str_match = if Map.has_key?(map, str_key), do: [Map.fetch!(map, str_key)], else: []
        atom_match ++ str_match
      end)

    case matches do
      [] -> default
      [single] -> single
      [_ | _] -> :__conflicting_dual_key__
    end
  end

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, val), do: Map.put(map, key, val)

  defp extract_lease_id(envelope) do
    case field(envelope, :lease) do
      %{} = lease -> field(lease, :lease_id)
      _ -> nil
    end
  end

  defp normalize_graph_reader(:ash_graphlaw), do: :ash_graphlaw
  defp normalize_graph_reader("ash_graphlaw"), do: :ash_graphlaw
  defp normalize_graph_reader(other) when is_atom(other), do: other
  defp normalize_graph_reader(_other), do: :external_reader

  defp normalize_graph(g) when g in [:G_TBOX, :G_CHARTER, :G_TELEMETRY, :G_DESIGN, :G_VERDICT, :G_QUARANTINE],
    do: g

  defp normalize_graph(g) when is_binary(g), do: Map.get(@graph_string_map, g, :unknown_graph)
  defp normalize_graph(_other), do: :unknown_graph

  defp normalize_a2a_state(s) when s in @a2a_states, do: s
  defp normalize_a2a_state(s) when is_binary(s), do: Map.get(@a2a_state_string_map, s, :__unknown_state__)
  defp normalize_a2a_state(_other), do: :__unknown_state__

  defp normalize_quarantine_status(:admitted), do: :admitted
  defp normalize_quarantine_status("admitted"), do: :admitted
  defp normalize_quarantine_status(_other), do: :quarantined

  defp normalize_elicitation_kind(kind), do: Map.get(@elicitation_kind_map, kind, kind)

  defp normalize_delegation_edges(edges) when is_list(edges) do
    Enum.map(edges, fn
      {from, to} -> {from, to}
      [from, to] -> {from, to}
      %{"from" => from, "to" => to} -> {from, to}
      %{from: from, to: to} -> {from, to}
      other -> other
    end)
  end

  defp normalize_delegation_edges(other), do: other

  defp contains_injected_secret?(value) when is_binary(value) do
    Enum.any?(@secret_token_patterns, &Regex.match?(&1, value))
  end

  defp contains_injected_secret?(value) when is_map(value) do
    Enum.any?(value, fn {k, v} ->
      secret_path_entry?(k, v) or contains_injected_secret?(k) or contains_injected_secret?(v)
    end)
  end

  defp contains_injected_secret?(value) when is_list(value) do
    Enum.any?(value, &contains_injected_secret?/1)
  end

  defp contains_injected_secret?(value) when is_tuple(value) do
    value |> Tuple.to_list() |> Enum.any?(&contains_injected_secret?/1)
  end

  defp contains_injected_secret?(_value), do: false

  defp secret_path_entry?(key, value)
       when key in @secret_path_keys and is_binary(value) do
    Regex.match?(@secret_path_regex, value)
  end

  defp secret_path_entry?(_key, _value), do: false

  defp envelope_sha512(admissible?, code, stage, lease_id, idem_key, detail) do
    bytes =
      :erlang.term_to_binary(
        {admissible?, to_string(code), to_string(stage), lease_id, idem_key, to_string(detail)},
        [:deterministic]
      )

    "sha512:" <> Base.encode16(:crypto.hash(:sha512, bytes), case: :lower)
  end
end
