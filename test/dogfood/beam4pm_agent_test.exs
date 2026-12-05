# SPDX-FileCopyrightText: 2026 ash_a2a contributors
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Dogfood.Beam4pmAgentTest do
  @moduledoc """
  Dogfood court: ash_a2a's own client against beam4pm's live A2A agent.

  beam4pm is a separate server (`scripts/beam4pm_up.sh`); ash_a2a never
  compiles it. Needs `BEAM4PM_A2A_URL` (e.g. http://127.0.0.1:4211/a2a). The
  tests are tagged `:requires_beam4pm_a2a` (and `:external_api`, excluded by
  default in test_helper.exs). When they are included and the prerequisite is
  absent or unreachable they FAIL naming it; opt out with
  `mix test --exclude requires_beam4pm_a2a`.

  beam4pm pins an older ash_a2a (git ref 99280b85), so results are
  old-server / new-client interop: a failure is a finding, not a test bug.
  """
  use ExUnit.Case, async: false

  @moduletag :external_api
  @moduletag :serial
  @moduletag :requires_beam4pm_a2a

  alias AshA2A.Protocol.{Client, Message, Part}

  setup do
    case System.get_env("BEAM4PM_A2A_URL") do
      nil ->
        flunk(
          "MISSING PREREQUISITE: BEAM4PM_A2A_URL unset (run scripts/beam4pm_up.sh); " <>
            "exclude with `mix test --exclude requires_beam4pm_a2a`"
        )

      url ->
        if reachable?(url) do
          {:ok, url: url}
        else
          flunk(
            "MISSING PREREQUISITE: beam4pm A2A agent not reachable at #{url} " <>
              "(run scripts/beam4pm_up.sh); exclude with " <>
              "`mix test --exclude requires_beam4pm_a2a`"
          )
        end
    end
  end

  test "discovers beam4pm's agent card with skills", %{url: url} do
    assert {:ok, card} = Client.discover(url)
    assert card.name == "beam4pm_a2a_agent"
    assert length(card.skills) > 0

    IO.puts(
      "[dogfood] card: #{length(card.skills)} skills, protocol_version=#{inspect(Map.get(card, :protocol_version))}"
    )
  end

  test "sends a :read skill and decodes a result", %{url: url} do
    msg =
      struct(Message.new_user([Part.Text.new("go")]),
        metadata: %{"skill" => "BeamPM.Ash.Resources.OcelEvent.read"}
      )

    result = Client.send_message(url, msg)
    IO.puts("[dogfood] send_message -> #{inspect(result, limit: 6, printable_limit: 200)}")
    assert {:ok, _task_or_message} = result
  end

  defp reachable?(url) do
    case Req.get(url <> "/.well-known/agent-card.json", retry: false, receive_timeout: 3_000) do
      {:ok, %{status: 200}} -> true
      _ -> false
    end
  end
end
