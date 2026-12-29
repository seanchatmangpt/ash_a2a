# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.KeyCustody.HmacSha256 do
  @behaviour AshA2A.ConsequenceKernel.KeyCustody
  @doc false
  def mac(payload, opts) when is_binary(payload) do
    with {:ok, key} <- fetch_key(opts) do
      {:ok,
       "hmac-sha256:" <> Base.encode16(:crypto.mac(:hmac, :sha256, key, payload), case: :lower)}
    end
  end

  @doc false
  def verify(payload, tag, opts) when is_binary(payload) and is_binary(tag) do
    case mac(payload, opts) do
      {:ok, expected} ->
        case Plug.Crypto.secure_compare(expected, tag) do
          true -> :ok
          false -> {:error, :prepared_authentication_failed}
        end

      {:error, :prepared_key_unavailable} = e ->
        e
    end
  end

  def verify(_payload, _tag, _opts), do: {:error, :prepared_authentication_failed}

  defp fetch_key(opts) do
    case Keyword.fetch(opts, :key) do
      {:ok, key} when is_binary(key) and byte_size(key) >= 32 -> {:ok, key}
      _ -> {:error, :prepared_key_unavailable}
    end
  end
end
