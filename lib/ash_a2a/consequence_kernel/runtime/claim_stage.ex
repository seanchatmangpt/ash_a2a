# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Runtime.ClaimStage do
  @moduledoc """
  Request and effect claims on the prepared-effect journal: `claim_request/3` and `finalize/2` are
  the two halves, `run/3` is both in order.
  """
  alias AshA2A.ConsequenceKernel.Runtime.{PreparedDigest, StoreHandle}

  def claim_request(store, prepared, owner) do
    with {:ok, _digest} <- PreparedDigest.fetch(prepared),
         {:ok, request_id} <- fetch_id(prepared, :request_id, owner) do
      StoreHandle.call(store, :claim_request, [request_id, owner])
    end
  end

  def finalize(store, prepared) do
    with {:ok, digest} <- PreparedDigest.fetch(prepared),
         do: StoreHandle.call(store, :transition, [digest, :prepared, :claimed])
  end

  def run(store, prepared, owner) do
    with {:ok, _digest} <- PreparedDigest.fetch(prepared),
         {:ok, _request_id} <- fetch_id(prepared, :request_id, owner),
         {:ok, effect_id} <- fetch_id(prepared, :effect_id, owner),
         :ok <- claim_request(store, prepared, owner),
         :ok <- StoreHandle.call(store, :claim_effect, [effect_id, owner]),
         do: finalize(store, prepared)
  end

  defp fetch_id(%{instance: instance}, field, owner)
       when is_map(instance) and not is_nil(owner) do
    case Map.get(instance, field) do
      id when is_binary(id) and byte_size(id) > 0 -> {:ok, id}
      _ -> {:error, :invalid_prepared_effect}
    end
  end

  defp fetch_id(_prepared, _field, _owner), do: {:error, :invalid_prepared_effect}
end
