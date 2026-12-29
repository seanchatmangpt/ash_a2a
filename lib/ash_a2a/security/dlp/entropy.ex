# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Security.DLP.Entropy do
  @moduledoc """
  Shannon entropy scoring for high-entropy API-key detection (FR-02.2).

  A candidate token is flagged when its per-character Shannon entropy meets
  the configured floor, which separates randomly-generated credentials from
  ordinary prose tokens of the same shape.
  """

  alias AshA2A.Security.DLP.Pseudonym

  # Matches Pseudonym's header: code(1) + nlen(1) + name(nlen) + nonce(12) + tag(16).
  @min_token_decoded_bytes 30
  @valid_type_codes 1..4

  @doc """
  Per-character Shannon entropy of `binary`, in bits (0.0 .. 8.0).
  Non-binary inputs return `0.0`.
  """
  @spec shannon_bits_per_char(term) :: float
  def shannon_bits_per_char(binary) when is_binary(binary) do
    total = byte_size(binary)

    if total == 0 do
      0.0
    else
      freqs =
        for <<byte::8 <- binary>>, reduce: %{} do
          acc ->
            # dual-safe Map.update (absent key stores default unmodified)
            case Map.fetch(acc, byte) do
              :error -> Map.put(acc, byte, 1)
              {:ok, count} -> Map.put(acc, byte, count + 1)
            end
        end

      freqs
      |> Map.values()
      |> Enum.reduce(0.0, fn count, acc ->
        p = count / total
        acc - p * :math.log2(p)
      end)
    end
  end

  def shannon_bits_per_char(_other), do: 0.0

  @doc """
  True when `candidate` looks like a machine-issued secret: meets the
  entropy floor and is not a DLP pseudonym itself (so re-running the filter
  over an already-tokenized payload is idempotent).
  """
  @spec secret?(term, number) :: boolean
  def secret?(candidate, entropy_floor)
      when is_binary(candidate) and is_number(entropy_floor) do
    not pseudonym?(candidate) and not String.match?(candidate, ~r/\A\d+\z/) and
      shannon_bits_per_char(candidate) >= entropy_floor
  end

  def secret?(_candidate, entropy_floor) when not is_number(entropy_floor) do
    raise ArgumentError, "entropy_floor must be a number (got #{inspect(entropy_floor)})"
  end

  def secret?(_candidate, _entropy_floor), do: false

  @doc """
  True only for syntactically valid `dlt1_...` pseudonym tokens matching
  `AshA2A.Security.DLP.Pseudonym`'s unpadded base64url encoding and binary
  header layout, which must never be re-tokenized.
  """
  @spec pseudonym?(term) :: boolean
  def pseudonym?(binary) when is_binary(binary) do
    prefix = Pseudonym.prefix()
    prefix_len = byte_size(prefix)

    with true <- byte_size(binary) > prefix_len and binary_part(binary, 0, prefix_len) == prefix,
         rest = binary_part(binary, prefix_len, byte_size(binary) - prefix_len),
         {:ok, bin} <- Base.url_decode64(rest, padding: false),
         true <- Base.url_encode64(bin, padding: false) == rest,
         true <- byte_size(bin) >= @min_token_decoded_bytes,
         <<code::8, nlen::8, _name::binary-size(nlen), _nonce::binary-size(12),
           _tag::binary-size(16), _ct::binary>> <- bin,
         true <- code in @valid_type_codes do
      true
    else
      false -> false
      :error -> false
      bin when is_binary(bin) -> false
    end
  end

  def pseudonym?(_other), do: false
end
