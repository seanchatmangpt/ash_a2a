# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc24WasmtimeGuardianTest do
  @moduledoc """
  The WasmtimeRuntime guardian kill -9s the host OS pid when the caller dies
  untrappably, and leaves unrelated processes alone on normal completion.

  Real collaborators only: a real executable shell script stands in as the
  `graphlaw_host` binary (`:binary_path` is a supported option), it records its
  own pid and `exec`s a real `sleep 300`. Callers are real processes killed with
  `Process.exit(pid, :kill)`. Liveness is observed with `kill -0` under bounded
  deadline polls.
  """
  use ExUnit.Case, async: false

  import AshA2A.TestSupport.Eventually

  alias AshA2A.GraphLaw.WasmtimeRuntime

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    if System.find_executable("sh") == nil or System.find_executable("kill") == nil or
         System.find_executable("sleep") == nil do
      flunk("SKIP-REQUIRED: sh/kill/sleep not on PATH; guardian court cannot run here")
    end

    pid_file = Path.join(tmp_dir, "host.pid")
    wasm = Path.join(tmp_dir, "fake.wasm")
    File.write!(wasm, "not-really-wasm")

    hang_host = Path.join(tmp_dir, "hang_host.sh")

    File.write!(hang_host, """
    #!/bin/sh
    echo $$ > "#{pid_file}.tmp"
    mv "#{pid_file}.tmp" "#{pid_file}"
    exec sleep 300
    """)

    File.chmod!(hang_host, 0o755)

    quick_host = Path.join(tmp_dir, "quick_host.sh")

    File.write!(quick_host, """
    #!/bin/sh
    echo '{}'
    """)

    File.chmod!(quick_host, 0o755)

    {:ok, pid_file: pid_file, wasm: wasm, hang_host: hang_host, quick_host: quick_host}
  end

  defp alive?(os_pid) do
    {_, status} = System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)
    status == 0
  end

  defp read_pid(pid_file) do
    eventually(
      fn ->
        case File.read(pid_file) do
          {:ok, s} ->
            case Integer.parse(String.trim(s)) do
              {n, _} -> n
              :error -> nil
            end

          _ ->
            nil
        end
      end,
      message: "host never recorded its pid"
    )
  end

  test "killing the caller (:kill, no after-blocks) kills the host OS process", ctx do
    caller =
      spawn(fn ->
        WasmtimeRuntime.blake3_hex("x",
          binary_path: ctx.hang_host,
          wasm_path: ctx.wasm,
          timeout: 120_000
        )
      end)

    host_pid = read_pid(ctx.pid_file)

    on_exit(fn ->
      System.cmd("kill", ["-9", Integer.to_string(host_pid)], stderr_to_stdout: true)
    end)

    assert alive?(host_pid), "host must be alive while caller is running"
    assert Process.alive?(caller)

    Process.exit(caller, :kill)

    eventually(fn -> not alive?(host_pid) end,
      timeout: 10_000,
      message: "guardian did not kill host pid #{host_pid} after caller death"
    )

    refute alive?(host_pid)
  end

  test "normal completion (:host_done) does not kill an unrelated live process", ctx do
    sleeper =
      Port.open({:spawn_executable, System.find_executable("sleep")}, [:binary, args: ["300"]])

    {:os_pid, bystander} = Port.info(sleeper, :os_pid)

    on_exit(fn ->
      System.cmd("kill", ["-9", Integer.to_string(bystander)], stderr_to_stdout: true)
    end)

    assert alive?(bystander)

    # Host exits at once with output; the call returns and the guardian is
    # released via :host_done.
    result =
      WasmtimeRuntime.blake3_hex("x",
        binary_path: ctx.quick_host,
        wasm_path: ctx.wasm,
        timeout: 30_000
      )

    assert {:error, %{code: code}} = result
    assert code in [:wasm_digest_mismatch, :malformed_result, :non_json_stdout]

    # Caller (this test process) is still alive; now run a short-lived caller
    # to completion and exit, then confirm the bystander is untouched.
    parent = self()

    {done, ref} =
      spawn_monitor(fn ->
        send(
          parent,
          {:done,
           WasmtimeRuntime.blake3_hex("y",
             binary_path: ctx.quick_host,
             wasm_path: ctx.wasm,
             timeout: 30_000
           )}
        )
      end)

    assert_receive {:done, {:error, _}}, 30_000
    assert_receive {:DOWN, ^ref, :process, ^done, :normal}, 30_000

    refute Process.alive?(done)
    assert alive?(bystander), "unrelated process must survive normal caller exit"
  end
end
