# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.McpPin do
  @moduledoc """
  Genesis Slot 5 (MCP) descriptor pin immutability (`0xE840`, RW-MCP-01).

  A capability descriptor arrives with a *declared* digest (`d_disc`, the
  digest the publisher pinned) and an *executed* digest (`d_exec`, the digest
  recomputed over the executable surface actually presented). Pin immutability
  is the single conjunctive law `d_exec == d_disc`: any drift between what was
  declared and what actually executes is a pin-drift refusal, typed
  `{:error, :"0xE840"}` per the RFC-L1BB-0005 band 0xE840-0xE844 contract.

  Digests are lowercase-hex SHA-512 (128 hex characters), matching the
  genesis contract's SHA-512 pin field. An ill-formed digest (non-binary,
  wrong length, non-hex, wrong case) is refused with the same typed code —
  an unparseable pin is not an admittable pin.

  Purity contract: `validate/1` is a pure function of the descriptor map; no
  process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.13"

  @typedoc "Genesis typed refusal: descriptor pin drift (RW-MCP-01)."
  @type pin_refusal :: {:error, :"0xE840"}

  @typedoc """
  A pinned capability descriptor: `d_disc` is the declared (published) digest,
  `d_exec` is the digest recomputed over the executable surface presented.
  """
  @type descriptor :: %{required(:d_disc) => String.t(), required(:d_exec) => String.t()}

  alias AshA2A.Genesis.DigestCanon

  @ni_prefix "ni:///sha-512;"
  @ni_total_bytes 100

  @doc """
  Validates descriptor pin immutability: `d_exec` and `d_disc` decode via
  `AshA2A.Genesis.DigestCanon` to identical 64-byte raw SHA-512 digests
  (accepting canonical 86-char unpadded Base64url `ni:///sha-512;` and
  128-char lowercase hex).

      iex> d = String.duplicate("ab", 64)
      iex> AshA2A.Genesis.McpPin.validate(%{d_disc: d, d_exec: d})
      :ok

  Returns `:ok` or `{:error, :"0xE840"}`.
  """
  @doc since: "26.12.13"
  @spec validate(term()) :: :ok | pin_refusal()
  def validate(%{d_disc: d_disc, d_exec: d_exec})
      when is_binary(d_disc) and is_binary(d_exec) do
    with {:ok, raw_disc} <- DigestCanon.decode(d_disc),
         {:ok, raw_exec} <- DigestCanon.decode(d_exec),
         true <- raw_disc == raw_exec do
      :ok
    else
      {:error, {:malformed_digest, _input}} -> {:error, :"0xE840"}
      false -> {:error, :"0xE840"}
    end
  end

  def validate(_descriptor), do: {:error, :"0xE840"}

  @doc """
  Strict RFC 6920 `ni:///sha-512;<86-char-unpadded-base64url>` pin immutability
  gate (`0xE840`, WAVE_R1 Priority 2.1). Refuses raw hex, padded Base64url,
  wrong length, or drifted digests with `{:error, :"0xE840"}`.
  """
  @doc since: "26.12.16"
  @spec validate_ni(term()) :: :ok | pin_refusal()
  def validate_ni(%{
        d_disc: <<@ni_prefix, _::binary>> = d_disc,
        d_exec: <<@ni_prefix, _::binary>> = d_exec
      })
      when byte_size(d_disc) == @ni_total_bytes and byte_size(d_exec) == @ni_total_bytes do
    validate(%{d_disc: d_disc, d_exec: d_exec})
  end

  def validate_ni(_descriptor), do: {:error, :"0xE840"}
end
