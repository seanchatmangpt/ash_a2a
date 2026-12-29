# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.AuthorityRevalidation do
  @moduledoc false

  def check(
        authority,
        %{
          instance: %{subject_digest: subject_digest},
          consequence_class: consequence_class,
          authority_epoch: authority_epoch
        },
        principal
      )
      when is_atom(authority) and authority not in [nil, false, true] and
             is_binary(subject_digest) and byte_size(subject_digest) > 0 and
             is_atom(consequence_class) and consequence_class not in [nil, false, true] and
             is_integer(authority_epoch) and authority_epoch >= 0 and
             not is_nil(principal) do
    if Code.ensure_loaded?(authority) and function_exported?(authority, :revalidate, 4) do
      case authority.revalidate(
             principal,
             subject_digest,
             consequence_class,
             authority_epoch
           ) do
        :ok -> :ok
        {:ok, _} = ok -> ok
        {:error, _} = error -> error
        _other -> {:error, :authority_unknown_decision}
      end
    else
      {:error, :authority_unknown_decision}
    end
  end

  def check(_authority, _prepared, _principal), do: {:error, :authority_unknown_decision}
end
