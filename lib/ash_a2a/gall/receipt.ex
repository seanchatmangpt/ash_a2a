# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Receipt do
  @moduledoc "GALL-local receipt projection that binds a finding to the canonical AshA2A receipt identity without granting authority."

  alias AshA2A.Gall.Closure.Determinism
  alias AshA2A.Gall.Fields

  @schema "ash_a2a.gall.receipt/v1"

  @type t :: %{
          required(:schema) => String.t(),
          required(:digest) => String.t(),
          optional(atom()) => term()
        }

  @spec prepare(term(), term(), term(), term()) ::
          {:ok, t()}
          | {:error,
             :invalid_receipt_input
             | :missing_finding_digest
             | :invalid_finding_digest
             | :missing_authority_token
             | :invalid_authority_token}
  def prepare(subject, finding, authority, scope)
      when is_map(subject) and is_map(finding) and is_map(scope) do
    with {:ok, finding_digest} <- extract_finding_digest(finding),
         {:ok, token} <- extract_authority_token(authority) do
      body = %{
        schema: @schema,
        subject: subject,
        finding_digest: finding_digest,
        authority_token: token,
        scope: scope,
        state: :prepared,
        standing: :unknown,
        replayed?: false
      }

      {:ok, Map.put(body, :digest, Determinism.digest(body))}
    end
  end

  def prepare(_subject, _finding, _authority, _scope), do: {:error, :invalid_receipt_input}

  @spec actuated(term()) :: {:ok, t()} | {:error, :invalid_receipt}
  def actuated(receipt) do
    if valid?(receipt) do
      {:ok, receipt |> Map.put(:state, :actuated) |> reseal()}
    else
      {:error, :invalid_receipt}
    end
  end

  @spec verified(term(), term()) ::
          {:ok, t()} | {:error, :invalid_receipt | :unverified_postcondition}
  def verified(receipt, postcondition) do
    with true <- valid?(receipt) || {:error, :invalid_receipt},
         :ok <- validate_postcondition(postcondition) do
      {:ok,
       receipt
       |> Map.put(:state, :completed)
       |> Map.put(:postcondition, postcondition)
       |> Map.put(:standing, :verified)
       |> reseal()}
    end
  end

  @spec replay(term()) :: {:ok, t()} | {:error, :invalid_receipt}
  def replay(receipt) do
    if valid?(receipt) do
      {:ok, receipt |> Map.put(:replayed?, true) |> reseal()}
    else
      {:error, :invalid_receipt}
    end
  end

  @spec valid?(term()) :: boolean()
  def valid?(%{schema: @schema, digest: digest} = receipt)
      when is_binary(digest) and not is_struct(receipt) do
    digest == receipt |> Map.delete(:digest) |> Determinism.digest()
  end

  def valid?(_), do: false

  defp reseal(receipt),
    do: Map.put(receipt, :digest, receipt |> Map.delete(:digest) |> Determinism.digest())

  defp extract_finding_digest(finding) do
    case fetch_field(finding, :candidate_digest) do
      {:ok, value} ->
        validate_sha512_digest(value, :invalid_finding_digest)

      :error ->
        case fetch_field(finding, :finding_digest) do
          {:ok, value} -> validate_sha512_digest(value, :invalid_finding_digest)
          :error -> {:error, :missing_finding_digest}
        end
    end
  end

  defp extract_authority_token(authority) when is_map(authority) do
    case fetch_field(authority, :token_id) do
      {:ok, token} -> validate_authority_token(token)
      :error -> {:error, :missing_authority_token}
    end
  end

  defp extract_authority_token(_), do: {:error, :missing_authority_token}

  defp validate_authority_token(%AshA2A.Identity{value: value} = token) do
    with {:ok, _} <- validate_non_empty_binary(value, :invalid_authority_token), do: {:ok, token}
  end

  defp validate_authority_token(token),
    do: validate_non_empty_binary(token, :invalid_authority_token)

  defp validate_postcondition(postcondition) when is_map(postcondition) do
    case {fetch_field(postcondition, :status), fetch_field(postcondition, :independent)} do
      {{:ok, status}, {:ok, true}} when status in [:verified, "verified"] ->
        :ok

      {{:ok, _status}, {:ok, _independent}} ->
        {:error, :unverified_postcondition}

      {:error, _} ->
        {:error, :unverified_postcondition}

      {_, :error} ->
        {:error, :unverified_postcondition}
    end
  end

  defp validate_postcondition(_), do: {:error, :unverified_postcondition}

  defp validate_sha512_digest(value, error_reason) do
    if Fields.sha512_digest?(value), do: {:ok, value}, else: {:error, error_reason}
  end

  defp validate_non_empty_binary(value, error_reason) when is_binary(value) do
    if String.trim(value) != "", do: {:ok, value}, else: {:error, error_reason}
  end

  defp validate_non_empty_binary(_value, error_reason), do: {:error, error_reason}

  defp fetch_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, _} = ok -> ok
      :error -> Map.fetch(map, to_string(key))
    end
  end
end
