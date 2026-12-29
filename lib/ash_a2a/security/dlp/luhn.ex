# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Security.DLP.Luhn do
  @moduledoc """
  Luhn checksum validation for PCI-DSS PAN detection (FR-02.1/02.2).

  A digit run is only treated as a Primary Account Number when its Luhn
  checksum verifies, which keeps ordinary numbers (invoices, counts) from
  being pseudonymized by mistake.
  """

  @spec valid?(term()) :: boolean()
  def valid?(digits) when is_binary(digits) do
    if String.valid?(digits) and digits != "" and Regex.match?(~r/\A\d+\z/, digits) do
      charlist = String.to_charlist(digits)
      initial_double? = rem(length(charlist), 2) == 0
      rem(reverse_sum(charlist, 0, initial_double?), 10) == 0
    else
      false
    end
  end

  def valid?(digits) when is_list(digits) do
    case iodata_to_binary(digits) do
      {:ok, binary} -> valid?(binary)
      :error -> false
    end
  end

  def valid?(_other), do: false

  defp iodata_to_binary(list) do
    case collect_iodata(list, []) do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      :error -> :error
    end
  end

  defp collect_iodata([], acc), do: {:ok, acc}

  defp collect_iodata([head | tail], acc) when is_list(tail) do
    with {:ok, next_acc} <- collect_iodata_element(head, acc) do
      collect_iodata(tail, next_acc)
    end
  end

  defp collect_iodata(_improper, _acc), do: :error

  defp collect_iodata_element(byte, acc) when is_integer(byte) and byte in 0..255 do
    {:ok, [byte | acc]}
  end

  defp collect_iodata_element(bin, acc) when is_binary(bin) do
    if String.valid?(bin), do: {:ok, [bin | acc]}, else: :error
  end

  defp collect_iodata_element(list, acc) when is_list(list) do
    collect_iodata(list, acc)
  end

  defp collect_iodata_element(_other, _acc), do: :error

  # Standard Luhn: walking right-to-left, sum every digit; double every
  # second digit, subtracting 9 when doubling yields a two-digit number.
  # The charlist is left-to-right, so the initial doubling parity is derived
  # from the digit count.
  defp reverse_sum([], sum, _double?), do: sum

  defp reverse_sum([d | recursion], sum, double?) do
    d = d - ?0

    sum =
      if double? do
        doubled = d * 2
        sum + if doubled > 9, do: doubled - 9, else: doubled
      else
        sum + d
      end

    reverse_sum(recursion, sum, not double?)
  end
end
