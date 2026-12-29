# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Runtime.PreparedDigest do
  @moduledoc "Single accessor for the authenticated prepared-effect identity."

  @lower_hex_regex ~r/\A[0-9a-f]{128}\z/

  @doc "Fetches and validates the canonical 128-hex lowercase `sha512:` prepared digest."
  @spec fetch(term()) ::
          {:ok, binary()} | {:error, :prepared_digest_missing | :invalid_prepared_digest}
  def fetch(%{prepared_digest: digest}) when is_binary(digest) and byte_size(digest) > 0 do
    if valid?(digest), do: {:ok, digest}, else: {:error, :invalid_prepared_digest}
  end

  def fetch(_), do: {:error, :prepared_digest_missing}

  @doc "Returns true if the term is a canonical 128-hex lowercase `sha512:` digest."
  @spec valid?(term()) :: boolean()
  def valid?("sha512:" <> hex) when byte_size(hex) == 128,
    do: Regex.match?(@lower_hex_regex, hex)

  def valid?(_), do: false
end
