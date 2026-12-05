# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Lake.AuthorityWall do
  @moduledoc """
  Two-Stage Semantic Data Lake authority ceiling enforcement.

  Enforces the hard boundary between Stage 2 (immutable SELECT-only QLever lake)
  and Stage 1 (bounded GraphLaw/Ash working-set admission and actuation):

    * **Stage 2 (`:stage2`)** is strictly limited to `[:select, :slice]`.
      Every mutating or consequential operation (`:construct`, `:admit`,
      `:update`, `:do`, or any unknown operation) is refused fail-closed.
      Admitted Stage 2 operations carry `standing: :candidate`,
      `authority: :none`, and `consequence: :observe`.

    * **Stage 1 (`:stage1`)** enforces the strict ordered progression
      `SELECT -> CONSTRUCT -> ADMIT -> DO` (`[:select, :construct, :admit, :do]`)
      strictly behind a valid `BRCE` grant (with non-model authority source,
      durable `outbox_anchor`, active state, and unexpired lease).
  """

  @stage2_allowed_ops [:select, :slice]
  @stage2_refused_ops [:construct, :admit, :update, :do]
  @stage1_pipeline [:select, :construct, :admit, :do]
  @valid_brce_sources [:authority_broker, :transport_verified, :brce_lease]
  @forbidden_brce_sources [:model, :llm, :none, nil]

  @type stage :: :stage1 | :stage2
  @type operation :: :select | :slice | :construct | :admit | :update | :do | atom()
  @type refusal :: {:error, %{code: atom(), detail: map()}}
  @type decision :: {:ok, map()}

  defmodule Pipeline do
    @moduledoc """
    Tracks the ordered Stage 1 progression (`SELECT -> CONSTRUCT -> ADMIT -> DO`)
    under a bound BRCE grant.
    """

    @enforce_keys [:brce_grant]
    defstruct [
      :brce_grant,
      completed_phases: [],
      last_decision: nil
    ]

    @type t :: %__MODULE__{
            brce_grant: map() | nil,
            completed_phases: [atom()],
            last_decision: map() | nil
          }
  end

  @doc "Returns the operations permitted on Stage 2."
  @spec stage2_allowed_ops() :: [atom()]
  def stage2_allowed_ops, do: @stage2_allowed_ops

  @doc "Returns the explicitly refused mutating/consequential operations on Stage 2."
  @spec stage2_refused_ops() :: [atom()]
  def stage2_refused_ops, do: @stage2_refused_ops

  @doc "Returns the strict Stage 1 phase order: `[:select, :construct, :admit, :do]`."
  @spec stage1_pipeline() :: [atom()]
  def stage1_pipeline, do: @stage1_pipeline

  @doc "Creates a new Stage 1 pipeline bound to a BRCE grant."
  @spec new_pipeline(map() | nil) :: Pipeline.t()
  def new_pipeline(brce_grant) do
    %Pipeline{brce_grant: brce_grant, completed_phases: []}
  end

  @doc """
  Advances a Stage 1 `Pipeline` by one phase, enforcing both the strict
  `SELECT -> CONSTRUCT -> ADMIT -> DO` order and the bound BRCE grant.
  """
  @spec advance(Pipeline.t(), operation(), keyword()) :: {:ok, Pipeline.t()} | refusal()
  def advance(%Pipeline{} = pipeline, operation, opts \\ []) when is_list(opts) do
    check_opts =
      opts
      |> Keyword.put(:brce_grant, pipeline.brce_grant)
      |> Keyword.put(:completed_phases, pipeline.completed_phases)

    case authorize(:stage1, operation, check_opts) do
      {:ok, decision} ->
        completed =
          if operation in pipeline.completed_phases do
            pipeline.completed_phases
          else
            pipeline.completed_phases ++ [operation]
          end

        {:ok, %Pipeline{pipeline | completed_phases: completed, last_decision: decision}}

      {:error, _} = refusal ->
        refusal
    end
  end

  @doc """
  Authorizes an `operation` on `stage` (`:stage1` or `:stage2`).

  For `:stage2`, only `:select` and `:slice` are permitted; `:construct`,
  `:admit`, `:update`, `:do`, and any other operation are refused.

  For `:stage1`, the operation must be in `[:select, :construct, :admit, :do]`,
  must satisfy the strict `SELECT -> CONSTRUCT -> ADMIT -> DO` prerequisite
  phases via `opts[:completed_phases]`, and must present a valid `opts[:brce_grant]`.
  """
  @spec authorize(stage() | term(), operation(), keyword() | map()) :: decision() | refusal()
  def authorize(stage, operation, opts \\ [])

  def authorize(:stage2, operation, _opts) when operation in @stage2_allowed_ops do
    {:ok,
     %{
       stage: :stage2,
       operation: operation,
       standing: :candidate,
       authority: :none,
       consequence: :observe
     }}
  end

  def authorize(:stage2, operation, _opts) when operation in @stage2_refused_ops do
    refuse(:stage2_authority_ceiling_violation, %{
      stage: :stage2,
      operation: operation,
      allowed: @stage2_allowed_ops,
      broken_term: :R_missing_authority
    })
  end

  def authorize(:stage2, operation, _opts) do
    refuse(:stage2_unknown_operation, %{
      stage: :stage2,
      operation: operation,
      allowed: @stage2_allowed_ops,
      broken_term: :R_missing_authority
    })
  end

  def authorize(:stage1, operation, opts) when is_list(opts) do
    authorize(:stage1, operation, Map.new(opts))
  end

  def authorize(:stage1, operation, opts) when is_map(opts) do
    now = Map.get(opts, :now, DateTime.utc_now())
    completed = Map.get(opts, :completed_phases, [])
    grant = Map.get(opts, :brce_grant)

    with :ok <- validate_stage1_operation(operation),
         :ok <- validate_brce_grant(grant, operation, now),
         :ok <- validate_phase_order(operation, completed) do
      {:ok,
       %{
         stage: :stage1,
         operation: operation,
         grant_id: Map.get(grant, :grant_id),
         principal: Map.get(grant, :principal),
         source: Map.get(grant, :source),
         outbox_anchor: Map.get(grant, :outbox_anchor),
         consequence: stage1_consequence(operation),
         standing: stage1_standing(operation)
       }}
    end
  end

  def authorize(stage, operation, _opts) do
    refuse(:unknown_stage, %{
      stage: stage,
      operation: operation,
      allowed_stages: [:stage1, :stage2],
      broken_term: :R_missing_authority
    })
  end

  @doc "Convenience wrapper for `authorize(:stage2, operation, opts)`."
  @spec authorize_stage2(operation(), keyword() | map()) :: decision() | refusal()
  def authorize_stage2(operation, opts \\ []), do: authorize(:stage2, operation, opts)

  @doc "Convenience wrapper for `authorize(:stage1, operation, opts)`."
  @spec authorize_stage1(operation(), keyword() | map()) :: decision() | refusal()
  def authorize_stage1(operation, opts \\ []), do: authorize(:stage1, operation, opts)

  # --- Private helpers ---

  defp validate_stage1_operation(operation) when operation in @stage1_pipeline, do: :ok

  defp validate_stage1_operation(operation) do
    refuse(:stage1_unknown_operation, %{
      stage: :stage1,
      operation: operation,
      allowed: @stage1_pipeline,
      broken_term: :mu_on_O
    })
  end

  defp validate_brce_grant(nil, operation, _now) do
    refuse(:brce_grant_required, %{
      stage: :stage1,
      operation: operation,
      broken_term: :R_missing_authority
    })
  end

  defp validate_brce_grant(grant, operation, _now) when not is_map(grant) do
    refuse(:brce_grant_malformed, %{
      stage: :stage1,
      operation: operation,
      broken_term: :R_missing_authority
    })
  end

  defp validate_brce_grant(grant, operation, now) do
    source = Map.get(grant, :source)
    grant_id = Map.get(grant, :grant_id)
    principal = Map.get(grant, :principal)
    outbox_anchor = Map.get(grant, :outbox_anchor)
    state = Map.get(grant, :state, :active)
    expires_at = Map.get(grant, :expires_at)
    allowed_ops = Map.get(grant, :allowed_ops)

    cond do
      source in @forbidden_brce_sources or source not in @valid_brce_sources ->
        refuse(:brce_grant_invalid_source, %{
          stage: :stage1,
          operation: operation,
          source: source,
          allowed_sources: @valid_brce_sources,
          broken_term: :R_missing_authority
        })

      not non_empty_string?(grant_id) ->
        refuse(:brce_grant_missing_identity, %{
          stage: :stage1,
          operation: operation,
          missing: :grant_id,
          broken_term: :R_missing_identity
        })

      not valid_principal?(principal) ->
        refuse(:brce_grant_missing_principal, %{
          stage: :stage1,
          operation: operation,
          missing: :principal,
          broken_term: :R_missing_authority
        })

      not non_empty_string?(outbox_anchor) ->
        refuse(:brce_grant_missing_outbox_anchor, %{
          stage: :stage1,
          operation: operation,
          missing: :outbox_anchor,
          broken_term: :R_missing_consequence
        })

      state != :active ->
        refuse(:brce_grant_inactive, %{
          stage: :stage1,
          operation: operation,
          state: state,
          broken_term: :R_missing_authority
        })

      expired?(expires_at, now) ->
        refuse(:brce_grant_expired, %{
          stage: :stage1,
          operation: operation,
          expires_at: expires_at,
          now: now,
          broken_term: :R_missing_authority
        })

      is_list(allowed_ops) and operation not in allowed_ops ->
        refuse(:brce_grant_scope_exceeded, %{
          stage: :stage1,
          operation: operation,
          allowed_ops: allowed_ops,
          broken_term: :R_missing_authority
        })

      true ->
        :ok
    end
  end

  defp validate_phase_order(operation, completed) when is_list(completed) do
    required = required_prior_phases(operation)
    missing = Enum.reject(required, &(&1 in completed))

    if missing == [] do
      :ok
    else
      refuse(:stage1_phase_order_violation, %{
        stage: :stage1,
        operation: operation,
        required_phases: required,
        completed_phases: completed,
        missing_phases: missing,
        broken_term: :mu_on_O
      })
    end
  end

  defp validate_phase_order(operation, completed) do
    refuse(:stage1_phase_order_violation, %{
      stage: :stage1,
      operation: operation,
      required_phases: required_prior_phases(operation),
      completed_phases: completed,
      broken_term: :mu_on_O
    })
  end

  defp required_prior_phases(:select), do: []
  defp required_prior_phases(:construct), do: [:select]
  defp required_prior_phases(:admit), do: [:select, :construct]
  defp required_prior_phases(:do), do: [:select, :construct, :admit]

  defp stage1_consequence(:select), do: :observe
  defp stage1_consequence(:construct), do: :derive
  defp stage1_consequence(:admit), do: :admit
  defp stage1_consequence(:do), do: :actuate

  defp stage1_standing(:select), do: :candidate
  defp stage1_standing(:construct), do: :candidate
  defp stage1_standing(:admit), do: :admitted
  defp stage1_standing(:do), do: :actuated

  defp non_empty_string?(val), do: is_binary(val) and byte_size(String.trim(val)) > 0

  defp valid_principal?(val) when is_binary(val), do: non_empty_string?(val)
  defp valid_principal?(%{id: id}), do: non_empty_string?(id)
  defp valid_principal?(_), do: false

  defp expired?(nil, _now), do: false

  defp expired?(%DateTime{} = expires_at, %DateTime{} = now) do
    DateTime.compare(expires_at, now) != :gt
  end

  defp expired?(_invalid, _now), do: true

  defp refuse(code, detail) do
    {:error, %{code: code, detail: detail}}
  end
end
