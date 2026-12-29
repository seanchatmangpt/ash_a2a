# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.KeyCustody do
  @moduledoc false
  @callback mac(binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  @callback verify(binary(), binary(), keyword()) :: :ok | {:error, term()}
  def mac(provider, payload, opts \\ []) do
    if is_atom(provider) and not is_nil(provider) and
         provider != AshA2A.ConsequenceKernel.KeyCustody.HmacSha256 and
         is_binary(payload) and Keyword.keyword?(opts) do
      case provider.mac(payload, opts) do
        {:ok, tag} = ok when is_binary(tag) -> ok
        {:error, _} = err -> err
        _ -> {:error, :prepared_key_unavailable}
      end
    else
      {:error, :prepared_key_unavailable}
    end
  end
  def verify(provider, payload, tag, opts \\ []) do
    cond do
      not is_atom(provider) or provider == nil or
          provider == AshA2A.ConsequenceKernel.KeyCustody.HmacSha256 ->
        {:error, :prepared_authentication_failed}

      not is_binary(payload) or not is_binary(tag) or not is_list(opts) ->
        {:error, :prepared_authentication_failed}

      true ->
        case provider.verify(payload, tag, opts) do
          :ok -> :ok
          {:error, _} = err -> err
          _ -> {:error, :prepared_authentication_failed}
        end
    end
  end
end
