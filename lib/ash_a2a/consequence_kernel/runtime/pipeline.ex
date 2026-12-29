# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Runtime.Pipeline do
  @moduledoc """
  Runtime stages of the C1 consequence boundary, the single DO path: prepare, claim, authority
  revalidation, class admission, W5 independent effect claim, applying, DO, outcome.

  The W5 `ClaimProtocol` is mandatory (fail closed): `opts` must carry `:claim_store`,
  `:claim_store_handle` and `:claim_key`, else the run is refused with
  `:independent_effect_claim_store_required` before the apply boundary. The claim moves
  claimed -> doing before DO and to completed / unknown_outcome after it.

  `:key_provider` is mandatory (fail closed with `:prepared_key_unavailable`): the prepared
  record is sealed with `PreparedEffectStore.AuthenticatedRecord` (MAC under the provider's
  key) before anything else happens, a duplicate prepare is admitted only if the stored record
  verifies, and a completed outcome is recorded with `PreparedEffectStore.complete/4`. An
  effector that raises or throws after the applying boundary is an unknown outcome
  (replay-blocking), never a success and never a retry.
  """
  alias AshA2A.ConsequenceClass
  alias AshA2A.ConsequenceKernel.{PreparedEffectStore, UnknownOutcome}

  alias AshA2A.ConsequenceKernel.Runtime.{
    StoreHandle,
    ClaimStage,
    AuthorityStage,
    ApplyingStage,
    OutcomeStage,
    PreparedDigest,
    EffectorToken
  }

  alias AshA2A.ConsequenceKernel.Claims.Protocol, as: ClaimProtocol

  @spec execute(map(), keyword()) :: {:ok, term()} | {:error, term()} | {:unknown, term()}
  def execute(p, opts) do
    store = Keyword.fetch!(opts, :store)
    handle = Keyword.fetch!(opts, :store_handle)
    s = StoreHandle.new(store, handle)
    owner = Keyword.fetch!(opts, :owner)
    a = Keyword.fetch!(opts, :authority)
    e = Keyword.fetch!(opts, :effector)

    with :ok <- require_key_provider(opts),
         {:ok, _digest} <- PreparedDigest.fetch(p),
         true <- ConsequenceClass.normalize(Map.get(p, :consequence_class)) in [:change, :external_do],
         :ok <- AuthorityStage.run(a, Keyword.fetch!(opts, :principal), p),
         :ok <- prepare(s, {store, handle}, p, opts),
         :ok <- ClaimStage.run(s, p, owner),
         {:ok, ctx} <- ClaimProtocol.claim(p, owner, opts),
         %EffectorToken{} = token <- EffectorToken.issue(p, owner),
         :ok <- ClaimProtocol.begin_do(ctx),
         :ok <- ApplyingStage.run(s, p) do
      raw = apply_effect(p, e, token)

      outcome =
        raw
        |> then(&OutcomeStage.persist(s, p, &1))
        |> record_completion(s, p, opts)
        |> after_effect(raw, p)

      case ClaimProtocol.record_outcome(ctx, outcome) do
        :ok ->
          outcome

        # The effect ran but the independent claim could not record it: the claim stays in
        # `doing` (replay-blocking), so surface an unknown outcome instead of a silent success.
        # An original unknown outcome is preserved as the nested cause.
        failure ->
          cause =
            case raw do
              {:unknown, u} -> {:claim_outcome_unrecorded, u}
              _ -> {:claim_outcome_unrecorded, failure}
            end

          {:unknown, UnknownOutcome.new(p, cause)}
      end
    else
      false -> {:error, :consequence_unclassified}
      {:error, _} = x -> x
      {:unknown, _} = x -> x
      other -> {:error, {:pipeline_refused, other}}
    end
  end

  defp require_key_provider(opts) do
    case Keyword.fetch(opts, :key_provider) do
      {:ok, provider} when is_atom(provider) and provider not in [nil, false] -> :ok
      _ -> {:error, :prepared_key_unavailable}
    end
  end

  defp prepare(s, _store, p, opts),
    do: PreparedEffectStore.prepare({s.module, s.server}, p, opts)

  # An exception or throw from the effector happens after the applying boundary: the effect may
  # or may not have happened, so it is an unknown outcome carrying the reason as evidence.
  defp apply_effect(p, e, token) do
    if Code.ensure_loaded?(e) and function_exported?(e, :apply, 2),
      do: e.apply(p, token),
      else: e.apply(p)
  rescue
    error -> {:unknown, UnknownOutcome.new(p, {:effector_exception, error})}
  catch
    kind, reason -> {:unknown, UnknownOutcome.new(p, {kind, reason})}
  end

  # A persist/completion error after the effector ran must not look retryable: an applied
  # effect with an unrecorded outcome is unknown. Effector-originated errors/unknowns pass through.
  defp after_effect({:error, reason}, {:ok, _}, p),
    do: {:unknown, UnknownOutcome.new(p, {:outcome_unrecorded, reason})}

  defp after_effect({:error, _}, {:unknown, _} = raw, _p), do: raw
  defp after_effect(outcome, _raw, _p), do: outcome

  defp record_completion({:ok, outcome} = ok, s, p, opts) do
    with {:ok, digest} <- PreparedDigest.fetch(p) do
      case PreparedEffectStore.complete({s.module, s.server}, digest, outcome, opts) do
        :ok -> ok
        other -> {:error, {:complete_failed, other}}
      end
    end
  end

  defp record_completion(other, _s, _p, _opts), do: other
end
