# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.PolicyEvidence do
  @moduledoc """
  Evidence from an external policy decision point (OpenID AuthZEN Authorization
  API 1.0 evaluation), absorbed *below* SA2A authority.

      AuthZEN allow -> PolicyEvidence -> AuthorityService admission
        -> ActuationCertificate -> actuator-local mediation -> DO

  This module is pure and offline: it builds the SARC request for a PDP and
  binds a PDP response to the exact `AuthorityRequest` it answered. It holds no
  key, issues no certificate and calls no actuator, so an `:allow` here is an
  input to `AshA2A.C2.AuthorityService.authorize/3`, never a substitute for it.

  AuthZEN negative knowledge retained: PDP != PEP, the PDP identifier is bound
  (not just the endpoint), metadata is HTTPS-only, unknown metadata keys are
  ignored, and `decision` must be a JSON boolean.
  """

  alias AshA2A.C2.{AuthorityRequest, PreparedEffect}
  alias AshA2A.Identity.Canonical

  @enforce_keys [
    :pdp,
    :decision,
    :effect_digest,
    :principal,
    :policy_epoch,
    :revocation_epoch,
    :generation,
    :audience,
    :digest
  ]
  defstruct @enforce_keys ++ [:issued_at, :expires_at, :nonce]

  @type t :: %__MODULE__{
          pdp: binary(),
          decision: :allow | :deny,
          effect_digest: binary(),
          principal: term(),
          policy_epoch: non_neg_integer(),
          revocation_epoch: non_neg_integer(),
          generation: non_neg_integer(),
          audience: binary(),
          digest: binary(),
          issued_at: non_neg_integer() | nil,
          expires_at: non_neg_integer() | nil,
          nonce: binary() | nil
        }

  @doc "AuthZEN SARC (subject/action/resource/context) request for `request`."
  @spec sarc_request(AuthorityRequest.t()) :: {:ok, map()} | {:error, atom()}
  def sarc_request(%AuthorityRequest{effect: %PreparedEffect{} = effect} = r) do
    with :ok <- validate_request_effect_digest(r),
         {:ok, view} <- PreparedEffect.portable_view(effect) do
      {:ok,
       %{
         "subject" => %{"type" => "principal", "id" => to_string(r.principal)},
         "action" => %{"name" => view["capability"]},
         "resource" => %{
           "type" => "prepared_effect",
           "id" => r.effect_digest,
           "properties" => %{"subject" => view["subject"]}
         },
         "context" => %{
           "effect_digest" => r.effect_digest,
           "policy_epoch" => r.policy_epoch,
           "revocation_epoch" => r.revocation_epoch,
           "generation" => r.generation,
           "audience" => r.audience
         }
       }}
    end
  end

  @doc """
  Bind a PDP response to the request it answers.

  `expected_pdp` is the PDP identifier the PEP was configured with;
  `metadata` is the PDP's discovered metadata (string-keyed). The response is
  refused unless the metadata names `expected_pdp`, and unless `decision` is a
  strict boolean. Optional `:issued_at`, `:expires_at`, and `:nonce` values may
  be provided via `opts` or string keys on `response` (defaulting to `nil`).
  """
  @spec from_response(AuthorityRequest.t(), map(), binary(), map(), keyword() | map()) ::
          {:ok, t()} | {:error, atom()}
  def from_response(%AuthorityRequest{} = r, response, expected_pdp, metadata, opts \\ [])
      when is_map(response) and is_binary(expected_pdp) and is_map(metadata) and
             (is_list(opts) or is_map(opts)) do
    with :ok <- validate_metadata(metadata, expected_pdp),
         :ok <- validate_request_effect_digest(r),
         {:ok, decision} <- decision(response),
         {:ok, issued_at} <-
           optional_timestamp(
             opt_or_response(opts, response, :issued_at, "issued_at"),
             :invalid_issued_at
           ),
         {:ok, expires_at} <-
           optional_timestamp(
             opt_or_response(opts, response, :expires_at, "expires_at"),
             :invalid_expires_at
           ),
         :ok <- validate_window(issued_at, expires_at),
         {:ok, nonce} <- optional_nonce(opt_or_response(opts, response, :nonce, "nonce")),
         body = canonical_body(r, expected_pdp, decision, issued_at, expires_at, nonce),
         {:ok, digest} <- sha512_digest(body) do
      {:ok,
       %__MODULE__{
         pdp: expected_pdp,
         decision: decision,
         effect_digest: r.effect_digest,
         principal: r.principal,
         policy_epoch: r.policy_epoch,
         revocation_epoch: r.revocation_epoch,
         generation: r.generation,
         audience: r.audience,
         digest: digest,
         issued_at: issued_at,
         expires_at: expires_at,
         nonce: nonce
       }}
    end
  end

  @doc """
  Does this evidence answer exactly `request` (digest, principal, fences,
  audience, required `:expected_pdp`, and temporal validity against
  a required non-negative integer `:now`)?
  """
  @spec binds?(t(), AuthorityRequest.t(), keyword() | map()) :: boolean()
  def binds?(%__MODULE__{} = e, %AuthorityRequest{} = r, opts \\ [])
      when is_list(opts) or is_map(opts) do
    now = opt_get(opts, :now)

    e.decision in [:allow, :deny] and
      valid_https_uri?(e.pdp) and
      expected_pdp_matches?(e, opts) and
      valid_sha512_digest?(e.effect_digest) and
      valid_sha512_digest?(r.effect_digest) and
      match?(%PreparedEffect{}, r.effect) and
      r.effect_digest === r.effect.digest and
      e.effect_digest === r.effect_digest and
      e.principal === r.principal and
      e.policy_epoch === r.policy_epoch and
      e.revocation_epoch === r.revocation_epoch and
      e.generation === r.generation and
      is_binary(e.audience) and
      e.audience === r.audience and
      valid_temporal_fields?(e, now) and
      valid_sha512_digest?(e.digest) and
      digest_matches?(e, r)
  end

  @doc "Policy evidence never confers DO authority."
  @spec grants_do_authority?(t()) :: false
  def grants_do_authority?(%__MODULE__{}), do: false

  @doc "PDP metadata check: identifier bound, HTTPS endpoints, origin match, unknown keys ignored."
  @spec validate_metadata(map(), binary()) :: :ok | {:error, atom()}
  def validate_metadata(metadata, expected_pdp)
      when is_map(metadata) and is_binary(expected_pdp) do
    eval_endpoint = Map.get(metadata, "access_evaluation_endpoint")
    all_endpoints = endpoints(metadata)

    cond do
      Map.get(metadata, "policy_decision_point") != expected_pdp ->
        {:error, :pdp_mismatch}

      not valid_https_uri?(expected_pdp) ->
        {:error, :pdp_not_https}

      not is_binary(eval_endpoint) or eval_endpoint == "" ->
        {:error, :pdp_endpoint_missing}

      not Enum.all?(all_endpoints, &valid_https_uri?/1) ->
        {:error, :pdp_endpoint_not_https}

      not same_origin?(eval_endpoint, expected_pdp) ->
        {:error, :pdp_endpoint_origin_mismatch}

      true ->
        :ok
    end
  end

  def validate_metadata(_, _), do: {:error, :pdp_mismatch}

  defp endpoints(metadata) do
    for {k, v} <- metadata, is_binary(k) and String.ends_with?(k, "_endpoint"), do: v
  end

  defp valid_https_uri?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host, userinfo: nil} when is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp valid_https_uri?(_), do: false

  defp same_origin?(a, b), do: origin(a) == origin(b)

  defp origin(url) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(url)
    {scheme, String.downcase(host), port || 443}
  end

  defp validate_request_effect_digest(%AuthorityRequest{
         effect: %PreparedEffect{} = effect,
         effect_digest: effect_digest
       }) do
    if valid_sha512_digest?(effect_digest) and effect_digest === effect.digest do
      :ok
    else
      {:error, :invalid_effect_digest}
    end
  end

  defp validate_request_effect_digest(_), do: {:error, :invalid_effect_digest}

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>)
       when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp sha512_digest(body) do
    with {:ok, bytes} <- Canonical.encode(body) do
      {:ok, "sha512:" <> Base.encode16(:crypto.hash(:sha512, bytes), case: :lower)}
    end
  end

  defp canonical_body(r, pdp, decision, issued_at, expires_at, nonce) do
    %{
      "pdp" => pdp,
      "decision" => Atom.to_string(decision),
      "effect_digest" => r.effect_digest,
      "principal" => to_string(r.principal),
      "policy_epoch" => r.policy_epoch,
      "revocation_epoch" => r.revocation_epoch,
      "generation" => r.generation,
      "audience" => r.audience
    }
    |> maybe_put("issued_at", issued_at)
    |> maybe_put("expires_at", expires_at)
    |> maybe_put("nonce", nonce)
  end

  defp digest_matches?(e, r) do
    body = canonical_body(r, e.pdp, e.decision, e.issued_at, e.expires_at, e.nonce)

    case sha512_digest(body) do
      {:ok, expected_digest} -> e.digest === expected_digest
      {:error, _} -> false
    end
  end

  defp valid_temporal_fields?(e, now) do
    valid_issued = is_nil(e.issued_at) or (is_integer(e.issued_at) and e.issued_at >= 0)
    valid_expires = is_nil(e.expires_at) or (is_integer(e.expires_at) and e.expires_at >= 0)

    valid_order =
      is_nil(e.issued_at) or is_nil(e.expires_at) or
        (is_integer(e.issued_at) and is_integer(e.expires_at) and e.expires_at >= e.issued_at)

    valid_nonce = is_nil(e.nonce) or (is_binary(e.nonce) and byte_size(e.nonce) > 0)

    valid_now =
      cond do
        not is_integer(now) or now < 0 ->
          false

        not is_nil(e.expires_at) and not is_nil(e.issued_at) ->
          e.issued_at <= now and now < e.expires_at

        not is_nil(e.expires_at) ->
          now < e.expires_at

        not is_nil(e.issued_at) ->
          e.issued_at <= now

        true ->
          true
      end

    valid_issued and valid_expires and valid_order and valid_nonce and valid_now
  end

  defp optional_timestamp(nil, _reason), do: {:ok, nil}
  defp optional_timestamp(ts, _reason) when is_integer(ts) and ts >= 0, do: {:ok, ts}
  defp optional_timestamp(_ts, reason), do: {:error, reason}

  defp validate_window(issued_at, expires_at)
       when is_integer(issued_at) and is_integer(expires_at) and expires_at < issued_at,
       do: {:error, :invalid_expiry_window}

  defp validate_window(_issued_at, _expires_at), do: :ok

  defp optional_nonce(nil), do: {:ok, nil}
  defp optional_nonce(nonce) when is_binary(nonce) and byte_size(nonce) > 0, do: {:ok, nonce}
  defp optional_nonce(_), do: {:error, :invalid_nonce}

  defp opt_or_response(opts, response, opt_key, resp_key) do
    case opt_get(opts, opt_key) do
      nil -> Map.get(response, resp_key)
      val -> val
    end
  end

  defp expected_pdp_matches?(e, opts) do
    case opt_fetch(opts, :expected_pdp) do
      :error ->
        false

      {:ok, expected_pdp} ->
        is_binary(expected_pdp) and byte_size(expected_pdp) > 0 and
          valid_https_uri?(expected_pdp) and e.pdp === expected_pdp
    end
  end

  defp opt_fetch(opts, key) when is_list(opts), do: Keyword.fetch(opts, key)
  defp opt_fetch(opts, key) when is_map(opts), do: Map.fetch(opts, key)

  defp opt_get(opts, key) when is_list(opts), do: Keyword.get(opts, key)
  defp opt_get(opts, key) when is_map(opts), do: Map.get(opts, key)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp decision(%{"decision" => true}), do: {:ok, :allow}
  defp decision(%{"decision" => false}), do: {:ok, :deny}
  defp decision(_), do: {:error, :decision_malformed}
end
