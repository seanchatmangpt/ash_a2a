# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Wire do
  @moduledoc """
  Canonical (JCS) wire encoding and digest for consequence-kernel values.
  """

  @spec encode(term()) :: {:ok, binary()} | {:error, :canonical_unencodable}
  def encode(value) do
    {:ok, Jcs.encode(value)}
  rescue
    _ -> {:error, :canonical_unencodable}
  end

  @spec digest(term()) :: term()
  def digest(value), do: AshA2A.Identity.Canonical.digest_sha512(value)
end
