# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Identity.Canonical.Migration do
  @moduledoc false
  alias AshA2A.Identity.Canonical

  def tagged_digest(tag, value) when is_binary(tag),
    do: Canonical.digest(%{"kind" => tag, "value" => value})

  def tagged_digest(_, _), do: {:error, :canonical_schema_tag_required}

  def verify(tag, value, expected) when is_binary(expected) do
    with {:ok, ^expected} <- tagged_digest(tag, value) do
      :ok
    else
      {:ok, _} -> {:error, :canonical_digest_mismatch}
      e -> e
    end
  end

  def verify(_tag, _value, _expected), do: {:error, :canonical_digest_mismatch}

  def tagged_digest_sha512(tag, value) when is_binary(tag),
    do: Canonical.digest_sha512(%{"kind" => tag, "value" => value})

  def tagged_digest_sha512(_, _), do: {:error, :canonical_schema_tag_required}

  def verify_sha512(tag, value, expected) when is_binary(expected) do
    case tagged_digest_sha512(tag, value) do
      {:ok, actual} when is_binary(actual) and byte_size(actual) == byte_size(expected) ->
        if :crypto.hash_equals(actual, expected),
          do: :ok,
          else: {:error, :canonical_digest_mismatch}

      {:ok, _} ->
        {:error, :canonical_digest_mismatch}

      e ->
        e
    end
  end

  def verify_sha512(_tag, _value, _expected), do: {:error, :canonical_digest_mismatch}
end
