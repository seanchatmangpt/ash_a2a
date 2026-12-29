# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.SearchBinding do
  @moduledoc """
  Pagination state for AuthZEN search: `start/1` binds to the canonical digest of the
  initial request and `next/3` refuses mutated requests. Request-integrity evidence
  only; it grants no authority.
  """

  alias AshA2A.Identity.Canonical
  @enforce_keys [:request_digest]
  defstruct [:request_digest, :page_token]

  @spec start(term()) :: {:ok, %__MODULE__{}} | {:error, atom()}
  def start(initial_request) when is_map(initial_request) and not is_struct(initial_request) do
    with {:ok, digest} <- sha512_digest(initial_request),
         do: {:ok, %__MODULE__{request_digest: digest}}
  end

  def start(_initial_request), do: {:error, :invalid_request}

  @spec next(term(), term(), term()) :: {:ok, %__MODULE__{}} | {:error, atom()}
  def next(%__MODULE__{request_digest: request_digest} = state, initial_request, page_token) do
    with {:state, true} <- {:state, valid_sha512_digest?(request_digest)},
         {:request, true} <-
           {:request, is_map(initial_request) and not is_struct(initial_request)},
         {:token, true} <- {:token, is_nil(page_token) or is_binary(page_token)},
         {:ok, digest} <- sha512_digest(initial_request),
         {:match, true} <- {:match, digest == request_digest} do
      {:ok, %{state | page_token: page_token}}
    else
      {:state, false} -> {:error, :invalid_search_state}
      {:request, false} -> {:error, :invalid_request}
      {:token, false} -> {:error, :invalid_page_token}
      {:match, false} -> {:error, :pagination_request_mutated}
      {:error, _} = error -> error
    end
  end

  def next(_state, _initial_request, _page_token), do: {:error, :invalid_search_state}

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false

  defp sha512_digest(value) do
    with {:ok, bytes} <- Canonical.encode(value) do
      {:ok, "sha512:" <> Base.encode16(:crypto.hash(:sha512, bytes), case: :lower)}
    end
  end
end
