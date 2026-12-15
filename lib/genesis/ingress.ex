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

  Every function here is a thin pure delegation: the verdict (including the
  exact typed refusal tuples `{:error, :"0xE840"}`, `{:error, :"0xE847"}`,
  `{:error, :"0xE843"}`, `{:error, :"0xE844"}`, `{:error, :"0xE801"}`) is
  minted by the owning refusal module, never re-implemented in the ingress.
  Each refusal class is provable through this surface — a caller that never
  touches a `Genesis.*` module directly still gets the exact tuples.

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O, no sleeps.
  """

  @moduledoc since: "26.12.13"

  alias AshA2A.Genesis.{A2aDelegation, HeuristicQuarantine, McpAffordance, McpPin}

  @typedoc """
  The closed Genesis refusal vocabulary surfaced through the ingress: the
  union of the owning modules' typed refusal tuples.
  """
  @type refusal ::
          McpPin.pin_refusal()
          | McpAffordance.affordance_refusal()
          | A2aDelegation.cycle_refusal()
          | A2aDelegation.depth_refusal()
          | HeuristicQuarantine.quarantine_refusal()
          | HeuristicQuarantine.malformed_proof_refusal()

  @typedoc "The quarantine registry threaded by `record/2` and surfaced by `held/1`."
  @type quarantine_registry :: HeuristicQuarantine.registry()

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
  def check_mcp_pin(descriptor), do: McpPin.validate(descriptor)

  @doc """
  Slot 5 (MCP) affordance/task-state law (`0xE847`, RW-MCP-05) through the
  ingress. Delegates to `AshA2A.Genesis.McpAffordance.validate/1`: the first
  argument is the pinned `td:` form, the second carries `:presented` and
  `:task_state`.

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
  def check_affordance(pinned, %{presented: presented, task_state: task_state}) do
    McpAffordance.validate(%{pinned: pinned, presented: presented, task_state: task_state})
  end

  def check_affordance(_pinned, other), do: McpAffordance.validate(other)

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
  def check_delegation(edges, opts \\ []), do: A2aDelegation.check(edges, opts)

  @doc """
  The quarantine law (`0xE801`, CACP RW-12 / ARD-INV-12) through the ingress:
  certifies one heuristic output by delegating to
  `AshA2A.Genesis.HeuristicQuarantine.admit/1`.

      iex> proof = String.duplicate("ab", 64)
      iex> {:admit, output} = AshA2A.Genesis.Ingress.quarantine(%{earl_outcome: :passed, proof_digest: proof})
      iex> output[:earl_outcome]
      :passed

      iex> AshA2A.Genesis.Ingress.quarantine(%{earl_outcome: :untested})
      {:error, :"0xE801"}

  Returns `{:admit, output}`, `{:error, :"0xE801"}`, or
  `{:error, {:"0xE801", {:malformed_proof_digest, digest}}}`. A refused
  output is HELD, never silently dropped: thread it through `record/2`.
  """
  @doc since: "26.12.13"
  @spec quarantine(map()) ::
          {:admit, map()}
          | HeuristicQuarantine.quarantine_refusal()
          | HeuristicQuarantine.malformed_proof_refusal()
  def quarantine(output), do: HeuristicQuarantine.admit(output)

  @doc """
  Records one output into the quarantine registry through the ingress
  (`admit` + `record` composition: `AshA2A.Genesis.HeuristicQuarantine.record/2`
  runs the quarantine law and holds exactly the refused outputs).

      iex> registry = AshA2A.Genesis.Ingress.record(AshA2A.Genesis.HeuristicQuarantine.empty(), %{earl_outcome: :untested})
      iex> AshA2A.Genesis.Ingress.held(registry)
      [%{earl_outcome: :untested}]

  An output that admits is never held; a refused output stays listed until it
  is promoted with a valid proof. Pure: returns a new registry.
  """
  @doc since: "26.12.13"
  @spec record(quarantine_registry(), map()) :: quarantine_registry()
  def record(registry, output), do: HeuristicQuarantine.record(registry, output)

  @doc """
  The held outputs of a registry threaded through the ingress: everything the
  quarantine law (`0xE801`) still refuses. Delegates to
  `AshA2A.Genesis.HeuristicQuarantine.quarantined/1`.
  """
  @doc since: "26.12.13"
  @spec held(quarantine_registry()) :: [map()]
  def held(registry), do: HeuristicQuarantine.quarantined(registry)
end
