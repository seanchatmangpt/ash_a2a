# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.Claims.Receipt do
  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.ConsequenceKernel.Claims.ReceiptChain
  @root "sha512:root"
  @schema "sa2a.effect-claim-receipt.v1"

  def root, do: @root

  def build(%EffectClaim{} = c, event, prev \\ @root)
      when is_atom(event) and event not in [nil, true, false] do
    body = %{
      "schema" => @schema,
      "claim_id" => c.claim_id,
      "effect_id" => c.effect_id,
      "prepared_digest" => c.prepared_digest,
      "event" => Atom.to_string(event),
      "previous" => prev
    }

    with {:ok, d} <- ReceiptChain.append(prev, body), do: {:ok, Map.put(body, "chain_digest", d)}
  end

  def verify_chain([]), do: {:error, :receipt_chain_invalid}

  def verify_chain(rs) when is_list(rs) do
    Enum.reduce_while(rs, {:ok, @root, nil}, fn
      r, {:ok, p, expected_id} when is_map(r) ->
        verify_link(r, p, expected_id)

      _, _ ->
        {:halt, {:error, :receipt_chain_invalid}}
    end)
    |> case do
      {:ok, _, _} -> :ok
      e -> e
    end
  end

  def verify_chain(_), do: {:error, :receipt_chain_invalid}

  defp verify_link(r, p, expected_id) do
    with {:ok, id} <- link_identity(r),
         true <- is_nil(expected_id) or id === expected_id,
         e = Map.delete(r, "chain_digest"),
         true <- ct_eq?(Map.get(e, "previous"), p),
         {:ok, d} <- ReceiptChain.append(p, e),
         true <- ct_eq?(Map.get(r, "chain_digest"), d) do
      {:cont, {:ok, d, id}}
    else
      false -> {:halt, {:error, :receipt_chain_invalid}}
      :error -> {:halt, {:error, :receipt_chain_invalid}}
      {:error, _reason} -> {:halt, {:error, :receipt_chain_invalid}}
    end
  end

  defp ct_eq?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: :crypto.hash_equals(a, b)

  defp ct_eq?(_a, _b), do: false

  defp link_identity(%{
         "schema" => @schema,
         "claim_id" => cid,
         "effect_id" => eid,
         "prepared_digest" => pd
       })
       when is_binary(cid) and cid != "" and is_binary(eid) and eid != "" and is_binary(pd) and
              pd != "" do
    {:ok, {@schema, cid, eid, pd}}
  end

  defp link_identity(_), do: :error
end
