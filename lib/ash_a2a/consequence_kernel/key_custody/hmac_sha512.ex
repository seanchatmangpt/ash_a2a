# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.KeyCustody.HmacSha512 do
  @moduledoc false
  @behaviour AshA2A.ConsequenceKernel.KeyCustody

  @tag_prefix "hmac-sha512:"
  @hex_bytes 128
  @lowercase_hex_re ~r/\A[0-9a-f]{128}\z/

  @impl true
  @doc false
  def mac(payload, opts) when is_binary(payload) do
    with {:ok, key} <- fetch_key(opts) do
      {:ok,
       @tag_prefix <> Base.encode16(:crypto.mac(:hmac, :sha512, key, payload), case: :lower)}
    end
  end

  @impl true
  @doc false
  def verify(payload, tag, opts) when is_binary(payload) and is_binary(tag) do
    with true <- valid_tag?(tag),
         {:ok, expected} <- mac(payload, opts),
         true <- Plug.Crypto.secure_compare(expected, tag) do
      :ok
    else
      false -> {:error, :prepared_authentication_failed}
      {:error, :prepared_key_unavailable} = err -> err
    end
  end

  def verify(_payload, _tag, _opts), do: {:error, :prepared_authentication_failed}

  # Reject legacy prefixes, truncated tags, and uppercase/non-hex characters fail-closed.
  defp valid_tag?(@tag_prefix <> hex) when byte_size(hex) == @hex_bytes do
    Regex.match?(@lowercase_hex_re, hex)
  end

  defp valid_tag?(_tag), do: false

  defp fetch_key(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :key) do
        {:ok, key} when is_binary(key) and byte_size(key) >= 32 -> {:ok, key}
        _ -> {:error, :prepared_key_unavailable}
      end
    else
      {:error, :prepared_key_unavailable}
    end
  end

  defp fetch_key(_opts), do: {:error, :prepared_key_unavailable}
end
