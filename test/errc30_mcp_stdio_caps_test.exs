# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ErrC30McpStdioCapsTest do
  @moduledoc """
  Court for the stdio transport caps of `AshA2A.Sim.MCP.Stdio`, driven through
  a real `mix run` subprocess with real piped standard input and output:

    * in-flight cap (`:sim_mcp_stdio_max_inflight`) -> -32000 `inflight_cap_exceeded`
    * duplicate in-flight request id -> -32600 `duplicate_request_id`
    * a line over 16_000_000 bytes -> -32600, the server keeps serving

  The cap env is set inside the subprocess VM only, so the test VM's
  application env is never modified (nothing to restore). The overlapping
  `sim_prove` call is a real multi-probe run, so it is still in flight when
  the next line is read from the same pipe. No sleeps: every wait is a
  deadline-bounded `receive` on the port.
  """

  use ExUnit.Case, async: false

  @moduletag :capture_log
  @await_ms 120_000

  setup_all do
    case System.find_executable("mix") do
      nil ->
        {:ok, skip: "SKIP: `mix` not on PATH; cannot spawn the stdio subprocess"}

      mix ->
        {:ok, mix: mix, skip: nil}
    end
  end

  setup context do
    if context[:skip] do
      IO.puts(:stderr, "[SKIP] #{context[:skip]}")
    end

    :ok
  end

  @tag timeout: 180_000
  test "cap 1: two overlapping tools/call give one typed refusal and one success", ctx do
    with_server(ctx, 1, fn port, buf ->
      buf = initialize(port, buf)

      send_lines(port, [
        call(1, "sim_prove"),
        call(2, "sim_info")
      ])

      {refusal, buf} = await_id(port, buf, 2)
      assert refusal["error"]["code"] == -32_000
      assert refusal["error"]["data"] == "inflight_cap_exceeded"

      {success, _buf} = await_id(port, buf, 1)
      assert is_map(success["result"])
      assert success["result"]["isError"] == false
      refute Map.has_key?(success, "error")
    end)
  end

  @tag timeout: 180_000
  test "a duplicate in-flight id is refused and the first call still succeeds", ctx do
    with_server(ctx, 64, fn port, buf ->
      buf = initialize(port, buf)

      send_lines(port, [
        call(7, "sim_prove"),
        call(7, "sim_info")
      ])

      {refusal, buf} = await_id(port, buf, 7)
      assert refusal["error"]["code"] == -32_600
      assert refusal["error"]["data"] == "duplicate_request_id"

      {success, _buf} = await_id(port, buf, 7)
      assert success["result"]["isError"] == false
    end)
  end

  @tag timeout: 600_000
  test "an over-long line is refused with -32600 and the server keeps serving", ctx do
    with_server(ctx, 64, fn port, buf ->
      buf = initialize(port, buf)

      long = :binary.copy("a", 16_000_100)
      Port.command(port, [long, "\n"])
      send_lines(port, [Jason.encode!(%{"jsonrpc" => "2.0", "id" => 55, "method" => "ping"})])

      {refusal, buf} = await_match(port, buf, &match?(%{"error" => %{"code" => -32_600}}, &1))
      assert refusal["error"]["message"] =~ "exceeds 16000000 bytes"
      assert refusal["id"] == nil

      {pong, _buf} = await_id(port, buf, 55)
      assert pong["result"] == %{}
    end)
  end

  # -- harness ---------------------------------------------------------------

  defp with_server(%{skip: skip}, _cap, _fun) when is_binary(skip), do: :ok

  defp with_server(%{mix: mix}, cap, fun) do
    script =
      "Application.put_env(:ash_a2a, :sim_mcp_stdio_max_inflight, #{cap}); " <>
        "AshA2A.Sim.MCP.Runner.main([])"

    port =
      Port.open({:spawn_executable, mix}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:cd, File.cwd!()},
        {:env, [{~c"MIX_ENV", ~c"test"}]},
        {:args, ["run", "--no-compile", "--no-deps-check", "-e", script]}
      ])

    try do
      fun.(port, "")
    after
      # Closing the port closes the child's stdin; the loop reads :eof and ends.
      if Port.info(port), do: Port.close(port)
    end
  end

  defp initialize(port, buf) do
    send_lines(port, [
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 100,
        "method" => "initialize",
        "params" => %{
          "protocolVersion" => "2025-11-25",
          "capabilities" => %{},
          "clientInfo" => %{"name" => "errc30", "version" => "0"}
        }
      }),
      Jason.encode!(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"})
    ])

    {reply, buf} = await_id(port, buf, 100)
    assert is_map(reply["result"])
    buf
  end

  defp call(id, tool) do
    Jason.encode!(%{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{"name" => tool, "arguments" => %{}}
    })
  end

  defp send_lines(port, lines), do: Port.command(port, Enum.map(lines, &[&1, "\n"]))

  defp await_id(port, buf, id), do: await_match(port, buf, &(&1["id"] == id))

  # Returns the first not-yet-consumed JSON message satisfying `pred`, plus the
  # buffer without it. Non-JSON lines (mix noise) are dropped.
  defp await_match(port, buf, pred) do
    deadline = System.monotonic_time(:millisecond) + @await_ms
    do_await(port, buf, pred, deadline)
  end

  defp do_await(port, buf, pred, deadline) do
    case take(buf, pred) do
      {:ok, msg, rest} ->
        {msg, rest}

      :none ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {^port, {:data, data}} ->
            do_await(port, buf <> data, pred, deadline)

          {^port, {:exit_status, status}} ->
            flunk(
              "subprocess exited (#{status}) before the expected reply; buffer: #{inspect(buf)}"
            )
        after
          remaining -> flunk("no matching reply within #{@await_ms}ms; buffer: #{inspect(buf)}")
        end
    end
  end

  defp take(buf, pred) do
    parts = String.split(buf, "\n")
    {complete, [partial]} = Enum.split(parts, -1)

    decoded =
      complete
      |> Enum.map(fn line ->
        case Jason.decode(line) do
          {:ok, %{} = msg} -> {line, msg}
          _ -> {line, nil}
        end
      end)

    case Enum.find_index(decoded, fn {_l, msg} -> msg && pred.(msg) end) do
      nil ->
        :none

      idx ->
        {_line, msg} = Enum.at(decoded, idx)
        rest = decoded |> List.delete_at(idx) |> Enum.map(fn {l, _} -> [l, "\n"] end)
        {:ok, msg, IO.iodata_to_binary([rest, partial])}
    end
  end
end
