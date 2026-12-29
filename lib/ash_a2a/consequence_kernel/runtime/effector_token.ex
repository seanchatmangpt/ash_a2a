# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Runtime.EffectorToken do
  @moduledoc false
  alias AshA2A.ConsequenceKernel.Runtime.PreparedDigest
  @enforce_keys [:request_id, :effect_id, :prepared_digest, :owner]
  defstruct [:request_id, :effect_id, :prepared_digest, :owner]

  def issue(
        %{instance: %{request_id: request_id, effect_id: effect_id}} = prepared,
        owner
      )
      when not is_nil(request_id) and not is_nil(effect_id) and not is_nil(owner) do
    case PreparedDigest.fetch(prepared) do
      {:ok, digest} when is_binary(digest) and byte_size(digest) > 0 ->
        %__MODULE__{
          request_id: request_id,
          effect_id: effect_id,
          prepared_digest: digest,
          owner: owner
        }

      {:error, _} = error ->
        error

      _other ->
        {:error, :invalid_prepared_digest}
    end
  end

  def issue(_prepared, _owner), do: {:error, :invalid_prepared_effect}
end
