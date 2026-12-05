# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.StoreBehaviours11Test do
  use ExUnit.Case, async: true

  alias AshA2A.ConsequenceKernel.EffectClaimStore
  alias AshA2A.ConsequenceKernel.PreparedEffectStore

  @conformance [
    {EffectClaimStore, EffectClaimStore.Memory},
    {EffectClaimStore, EffectClaimStore.File},
    {PreparedEffectStore, PreparedEffectStore.Memory}
  ]

  for {behaviour, impl} <- @conformance do
    test "#{inspect(impl)} exports every #{inspect(behaviour)} callback" do
      behaviour = unquote(behaviour)
      impl = unquote(impl)

      assert {:module, ^behaviour} = Code.ensure_loaded(behaviour)
      assert {:module, ^impl} = Code.ensure_loaded(impl)

      callbacks = behaviour.behaviour_info(:callbacks)
      assert callbacks != []

      missing =
        Enum.reject(callbacks, fn {name, arity} -> function_exported?(impl, name, arity) end)

      assert missing == []

      assert behaviour in (impl.module_info(:attributes)
                           |> Keyword.get_values(:behaviour)
                           |> List.flatten())
    end
  end
end
