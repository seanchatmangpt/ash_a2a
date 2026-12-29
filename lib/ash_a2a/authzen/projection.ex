# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.Projection do
  @moduledoc """
  Projects an `AshA2A.C2.PreparedEffect` into an AuthZEN request by `from_effect/2`,
  carrying principal and effect digest as policy inputs. A projection only asks the PDP
  a question; its answer is evidence, not authority.
  """

  alias AshA2A.AuthZEN.Types
  alias AshA2A.C2.PreparedEffect

  def from_effect(effect, context \\ %{})

  def from_effect(
        %PreparedEffect{principal: p, capability: c, digest: d} = effect,
        context
      )
      when is_map(context) and not is_struct(context) and
             is_binary(d) and byte_size(d) == 135 and
             (is_binary(p) or (is_atom(p) and not is_nil(p) and not is_boolean(p))) and
             (is_binary(c) or (is_atom(c) and not is_nil(c) and not is_boolean(c))) do
    principal = to_string(p)
    capability = to_string(c)

    with true <- valid_sha512_digest?(d),
         true <- String.trim(principal) != "",
         true <- String.trim(capability) != "",
         {:ok, portable} <- PreparedEffect.portable_view(effect) do
      {:ok,
       %Types.Request{
         subject: %Types.Entity{type: "sa2a-principal", id: principal},
         action: %Types.Action{name: capability},
         resource: %Types.Entity{
           type: "sa2a-prepared-effect",
           id: d,
           properties: %{"effect_digest" => d, "subject" => portable["subject"]}
         },
         context:
           context
           |> Map.delete(:sa2a)
           |> Map.merge(%{
             "sa2a" => %{
               "effect_digest" => d,
               "principal" => principal,
               "prepared_effect_version" => effect.version
             }
           })
       }}
    else
      false -> {:error, :invalid_effect}
      {:error, _} = error -> error
    end
  end

  def from_effect(_effect, _context), do: {:error, :invalid_effect}

  defp valid_sha512_digest?(<<"sha512:", hex::binary>>) when byte_size(hex) == 128 do
    Regex.match?(~r/\A[0-9a-f]{128}\z/, hex)
  end

  defp valid_sha512_digest?(_), do: false
end
