# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.Metadata do
  @moduledoc """
  OpenID AuthZEN discovery metadata for a policy decision point, decoded by `decode/1`
  with HTTPS enforced and pinned to an expected PDP by `bind_expected/2`. Evidence only.
  """

  alias AshA2A.A2ATransport.WebhookPolicy

  @known ~w(policy_decision_point access_evaluation_endpoint access_evaluations_endpoint search_subject_endpoint search_resource_endpoint search_action_endpoint capabilities signed_metadata)
  @blocked_domains ~w(localhost internal local localdomain home.arpa corp intranet lan home broadcasthost ip6-localhost ip6-loopback)

  @type t :: %__MODULE__{
          policy_decision_point: String.t(),
          access_evaluation_endpoint: String.t(),
          access_evaluations_endpoint: String.t() | nil,
          search_subject_endpoint: String.t() | nil,
          search_resource_endpoint: String.t() | nil,
          search_action_endpoint: String.t() | nil,
          capabilities: list(),
          signed_metadata: term() | nil,
          extensions: %{optional(String.t()) => term()}
        }
  @enforce_keys [:policy_decision_point, :access_evaluation_endpoint]
  defstruct @enforce_keys ++
              [
                :access_evaluations_endpoint,
                :search_subject_endpoint,
                :search_resource_endpoint,
                :search_action_endpoint,
                capabilities: [],
                signed_metadata: nil,
                extensions: %{}
              ]

  def decode(raw) when is_map(raw) and not is_struct(raw) do
    with {:ok, map} <- stringify_keys(raw) do
      pdp = map["policy_decision_point"]

      endpoint =
        case Map.get(map, "access_evaluation_endpoint") do
          nil -> default_endpoint(pdp)
          value -> value
        end

      with :ok <- validate_pdp(pdp),
           :ok <- validate_endpoint(endpoint),
           :ok <- validate_same_origin(pdp, endpoint),
           :ok <- validate_optional(map, pdp),
           :ok <- validate_signed_metadata(map["signed_metadata"]) do
        {:ok,
         %__MODULE__{
           policy_decision_point: pdp,
           access_evaluation_endpoint: endpoint,
           access_evaluations_endpoint: map["access_evaluations_endpoint"],
           search_subject_endpoint: map["search_subject_endpoint"],
           search_resource_endpoint: map["search_resource_endpoint"],
           search_action_endpoint: map["search_action_endpoint"],
           capabilities: List.wrap(map["capabilities"]),
           signed_metadata: map["signed_metadata"],
           extensions: Map.drop(map, @known)
         }}
      end
    end
  end

  def decode(_), do: {:error, :invalid_metadata}

  def bind_expected(%__MODULE__{policy_decision_point: pdp}, pdp), do: :ok
  def bind_expected(%__MODULE__{}, _), do: {:error, :pdp_mixup}
  def bind_expected(_, _), do: {:error, :invalid_metadata}

  defp stringify_keys(raw) do
    Enum.reduce_while(raw, {:ok, %{}}, fn
      {k, v}, {:ok, acc} when is_binary(k) ->
        put_unique_key(acc, k, v)

      {k, _v}, {:ok, _acc} when k in [true, false, nil] ->
        {:halt, {:error, :invalid_metadata}}

      {k, v}, {:ok, acc} when is_atom(k) or is_number(k) ->
        put_unique_key(acc, to_string(k), v)

      {k, v}, {:ok, acc} ->
        if not is_list(k) and not is_nil(String.Chars.impl_for(k)) do
          put_unique_key(acc, to_string(k), v)
        else
          {:halt, {:error, :invalid_metadata}}
        end
    end)
  end

  defp put_unique_key(acc, key, value) do
    if Map.has_key?(acc, key) do
      {:halt, {:error, :invalid_metadata}}
    else
      {:cont, {:ok, Map.put(acc, key, value)}}
    end
  end

  defp default_endpoint(pdp) when is_binary(pdp),
    do: String.trim_trailing(pdp, "/") <> "/access/v1/evaluation"

  defp default_endpoint(_), do: nil

  defp validate_pdp(url) do
    case validate_endpoint(url) do
      :ok -> :ok
      {:error, _} -> {:error, :invalid_policy_decision_point}
    end
  end

  defp validate_optional(map, pdp) do
    Enum.reduce_while(map, :ok, fn
      {"access_evaluation_endpoint", _url}, :ok ->
        {:cont, :ok}

      {key, url}, :ok when is_binary(key) and not is_nil(url) ->
        if String.ends_with?(key, "_endpoint") do
          with :ok <- validate_endpoint(url),
               :ok <- validate_same_origin(pdp, url) do
            {:cont, :ok}
          else
            {:error, _} -> {:halt, {:error, :invalid_endpoint}}
          end
        else
          {:cont, :ok}
        end

      _entry, :ok ->
        {:cont, :ok}
    end)
  end

  defp validate_same_origin(pdp, url) do
    if same_origin?(pdp, url), do: :ok, else: {:error, :invalid_endpoint}
  end

  # Fail closed when signed_metadata is present until JWS verification is supported.
  defp validate_signed_metadata(nil), do: :ok
  defp validate_signed_metadata(_signed_metadata), do: {:error, :unsupported_signed_metadata}

  defp same_origin?(a, b) do
    with {:ok, origin_a} <- origin(a),
         {:ok, origin_b} <- origin(b) do
      origin_a == origin_b
    else
      :error -> false
    end
  end

  defp origin(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, port: port}}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        normalized_scheme = String.downcase(scheme)
        normalized_host = host |> String.trim_trailing(".") |> String.downcase()

        if normalized_host == "" do
          :error
        else
          {:ok, {normalized_scheme, normalized_host, port || 443}}
        end

      _ ->
        :error
    end
  end

  defp validate_endpoint(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host} = uri}
      when is_binary(host) and byte_size(host) > 0 ->
        cond do
          uri.port != 443 ->
            {:error, :invalid_endpoint}

          not is_nil(uri.userinfo) ->
            {:error, :invalid_endpoint}

          not is_nil(uri.query) or not is_nil(uri.fragment) ->
            {:error, :invalid_endpoint}

          blocked_host?(host) ->
            {:error, :invalid_endpoint}

          true ->
            :ok
        end

      {:ok, _uri} ->
        {:error, :https_required}

      {:error, _part} ->
        {:error, :invalid_endpoint}
    end
  end

  defp validate_endpoint(_), do: {:error, :https_required}

  defp blocked_host?(host) do
    if String.contains?(host, "%") do
      true
    else
      normalized =
        host
        |> String.trim_leading("[")
        |> String.trim_trailing("]")
        |> String.trim_trailing(".")
        |> String.downcase()

      if normalized == "" or blocked_domain?(normalized) do
        true
      else
        case :inet.parse_address(String.to_charlist(normalized)) do
          {:ok, ip} ->
            loopback_ip?(ip)

          {:error, _} ->
            not String.contains?(normalized, ".") or non_canonical_ip_literal?(normalized)
        end
      end
    end
  end

  defp blocked_domain?(host) do
    Enum.any?(@blocked_domains, fn domain ->
      host == domain or String.ends_with?(host, "." <> domain)
    end)
  end

  defp non_canonical_ip_literal?(host) do
    if String.contains?(host, ":") do
      true
    else
      parts = String.split(host, ".")
      length(parts) in 1..4 and Enum.all?(parts, &numeric_ip_part?/1)
    end
  end

  defp numeric_ip_part?(part) do
    Regex.match?(~r/\A(?:0x[0-9a-f]+|[0-9]+)\z/, part)
  end

  defp loopback_ip?(ip), do: WebhookPolicy.blocked_address?(ip)
end
