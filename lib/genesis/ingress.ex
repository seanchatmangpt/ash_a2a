# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.Ingress do
  @moduledoc """
  The one production Genesis ingress surface (band `0xE840-0xE844` and
  `0xE801`, RFC-L1BB-0005): thin delegation onto the four Genesis refusal
  modules, with no duplicated admission logic.

  | Ingress function        | Law                                    | Refusal module                                            |
  |-------------------------|----------------------------------------|-----------------------------------------------------------|
  | `check_mcp_pin/1`       | pin immutability (`0xE840`)            | `AshA2A.Genesis.McpPin`                                   |
  | `check_affordance/2`    | divergence / post-terminal (`0xE847`)  | `AshA2A.Genesis.McpAffordance`                            |
  | `check_delegation/2`    | acyclicity + depth ceiling (`0xE843`/`0xE844`) | `AshA2A.Genesis.A2aDelegation`                     |
  | `quarantine/1`+`record/2` | uncertified heuristic output (`0xE801`) | `AshA2A.Genesis.HeuristicQuarantine`                    |
  | `check_proof_envelope/1` | PccfV2 fixed envelope bound (0xE549 semantics as the `:pccf_len_*` atom family) | this module (pure length law) |

  Every function here is a thin pure delegation: the verdict (including the
  exact typed refusal tuples `{:error, :"0xE840"}`, `{:error, :"0xE847"}`,
  `{:error, :"0xE843"}`, `{:error, :"0xE844"}`, `{:error, :"0xE801"}`, and the
  `:pccf_len_*` family `{:error, :pccf_len_not_768}` /
  `{:error, :pccf_len_vault_spill}` / `{:error, :pccf_len_not_binary}`) is
  minted by the owning refusal module, never re-implemented in the ingress.
  Each refusal class is provable through this surface — a caller that never
  touches a `Genesis.*` module directly still gets the exact tuples.

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O, no sleeps.
  """

  @moduledoc since: "26.12.13"

  alias AshA2A.Genesis.{
    A2aDelegation,
    HeuristicQuarantine,
    McpAffordance,
    McpPin,
    ProtocolGuards
  }

  @typedoc """
  The closed Genesis refusal vocabulary surfaced through the ingress: the
  union of the owning modules' typed refusal tuples.
  """
  @type refusal ::
          McpPin.pin_refusal()
          | McpAffordance.affordance_refusal()
          | A2aDelegation.cycle_refusal()
          | A2aDelegation.depth_refusal()
          | ProtocolGuards.mcp_stateless_refusal()
          | ProtocolGuards.task_fsm_refusal()
          | ProtocolGuards.quarantine_obs_refusal()
          | ProtocolGuards.a2a_guard_refusal()
          | HeuristicQuarantine.quarantine_refusal()
          | HeuristicQuarantine.malformed_proof_refusal()
          | pccf_len_refusal()

  @typedoc "The quarantine registry threaded by `record/2` and surfaced by `held/1`."
  @type quarantine_registry :: HeuristicQuarantine.registry()

  @pccfv2_bytes 768

  @typedoc """
  Typed PccfV2 envelope-bound refusal on the cross-compartment proof path
  (0xE549 semantics — the fixed 768-byte envelope law,
  `priv/ontology/sovereign/hor_oracle_cards.ttl` "0xE549: Oracle A2A proof
  boundary must enforce fixed 768-byte PccfV2 envelopes") carried as atoms in
  the existing `:pccf_len_*` family (the `AshA2A.Cgap.Bridge` idiom, e.g.
  `:pccf_len_export_not_found`). No raw hex code is minted or emitted: the
  semantics travel as registry atoms (`AshA2A.ConsequenceKernel.RefusalCodes`).
  """
  @typedoc since: "26.12.15"
  @type pccf_len_refusal ::
          {:error, :pccf_len_not_768}
          | {:error, :pccf_len_vault_spill}
          | {:error, :pccf_len_not_binary}

  @doc """
  Slot 5 (MCP) pin immutability law (`0xE840`, RW-MCP-01) through the
  ingress. Delegates to `AshA2A.Genesis.McpPin.validate/1`.

      iex> d = String.duplicate("ab", 64)
      iex> AshA2A.Genesis.Ingress.check_mcp_pin(%{d_disc: d, d_exec: d})
      :ok

      iex> d = String.duplicate("ab", 64)
      iex> AshA2A.Genesis.Ingress.check_mcp_pin(%{d_disc: d, d_exec: String.duplicate("cd", 64)})
      {:error, :"0xE840"}

  Returns `:ok` or `{:error, :"0xE840"}`.
  """
  @doc since: "26.12.13"
  @spec check_mcp_pin(term()) :: :ok | McpPin.pin_refusal()
  def check_mcp_pin(descriptor) do
    if is_map(descriptor) and is_binary(Map.get(descriptor, :d_disc)) and
         is_binary(Map.get(descriptor, :d_exec)) do
      McpPin.validate(descriptor)
    else
      {:error, :"0xE840"}
    end
  end

  @doc """
  Strict Slot 5 (MCP) RFC 6920 `ni:///sha-512;<86-char-unpadded-base64url>`
  pin immutability gate (`0xE840`). Delegates to `AshA2A.Genesis.McpPin.validate_ni/1`.
  """
  @doc since: "26.12.16"
  @spec check_mcp_pin_ni(term()) :: :ok | McpPin.pin_refusal()
  def check_mcp_pin_ni(descriptor) do
    if is_map(descriptor) and is_binary(Map.get(descriptor, :d_disc)) and
         is_binary(Map.get(descriptor, :d_exec)) do
      McpPin.validate_ni(descriptor)
    else
      {:error, :"0xE840"}
    end
  end

  @doc """
  Slot 5 (MCP) affordance/task-state law (`0xE847`, RW-MCP-05) through the
  ingress. Delegates to `AshA2A.Genesis.McpAffordance.validate/1`: the first
  argument is the pinned `td:` form (or pinned affordance-state map), the
  second carries `:presented` / `:action` and `:task_state`.

      iex> form = %{"td" => "form"}
      iex> AshA2A.Genesis.Ingress.check_affordance(form, %{presented: form, task_state: :working})
      :ok

      iex> form = %{"td" => "form"}
      iex> AshA2A.Genesis.Ingress.check_affordance(form, %{presented: %{"td" => "mutated"}, task_state: :working})
      {:error, :"0xE847"}

  A malformed second argument is refused with the same typed code (the owning
  module refuses any check lacking a `:pinned` form).
  Returns `:ok` or `{:error, :"0xE847"}`.
  """
  @doc since: "26.12.13"
  @spec check_affordance(term(), term()) :: :ok | McpAffordance.affordance_refusal()
  def check_affordance(pinned, %{presented: presented, task_state: task_state} = request)
      when is_map(pinned) and not is_map_key(request, :pinned) and
             not is_map_key(request, :pinned_affordances) do
    McpAffordance.validate(%{pinned: pinned, presented: presented, task_state: task_state})
  end

  def check_affordance(pinned_affordances, %{action: action, task_state: task_state} = request)
      when is_map(pinned_affordances) and not is_map_key(request, :pinned) and
             not is_map_key(request, :pinned_affordances) do
    McpAffordance.validate(%{
      pinned_affordances: pinned_affordances,
      action: action,
      task_state: task_state
    })
  end

  def check_affordance(_pinned, _other), do: {:error, :"0xE847"}

  @doc """
  Slot 6 (A2A) delegation-graph law (`0xE843` acyclicity / `0xE844` depth
  ceiling, RW-A2A-04 / RW-A2A-05) through the ingress. Delegates to
  `AshA2A.Genesis.A2aDelegation.check/2`.

      iex> AshA2A.Genesis.Ingress.check_delegation([{"a", "b"}, {"b", "c"}])
      :ok

      iex> AshA2A.Genesis.Ingress.check_delegation([{"a", "b"}, {"b", "a"}])
      {:error, :"0xE843"}

  Options pass through unchanged: `:max_depth` (pos integer, default
  `#{AshA2A.Genesis.A2aDelegation.default_max_depth()}`).
  Returns `:ok`, `{:error, :"0xE843"}` on a cycle, or `{:error, :"0xE844"}`
  when the longest delegation chain exceeds the ceiling.
  """
  @doc since: "26.12.13"
  @spec check_delegation([A2aDelegation.edge()], keyword()) ::
          :ok | A2aDelegation.cycle_refusal() | A2aDelegation.depth_refusal()
  def check_delegation(edges, opts \\ []) do
    if is_list(edges) and Keyword.keyword?(opts) do
      A2aDelegation.check(edges, opts)
    else
      {:error, :"0xE843"}
    end
  end

  @doc """
  Slot 5 (MCP) stateless request guard (`0xE841`, `CAP-MCP-STATELESS`) through
  the ingress. Delegates to `AshA2A.Genesis.ProtocolGuards.check_mcp_stateless/1`.
  """
  @doc since: "26.12.22"
  @spec check_mcp_stateless(term()) :: :ok | ProtocolGuards.mcp_stateless_refusal()
  def check_mcp_stateless(envelope) do
    if is_map(envelope) and Map.get(envelope, :stateless) == true do
      ProtocolGuards.check_mcp_stateless(envelope)
    else
      {:error, :"0xE841"}
    end
  end

  @doc """
  Slot 6 (A2A) task FSM transition guard (`0xE842`, `CAP-A2A-TASK-FSM`) through
  the ingress. Delegates to `AshA2A.Genesis.ProtocolGuards.check_task_transition/2`.
  """
  @doc since: "26.12.22"
  @spec check_task_transition(term(), term()) :: :ok | ProtocolGuards.task_fsm_refusal()
  def check_task_transition(from, to) do
    if is_atom(from) and not is_nil(from) and is_atom(to) and not is_nil(to) do
      ProtocolGuards.check_task_transition(from, to)
    else
      {:error, :"0xE842"}
    end
  end

  @doc """
  Slot 6 (A2A) quarantine observation guard (`0xE845`, `CAP-QUARANTINE-OBS`)
  through the ingress. Delegates to `AshA2A.Genesis.ProtocolGuards.check_quarantine_obs/1`.
  """
  @doc since: "26.12.22"
  @spec check_quarantine_obs(term()) :: :ok | ProtocolGuards.quarantine_obs_refusal()
  def check_quarantine_obs(obs) do
    if is_map(obs) and Map.get(obs, :verified) == true and
         Map.get(obs, :quarantine_status) == :admitted and
         is_binary(Map.get(obs, :digest)) do
      ProtocolGuards.check_quarantine_obs(obs)
    else
      {:error, :"0xE845"}
    end
  end

  @doc """
  Slot 6 (A2A) peer attestation and protocol version guard (`0xE846`) through
  the ingress. Delegates to `check_a2a_guard/3` for binary `min_version`, or
  `AshA2A.Genesis.ProtocolGuards.check_a2a_guard/2` for keyword options.
  """
  @doc since: "26.12.22"
  @spec check_a2a_guard(term(), String.t() | keyword()) ::
          :ok | ProtocolGuards.a2a_guard_refusal()
  def check_a2a_guard(attestation, min_version_or_opts \\ "1.0.0")

  def check_a2a_guard(attestation, opts) when is_map(attestation) and is_list(opts) do
    if Keyword.keyword?(opts) do
      ProtocolGuards.check_a2a_guard(attestation, opts)
    else
      {:error, :"0xE846"}
    end
  end

  def check_a2a_guard(attestation, min_version) do
    if is_map(attestation) and is_binary(min_version) do
      check_a2a_guard(attestation, min_version, [])
    else
      {:error, :"0xE846"}
    end
  end

  @doc """
  Slot 6 (A2A) peer attestation and protocol version guard (`0xE846`) with
  options through the ingress. Delegates to
  `AshA2A.Genesis.ProtocolGuards.check_a2a_guard/3`.
  """
  @doc since: "26.12.26"
  @spec check_a2a_guard(term(), String.t(), keyword()) ::
          :ok | ProtocolGuards.a2a_guard_refusal()
  def check_a2a_guard(attestation, min_version, opts)
      when is_map(attestation) and is_binary(min_version) and is_list(opts) do
    ProtocolGuards.check_a2a_guard(attestation, min_version, opts)
  end

  def check_a2a_guard(_attestation, _min_version, _opts), do: {:error, :"0xE846"}

  @doc """
  The PccfV2 envelope bound on the ingress cross-compartment proof path
  (0xE549 semantics as `:pccf_len_*` atoms): EXACTLY `#{@pccfv2_bytes}` bytes
  admits `:ok`. Any envelope shorter than `#{@pccfv2_bytes}` bytes (767 and
  below) refuses `{:error, :pccf_len_not_768}`; any envelope that spills past
  the fixed boundary — 769 bytes and up, including vault-shaped overflow (a
  well-formed `#{@pccfv2_bytes}`-byte envelope prefix followed by vault spill
  bytes) — refuses `{:error, :pccf_len_vault_spill}`. Non-binary input refuses
  `{:error, :pccf_len_not_binary}`: fail-closed, never raised on.

  The law is value-exact, not shape-exact: one byte short and one byte over
  are both refusals, so the bound cannot be relaxed without failing the court.

  ### Examples

      iex> AshA2A.Genesis.Ingress.check_proof_envelope(String.duplicate("x", 768))
      :ok

      iex> AshA2A.Genesis.Ingress.check_proof_envelope(String.duplicate("x", 767))
      {:error, :pccf_len_not_768}

      iex> AshA2A.Genesis.Ingress.check_proof_envelope(<<0::size(6152)>>)
      {:error, :pccf_len_vault_spill}

      iex> AshA2A.Genesis.Ingress.check_proof_envelope(42)
      {:error, :pccf_len_not_binary}

  Returns `:ok` or a `t:pccf_len_refusal/0`.
  """
  @doc since: "26.12.15"
  @spec check_proof_envelope(term()) :: :ok | pccf_len_refusal()
  def check_proof_envelope(bytes) when is_binary(bytes) and byte_size(bytes) == @pccfv2_bytes,
    do: :ok

  def check_proof_envelope(bytes) when is_binary(bytes) and byte_size(bytes) > @pccfv2_bytes,
    do: {:error, :pccf_len_vault_spill}

  def check_proof_envelope(bytes) when is_binary(bytes), do: {:error, :pccf_len_not_768}

  def check_proof_envelope(_other), do: {:error, :pccf_len_not_binary}

  @doc """
  The quarantine law (`0xE801`, CACP RW-12 / ARD-INV-12) through the ingress:
  certifies one heuristic output by delegating to
  `AshA2A.Genesis.HeuristicQuarantine.admit/1`.

      iex> proof = "sha512:" <> String.duplicate("ab", 64)
      iex> {:admit, output} = AshA2A.Genesis.Ingress.quarantine(%{earl_outcome: :passed, proof_digest: proof})
      iex> output[:earl_outcome]
      :passed

      iex> AshA2A.Genesis.Ingress.quarantine(%{earl_outcome: :untested})
      {:error, :"0xE801"}

  Returns `{:admit, output}`, `{:error, :"0xE801"}`, or
  `{:error, {:"0xE801", {:malformed_proof_digest, digest}}}`. A refused
  output is HELD, never silently dropped: thread it through `record/2`.

  This is also the cross-compartment proof path: an output presenting a
  `:proof_envelope` (the PccfV2 binary proof a cross-compartment peer hands
  over) is first bound-checked by `check_proof_envelope/1` — exactly 768
  bytes admits on to the certification law; a 767-byte, 769-byte, or
  vault-shaped-overflow envelope refuses typed (`:pccf_len_not_768` /
  `:pccf_len_vault_spill`) BEFORE certification is even attempted. The
  refusal is exact-typed: a bad envelope can never be laundered into an
  `0xE801` missing-proof refusal, and an oversized envelope can never reach
  the digest path.

  Returns `{:admit, output}`, `{:error, :"0xE801"}`,
  `{:error, {:"0xE801", {:malformed_proof_digest, digest}}}`, or a
  `t:pccf_len_refusal/0`.
  """
  @doc since: "26.12.13"
  @spec quarantine(map()) ::
          {:admit, map()}
          | HeuristicQuarantine.quarantine_refusal()
          | HeuristicQuarantine.malformed_proof_refusal()
          | pccf_len_refusal()
  def quarantine(output) when is_map(output) do
    with :ok <- check_proof_envelope_keys(output) do
      HeuristicQuarantine.admit(output)
    end
  end

  def quarantine(output), do: HeuristicQuarantine.admit(output)

  defp check_proof_envelope_keys(output) do
    Enum.reduce_while([:proof_envelope, "proof_envelope"], :ok, fn key, :ok ->
      case Map.fetch(output, key) do
        :error ->
          {:cont, :ok}

        {:ok, envelope} ->
          case check_proof_envelope(envelope) do
            :ok -> {:cont, :ok}
            {:error, _reason} = refusal -> {:halt, refusal}
          end
      end
    end)
  end

  @doc """
  Records one output into the quarantine registry through the ingress
  (`admit` + `record` composition: `AshA2A.Genesis.HeuristicQuarantine.record/2`
  runs the quarantine law and holds exactly the refused outputs).

      iex> registry = AshA2A.Genesis.Ingress.record(AshA2A.Genesis.HeuristicQuarantine.empty(), %{earl_outcome: :untested})
      iex> AshA2A.Genesis.Ingress.held(registry)
      [%{earl_outcome: :untested}]

  An output that admits is never held; a refused output stays listed until it
  is promoted with a valid proof. Records run through the FULL ingress law
  (including the PccfV2 envelope bound): an output whose `:proof_envelope`
  refuses is HELD, never silently dropped. Pure: returns a new registry.
  """
  @doc since: "26.12.13"
  @spec record(quarantine_registry(), map()) :: quarantine_registry()
  def record(registry, output) do
    case quarantine(output) do
      {:admit, _output} -> registry
      {:error, _reason} -> MapSet.put(registry, output)
    end
  end

  @doc """
  The held outputs of a registry threaded through the ingress: everything the
  ingress law (the quarantine law `0xE801` plus the PccfV2 envelope bound)
  still refuses. Held outputs are never silently dropped — an output held
  only by the envelope bound stays listed here until it is promoted with a
  valid proof, so a bad envelope cannot make a held output vanish from the
  trace.
  """
  @doc since: "26.12.13"
  @spec held(quarantine_registry()) :: [map()]
  def held(registry) do
    registry
    |> MapSet.to_list()
    |> Enum.filter(&(elem(quarantine(&1), 0) != :admit))
  end
end
