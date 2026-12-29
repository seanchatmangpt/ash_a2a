# SPDX-FileCopyrightText: 2026 ash_a2a contributors
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Source.AllowAll do
  @moduledoc """
  TEST-ONLY source: admits everything. Never configure in production.
  """

  @behaviour AshA2A.Authority.Source

  @env Mix.env()

  @impl true
  def check(actor_id, action, context, opts) do
    case env() do
      :prod -> __check__(:prod, actor_id, action, context, opts)
      current_env -> __check__(current_env, actor_id, action, context, opts)
    end
  end

  # Compile-time env, runtime release marker (RELEASE_NAME is set by mix releases),
  # or strict security preflight mode.
  defp env do
    if @env == :prod or System.get_env("RELEASE_NAME") != nil or
         AshA2A.Authority.SecurityPreflight.strict?(),
       do: :prod,
       else: @env
  end

  @doc false
  def __check__(:prod, _actor_id, _action, _context, _opts), do: {:deny, :allow_all_in_prod}
  def __check__(_env, _actor_id, _action, _context, _opts), do: :ok
end
