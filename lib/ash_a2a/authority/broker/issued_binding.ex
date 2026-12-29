# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Broker.IssuedBinding do
  @moduledoc """
  Shared authentication of a PRESENTED `AshA2A.Authority` against the record a
  broker kept when it ISSUED that authority.

  A token id alone proves nothing: a verifier must require every
  issuance-defining field of the presented authority (token id, subject,
  capability, `issued_at`, `expires_at`) to equal what was issued. Fields set
  by the transport or by `AshA2A.Authority.Grant` after issuance (`source`,
  `evidence`, `constraints`, `admitted_by`) are not issuance-defining and are
  not compared.

  `expires_at` may legitimately differ from the issue-time value only by a
  `renew/4` the broker itself recorded, so the presented value must equal
  either the issue-time bound or the broker's current (renewed) bound.

  ## Examples

      iex> alias AshA2A.{Authority, Identity}
      iex> alias AshA2A.Authority.Broker.IssuedBinding
      iex> a = Authority.new(Identity.principal("ib-doc"), "cap:x")
      iex> record = IssuedBinding.record(a)
      iex> IssuedBinding.check(record, a, a.expires_at)
      :ok
      iex> IssuedBinding.check(record, %{a | capability_id: "cap:y"}, a.expires_at)
      {:error, :token_binding_mismatch}
      iex> IssuedBinding.check(record, %{a | expires_at: ~U[2999-01-01 00:00:00Z]}, a.expires_at)
      {:error, :authority_mismatch}
  """

  alias AshA2A.{Authority, Identity}

  @type t :: %{
          subject: String.t(),
          capability_id: String.t(),
          issued_at: DateTime.t(),
          expires_at: DateTime.t() | nil
        }

  @doc "The issuance-defining fields of a freshly issued authority."
  @spec record(Authority.t()) :: t()
  def record(%Authority{} = authority) do
    %{
      subject: Identity.external(authority.subject),
      capability_id: authority.capability_id,
      issued_at: authority.issued_at,
      expires_at: authority.expires_at
    }
  end

  @doc """
  Compares `presented` with the issued `record`. `current_expires_at` is the
  broker's present bound (after any recorded renewal).
  """
  @spec check(t(), Authority.t(), DateTime.t() | nil) ::
          :ok | {:error, :token_binding_mismatch | :authority_mismatch}
  def check(%{} = record, %Authority{} = presented, current_expires_at) do
    cond do
      not matching_non_empty_binding?(record, presented) ->
        {:error, :token_binding_mismatch}

      not same_instant?(Map.get(record, :issued_at), presented.issued_at) ->
        {:error, :authority_mismatch}

      not Map.has_key?(record, :expires_at) ->
        {:error, :authority_mismatch}

      not (same_expires_at?(Map.get(record, :expires_at), presented.expires_at) or
               same_expires_at?(current_expires_at, presented.expires_at)) ->
        {:error, :authority_mismatch}

      true ->
        :ok
    end
  end

  defp matching_non_empty_binding?(record, presented) do
    record_subject = Map.get(record, :subject)
    record_capability = Map.get(record, :capability_id)
    presented_subject = external_subject(presented.subject)
    presented_capability = presented.capability_id

    non_empty_binary?(record_subject) and
      non_empty_binary?(presented_subject) and
      record_subject == presented_subject and
      non_empty_binary?(record_capability) and
      non_empty_binary?(presented_capability) and
      record_capability == presented_capability
  end

  defp external_subject(%Identity{value: value} = subject)
       when is_binary(value) and value != "" do
    Identity.external(subject)
  end

  defp external_subject(_), do: nil

  defp non_empty_binary?(value), do: is_binary(value) and value != ""

  defp same_instant?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_instant?(_a, _b), do: false

  defp same_expires_at?(nil, nil), do: true
  defp same_expires_at?(a, b), do: same_instant?(a, b)
end
