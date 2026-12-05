# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Reactor.ExecuteCommand do
  @moduledoc """
  Reactor step adapter for the receipted AshA2A command boundary.

  Reactor coordinates the step; it does not gain independent authority or
  call `AshA2A.Dispatcher` directly. All command execution remains routed
  through `AshA2A.CommandBus`.
  """

  use Reactor.Step

  @impl true
  def run(arguments, context, options) do
    with {:ok, command} <- fetch_arg(arguments, :command),
         {:ok, message} <- fetch_arg(arguments, :message),
         {:ok, resource_or_domain} <- fetch_arg(arguments, :resource_or_domain) do
      bus_opts =
        options
        |> Keyword.get(:command_bus_opts, [])
        |> Keyword.put_new(:history, Map.get(context, :a2a_history, []))
        |> Keyword.put_new(:auth_identity, Map.get(context, :a2a_auth_identity))

      AshA2A.CommandBus.run(command, message, resource_or_domain, bus_opts)
    end
  end

  defp fetch_arg(arguments, key) do
    case Map.fetch(arguments, key) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, %{code: :invalid_command_input, detail: "missing argument #{key}"}}
    end
  end

  @impl true
  def compensate(reason, arguments, _context, options) do
    # Log or trigger compensation event if the step executed or failed downstream
    command = Map.get(arguments, :command)

    if command && is_map(command) do
      :telemetry.execute(
        [:ash_a2a, :reactor, :compensate],
        %{count: 1},
        %{
          command_id: Map.get(command, :id),
          reason: reason,
          options: options
        }
      )
    end

    :ok
  end
end
