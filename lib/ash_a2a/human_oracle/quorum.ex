# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HumanOracle.Quorum do
  @moduledoc """
  RFC-HOR-0001 Waves 3-5 -- k-of-n quorum reconciler and async-lease TTL law.

  Reconciles hardware-verdict records over ONE dossier digest from DISTINCT
  signer `did:` identities:

    * k distinct dids, unanimous `:approved`, one exact shared
      `dossier_digest` -> `{:ok, :attest_approved, receipt_map}`.
    * any `:rejected`/`:counter_bound` inside the k-quorum ->
      `{:error, %{outcome: :quorum_contradiction_halted, counter_bound:
      preserved}}` (the structured counter-bound is preserved verbatim).
    * fewer than k distinct dids -> `{:error, %{outcome: :quorum_unmet}}`.
    * verdicts binding different dossier digests -> contradiction, fail-closed.

  The async lease TTL is bounded to `60..604_800` seconds by
  `validate_ttl/1`; out-of-bounds or non-exact-integer TTLs are typed
  refusals (`HOR-E005` class). Lease expiry classifies to
  `:expired_denied` via `classify_outcome/2` -- zero silent auto-approval.

  Phase-0 honest signing law: receipts carry SHA-512 dossier digests only.
  This module makes NO ML-DSA hardware claims: no HSM/TEE attestation is
  performed or asserted (`hardware_hsm_present: false` always); ML-DSA-87
  appears solely as a declared target algorithm for the Phase-0 profile.
  All wall-clock quantities enter as injected exact integer UTC seconds; this
  module holds no clock.

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  @min_ttl_sec 60
  @max_ttl_sec 604_800
  @verdict_kinds [:approved, :rejected, :counter_bound]

  @oracle_receipt_domain "RFC-HOR-0001|ORACLE-RECEIPT|v1|"
  @non_attestation_domain "RFC-HOR-0001|NON-ATTESTATION|v1|"

  @typedoc "One oracle verdict record over a dossier digest."
  @type verdict :: %{
          required(:did) => String.t(),
          required(:verdict) => :approved | :rejected | :counter_bound,
          required(:dossier_digest) => String.t(),
          optional(:counter_bound) => term()
        }

  @doc """
  Reconciles k-of-n oracle verdicts over the exact same dossier digest.

  `opts[:k]` defaults to 2. Verdicts must be a list of maps carrying
  `:did` (non-empty binary), `:verdict` in
  `[:approved, :rejected, :counter_bound]`, and `:dossier_digest`
  (non-empty binary). If `opts[:ttl_sec]` is present it is validated by
  `validate_ttl/1`.

      iex> dni = "ni:///sha-512;" <> String.duplicate("A", 86)
      iex> verdicts = [
      ...>   %{did: "did:key:z6MkhA", verdict: :approved, dossier_digest: dni},
      ...>   %{did: "did:key:z6MkhB", verdict: :approved, dossier_digest: dni}
      ...> ]
      iex> {:ok, outcome, receipt} = AshA2A.HumanOracle.Quorum.reconcile(verdicts, k: 2)
      iex> {outcome, receipt.hardware_hsm_present, receipt.lease_epoch_delta}
      {:attest_approved, false, 1}

  A single signer counted twice collapses to one distinct did: quorum unmet.

      iex> dni = "ni:///sha-512;" <> String.duplicate("A", 86)
      iex> single = [%{did: "did:key:z6MkhA", verdict: :approved, dossier_digest: dni}]
      iex> {:error, refusal} = AshA2A.HumanOracle.Quorum.reconcile(single, k: 2)
      iex> {refusal.outcome, refusal.distinct_signer_dids, refusal.quorum_required_k}
      {:quorum_unmet, 1, 2}

  """
  @doc since: "26.12.15"
  @spec reconcile(term(), keyword()) ::
          {:ok, :attest_approved, map()} | {:error, map()}
  def reconcile(verdicts, opts \\ [])

  def reconcile(verdicts, opts) when is_list(verdicts) and is_list(opts) do
    k = Keyword.get(opts, :k, 2)

    with :ok <- validate_k(k),
         :ok <- validate_ttl_opt(opts),
         :ok <- validate_verdicts(verdicts),
         {:ok, digest} <- common_digest(verdicts),
         {:ok, quorum, _distinct_count} <- take_quorum(verdicts, k) do
      case Enum.split_with(quorum, &(&1.verdict == :approved)) do
        {approved, []} -> {:ok, :attest_approved, receipt(digest, k, approved)}
        {_approved, blockers} -> {:error, contradiction(blockers)}
      end
    end
  end

  def reconcile(_verdicts, _opts) do
    {:error, %{outcome: :quorum_unmet, reason: :verdicts_not_a_list, lease_epoch_delta: 0}}
  end

  @doc """
  Validates the async lease TTL bounds `[#{@min_ttl_sec}..#{@max_ttl_sec}]`.

      iex> AshA2A.HumanOracle.Quorum.validate_ttl(604_800)
      :ok
      iex> {:error, refusal} = AshA2A.HumanOracle.Quorum.validate_ttl(604_801)
      iex> {refusal.code, refusal.field, refusal.reason}
      {:hor_e005, :ttl_sec, :ttl_out_of_bounds}

  """
  @doc since: "26.12.15"
  @spec validate_ttl(term()) :: :ok | {:error, map()}
  def validate_ttl(ttl) when is_integer(ttl) and ttl >= @min_ttl_sec and ttl <= @max_ttl_sec, do: :ok
  def validate_ttl(ttl) when is_float(ttl),
    do: {:error, ttl_refusal(:ttl_sec, :float_forbidden)}

  def validate_ttl(ttl) when is_integer(ttl),
    do: {:error, ttl_refusal(:ttl_sec, :ttl_out_of_bounds)}

  def validate_ttl(_ttl), do: {:error, ttl_refusal(:ttl_sec, :not_exact_integer)}

  @doc """
  Classifies the terminal async-lease outcome for a dispatch instant.

  `opts` requires `:ttl_sec` (validated) and `:evaluated_at_utc_sec` as
  injected exact integer UTC seconds. An evaluation at or after
  `dispatched_at + ttl` classifies `:expired_denied` (fail-closed, zero
  silent auto-approval); anything earlier is still parked in
  `:input_required_parked`.

      iex> AshA2A.HumanOracle.Quorum.classify_outcome(1_000, evaluated_at_utc_sec: 1_000 + 86_400, ttl_sec: 86_400)
      :expired_denied

      iex> AshA2A.HumanOracle.Quorum.classify_outcome(1_000, evaluated_at_utc_sec: 1_000 + 86_399, ttl_sec: 86_400)
      :input_required_parked

      iex> {:error, refusal} = AshA2A.HumanOracle.Quorum.classify_outcome(1_000, ttl_sec: 86_400)
      iex> {refusal.code, refusal.field, refusal.reason}
      {:hor_e005, :evaluated_at_utc_sec, :missing_required_field}

  """
  @doc since: "26.12.15"
  @spec classify_outcome(term(), keyword()) :: :expired_denied | :input_required_parked | {:error, map()}
  def classify_outcome(dispatched_at_utc_sec, opts \\ []) when is_list(opts) do
    ttl = Keyword.get(opts, :ttl_sec)
    evaluated = Keyword.get(opts, :evaluated_at_utc_sec)

    cond do
      not is_integer(dispatched_at_utc_sec) ->
        reason = if is_float(dispatched_at_utc_sec), do: :float_forbidden, else: :not_exact_integer
        {:error, ttl_refusal(:dispatched_at_utc_sec, reason)}

      not is_integer(ttl) ->
        reason = if is_float(ttl), do: :float_forbidden, else: :missing_required_field
        {:error, ttl_refusal(:ttl_sec, reason)}

      match?({:error, _}, validate_ttl(ttl)) ->
        validate_ttl(ttl)

      not is_integer(evaluated) ->
        reason = if is_float(evaluated), do: :float_forbidden, else: :missing_required_field
        {:error, ttl_refusal(:evaluated_at_utc_sec, reason)}

      evaluated - dispatched_at_utc_sec >= ttl ->
        :expired_denied

      true ->
        :input_required_parked
    end
  end

  defp validate_k(k) when is_integer(k) and k >= 1, do: :ok
  defp validate_k(_k), do: {:error, %{outcome: :quorum_unmet, reason: :invalid_k, lease_epoch_delta: 0}}

  defp validate_ttl_opt(opts) do
    if Keyword.has_key?(opts, :ttl_sec) do
      validate_ttl(Keyword.fetch!(opts, :ttl_sec))
    else
      :ok
    end
  end

  defp validate_verdicts(verdicts) do
    valid? =
      verdicts != [] and
        Enum.all?(verdicts, fn v ->
          is_map(v) and nonempty_binary?(v[:did]) and v[:verdict] in @verdict_kinds and
            nonempty_binary?(v[:dossier_digest])
        end)

    if valid? do
      :ok
    else
      {:error, %{outcome: :quorum_unmet, reason: :invalid_verdict_shape, lease_epoch_delta: 0}}
    end
  end

  defp nonempty_binary?(v), do: is_binary(v) and byte_size(v) > 0

  defp common_digest(verdicts) do
    case verdicts |> Enum.map(& &1.dossier_digest) |> Enum.uniq() do
      [digest] ->
        {:ok, digest}

      _divergent ->
        {:error,
         %{
           outcome: :quorum_contradiction_halted,
           reason: :dossier_digest_mismatch,
           counter_bound: nil,
           domain_separator: @non_attestation_domain,
           lease_epoch_delta: 0
         }}
    end
  end

  defp take_quorum(verdicts, k) do
    distinct = Enum.uniq_by(verdicts, & &1.did)

    if length(distinct) < k do
      {:error,
       %{
         outcome: :quorum_unmet,
         reason: :distinct_dids_below_k,
         quorum_required_k: k,
         distinct_signer_dids: length(distinct),
         domain_separator: @non_attestation_domain,
         lease_epoch_delta: 0
       }}
    else
      {:ok, Enum.take(distinct, k), length(distinct)}
    end
  end

  defp contradiction(blockers) do
    bounds =
      blockers
      |> Enum.map(&Map.get(&1, :counter_bound, &1))
      |> Enum.reverse()

    counter_bound =
      case bounds do
        [only] -> only
        many -> many
      end

    %{
      outcome: :quorum_contradiction_halted,
      counter_bound: counter_bound,
      domain_separator: @non_attestation_domain,
      lease_epoch_delta: 0
    }
  end

  defp receipt(digest, k, approved) do
    %{
      outcome: :attest_approved,
      domain_separator: @oracle_receipt_domain,
      receipt_profile: "SHA-512-CHAIN-PHASE0",
      dossier_digest: digest,
      quorum_required_k: k,
      signer_dids: Enum.map(approved, & &1.did),
      hardware_hsm_present: false,
      sig_alg_target: "ML-DSA-87",
      lease_epoch_delta: 1
    }
  end

  defp ttl_refusal(field, reason) do
    %{code: :hor_e005, field: field, reason: reason}
  end
end
