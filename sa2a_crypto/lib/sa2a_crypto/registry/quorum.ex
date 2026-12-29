defmodule Sa2aCrypto.Quorum do
  @moduledoc """
  k-of-n signer quorum over REGISTRY-VERIFIED signatures.

      evaluate(envelopes, message, registry, policy)
        :: {:ok, %{k, signers: [%{kid, custodian_id, tier, epoch}], custodians, tier}}
         | {:error, refusal}

  Every envelope is run through `Sa2aCrypto.verify_envelope/4`. `message` is the signed
  bytes: one binary for all envelopes, a `%{kid => bytes}` map, or a 1-arity function of
  the envelope; a list item may also be `{envelope, bytes}`. (The signed bytes embed the
  signer's `kid`, so distinct signers sign distinct bytes.) Signers only count together
  when they approved the SAME `effect_digest` (pin it with `policy.effect_digest`).
  Only `{:valid, _}` standings can count; an envelope that does not verify (bad signature,
  unknown or non-active kid, wrong audience, ...) is ignored, never counted. A claimed
  signer label carries no weight: identity is the registry `kid` reached through a
  verified signature. Counted signers are then

    * deduplicated by `kid` and by `custodian_id` (two kids of one custodian count once),
    * filtered to tier rank >= `policy.tier` (`:i1 < :i2 < :i3 < :i4`),
    * refused if the key is revoked (`:compromised`/`:destroyed`), or its
      `revocation_epoch` is greater than `policy.epoch` (key enrolled/revoked after the
      certificate's epoch), when `policy.epoch` is given,
    * restricted to `policy.signer_kids` when that allowlist (the "n") is given.

  Policy (map or keyword): `k` (required, pos int), `tier` (default `:i1`), `audience`
  (required, passed to the verifier; fail closed), `now`, `epoch`, `signer_kids`,
  and verifier options `provider`, `required_profile` (default `0x0014`), `allowed_algs`.

  Returns `{:error, :quorum_not_met}` when fewer than `k` distinct custodians remain,
  `{:error, :invalid_policy}` for a malformed policy. Replay is NOT consumed here; callers
  pair this with `Sa2aCrypto.NonceStore`.
  """
  alias Sa2aCrypto.{Registry, Standing}

  @default_required_profile 0x0014
  @rank %{i1: 1, i2: 2, i3: 3, i4: 4}
  @verify_opts [:audience, :now, :provider, :required_profile, :allowed_algs]

  @spec evaluate([term()], term(), {module(), term()}, map() | keyword()) ::
          {:ok, map()} | {:error, atom()}
  def evaluate(envelopes, message, registry, policy) when is_list(envelopes) do
    if (is_map(policy) and not is_struct(policy)) or Keyword.keyword?(policy) do
      policy = Map.new(policy)

      with {:ok, k, min_tier, required_profile} <- policy(policy) do
        opts =
          policy
          |> Map.take(@verify_opts)
          |> Map.put(:required_profile, required_profile)
          |> Map.to_list()

        groups =
          envelopes
          |> Enum.flat_map(&verified(&1, message, registry, opts))
          |> Enum.filter(fn {s, digest} ->
            eligible?(s, registry, policy, min_tier) and digest_ok?(digest, policy)
          end)
          |> Enum.group_by(fn {_, digest} -> digest end, fn {s, _} -> s end)
          |> Enum.map(fn {digest, ss} -> {digest, distinct(ss)} end)
          |> Enum.sort_by(fn {digest, ss} -> {-length(ss), digest} end)

        case groups do
          [{digest, signers} | _] when length(signers) >= k ->
            tier = signers |> Enum.map(& &1.tier) |> Enum.min_by(&@rank[&1])

            {:ok,
             %{
               k: k,
               signers: signers,
               custodians: Enum.map(signers, & &1.custodian_id),
               tier: tier,
               effect_digest: digest
             }}

          _ ->
            {:error, :quorum_not_met}
        end
      end
    else
      {:error, :invalid_policy}
    end
  end

  def evaluate(_, _, _, _), do: {:error, :invalid_policy}

  defp distinct(signers) do
    signers
    |> Enum.uniq_by(& &1.kid)
    |> Enum.sort_by(&{&1.custodian_id, &1.kid})
    |> Enum.uniq_by(& &1.custodian_id)
  end

  defp digest_ok?(digest, %{effect_digest: want}),
    do: is_binary(digest) and byte_size(digest) > 0 and digest == want

  defp digest_ok?(_, _), do: true

  @doc """
  Quorum over already-computed standings (what `AshA2A.CryptoStanding` returns per
  signature). Counts distinct custodians among `{:valid, _}` standings; everything else is
  ignored.
  """
  @spec from_standings([Standing.t()], pos_integer(), atom()) :: {:ok, map()} | {:error, atom()}
  def from_standings(standings, k, min_tier \\ :i1)

  def from_standings(standings, k, min_tier)
      when is_list(standings) and is_integer(k) and k > 0 and is_map_key(@rank, min_tier) do
    signers =
      standings
      |> Enum.flat_map(fn
        {:valid, %{kid: kid, custodian_id: c, tier: t} = s}
        when is_binary(kid) and is_binary(c) and is_map_key(@rank, t) ->
          if @rank[t] >= @rank[min_tier], do: [s], else: []

        _ ->
          []
      end)
      |> Enum.uniq_by(& &1.kid)
      |> Enum.sort_by(&{&1.custodian_id, &1.kid})
      |> Enum.uniq_by(& &1.custodian_id)

    if length(signers) >= k do
      tier = signers |> Enum.map(& &1.tier) |> Enum.min_by(&@rank[&1])

      {:ok,
       %{k: k, signers: signers, custodians: Enum.map(signers, & &1.custodian_id), tier: tier}}
    else
      {:error, :quorum_not_met}
    end
  end

  def from_standings(_, _, _), do: {:error, :invalid_policy}

  defp policy(%{k: k} = p) when is_integer(k) and k > 0 do
    tier = Map.get(p, :tier, :i1)

    with {:ok, required_profile} <- normalize_profile(Map.get(p, :required_profile)),
         true <- is_map_key(@rank, tier),
         true <- is_binary(p[:audience]),
         true <- valid_effect_digest?(p),
         true <- valid_signer_kids?(p),
         true <- valid_epoch?(p) do
      {:ok, k, tier, required_profile}
    else
      false -> {:error, :invalid_policy}
      {:error, _reason} -> {:error, :invalid_policy}
    end
  end

  defp policy(_), do: {:error, :invalid_policy}

  defp normalize_profile(nil), do: {:ok, @default_required_profile}

  defp normalize_profile(profile)
       when profile in [0x0014, :"0x0014", :cnsa2_nss, :"cnsa2-nss", :pqc],
       do: {:ok, 0x0014}

  defp normalize_profile(profile)
       when profile in [0x0015, :"0x0015", :eu_nato_hybrid, :"eu-nato-pqc2-hybrid"],
       do: {:ok, 0x0015}

  defp normalize_profile(profile) when is_binary(profile) do
    case String.downcase(String.trim(profile)) do
      p when p in ["0x0014", "cnsa2-nss", "cnsa2_nss", "nist-cnsa-2.0-pqc", "pqc"] ->
        {:ok, 0x0014}

      p when p in ["0x0015", "eu-nato-pqc2-hybrid", "eu_nato_hybrid"] ->
        {:ok, 0x0015}

      _ ->
        {:error, :invalid_policy}
    end
  end

  defp normalize_profile(_), do: {:error, :invalid_policy}

  defp valid_effect_digest?(%{effect_digest: want}),
    do: is_binary(want) and byte_size(want) > 0

  defp valid_effect_digest?(_), do: true

  defp valid_signer_kids?(%{signer_kids: kids}),
    do: is_list(kids) and Enum.all?(kids, &(is_binary(&1) and byte_size(&1) > 0))

  defp valid_signer_kids?(_), do: true

  defp valid_epoch?(%{epoch: e}), do: is_integer(e) and e >= 0
  defp valid_epoch?(_), do: true

  # -> [{valid_standing, effect_digest}] or [] (unverifiable envelopes are ignored)
  defp verified(item, message, registry, opts) do
    {envelope, bytes} = pair(item, message)

    with true <- is_binary(bytes),
         {:valid, s} <- Sa2aCrypto.verify_envelope(envelope, bytes, registry, opts),
         {:ok, %{"effect_digest" => d}} when is_binary(d) and byte_size(d) > 0 <-
           Sa2aCrypto.SignedMessage.parse(bytes) do
      [{s, d}]
    else
      false -> []
      {:invalid, _} -> []
      {:ok, _} -> []
      {:error, _} -> []
    end
  rescue
    _ in [
      ArgumentError,
      BadMapError,
      CaseClauseError,
      FunctionClauseError,
      KeyError,
      MatchError,
      Protocol.UndefinedError,
      RuntimeError,
      UndefinedFunctionError,
      WithClauseError
    ] ->
      []
  end

  defp pair({env, bytes}, _) when is_binary(bytes), do: {env, bytes}
  defp pair(env, m) when is_binary(m), do: {env, m}
  defp pair(env, m) when is_function(m, 1), do: {env, m.(env)}
  defp pair(env, %{} = m), do: {env, Map.get(m, kid_of(env))}
  defp pair(env, _), do: {env, nil}

  defp kid_of(%{kid: k}), do: k
  defp kid_of(%{"kid" => k}), do: k
  defp kid_of(_), do: nil

  defp eligible?(%{tier: tier, kid: kid}, registry, policy, min_tier)
       when is_map_key(@rank, tier) and is_map_key(@rank, min_tier) and is_binary(kid) do
    with true <- @rank[tier] >= @rank[min_tier],
         true <- allowed_kid?(kid, policy),
         {:ok, rec} <- Registry.lookup(registry, kid),
         true <- rec.state == :active,
         true <- epoch_ok?(rec.revocation_epoch, policy[:epoch]) do
      true
    else
      false -> false
      :error -> false
      {:error, _} -> false
    end
  end

  defp eligible?(_, _, _, _), do: false

  defp allowed_kid?(kid, %{signer_kids: kids}) when is_list(kids), do: kid in kids
  defp allowed_kid?(_, %{signer_kids: _}), do: false
  defp allowed_kid?(_, _), do: true

  defp epoch_ok?(rec_epoch, e) when is_integer(rec_epoch) and is_integer(e), do: rec_epoch <= e
  defp epoch_ok?(_, e) when is_integer(e), do: false
  defp epoch_ok?(_, _), do: true
end
