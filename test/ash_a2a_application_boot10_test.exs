defmodule AshA2A.ApplicationBoot10Test do
  use ExUnit.Case, async: false

  alias AshA2A.Application, as: App
  alias AshA2A.Telemetry.OcelForwarder

  @ocel_id {OcelForwarder, :dispatch_stop}

  defp attached?(id), do: Enum.any?(:telemetry.list_handlers([]), &(&1.id == id))

  defp reset_handlers do
    OcelForwarder.detach()
    AshA2A.Protocol.Telemetry.OTel.detach()
  end

  setup do
    reset_handlers()
    on_exit(fn -> OcelForwarder.attach!() end)
    :ok
  end

  test "failed supervisor start leaves no handlers attached" do
    assert {:error, :boom} = App.boot([], fn [] -> {:error, :boom} end)
    refute attached?(@ocel_id)
  end

  test "durability refusal leaves no handlers attached" do
    prev = Application.get_env(:ash_a2a, :require_durable_receipts)
    Application.put_env(:ash_a2a, :require_durable_receipts, true)

    on_exit(fn ->
      if prev == nil,
        do: Application.delete_env(:ash_a2a, :require_durable_receipts),
        else: Application.put_env(:ash_a2a, :require_durable_receipts, prev)
    end)

    assert {:error, _} = App.boot([], fn [] -> {:error, :start_refused} end)
    refute attached?(@ocel_id)
  end

  test "successful supervisor start attaches handlers" do
    assert {:ok, pid} = App.boot([], fn [] -> {:ok, self()} end)
    assert pid == self()
    assert attached?(@ocel_id)
  end

  test "attach_otel returns the typed absent result or :ok, never swallows" do
    result = App.attach_otel()

    if AshA2A.Protocol.Telemetry.OTel.available?(),
      do: assert(result == :ok),
      else: assert(result == {:error, :opentelemetry_not_loaded})
  end

  test "crash of an optional child does not restart unrelated children" do
    children = Supervisor.which_children(AshA2A.Supervisor)
    pid_of = fn id -> Enum.find_value(children, fn {i, p, _, _} -> i == id && p end) end

    wasmex = pid_of.(AshA2A.GraphLaw.WasmexHost)
    store = pid_of.(AshA2A.Semantic.PackageStore)

    if is_pid(wasmex) and is_pid(store) do
      ref = Process.monitor(wasmex)
      Process.exit(wasmex, :kill)
      assert_receive {:DOWN, ^ref, :process, ^wasmex, _}, 5_000

      deadline = System.monotonic_time(:millisecond) + 5_000
      new = await_restart(deadline, wasmex)
      assert is_pid(new) and new != wasmex

      now = Supervisor.which_children(AshA2A.Supervisor)
      {_, store_now, _, _} = List.keyfind(now, AshA2A.Semantic.PackageStore, 0)
      assert store_now == store
    end
  end

  test "stop/1 detaches every handler id the application attached" do
    assert {:ok, _} = App.boot([], fn [] -> {:ok, self()} end)
    assert attached?(@ocel_id)

    assert :ok = App.stop(nil)

    refute Enum.any?(:telemetry.list_handlers([]), fn h ->
             match?({OcelForwarder, _}, h.id) or h.id == "ash-a2a-otel"
           end)
  end

  test "failed boot leaves none of our handlers attached" do
    assert {:error, :boom} = App.boot([], fn [] -> {:error, :boom} end)

    refute Enum.any?(:telemetry.list_handlers([]), fn h ->
             match?({OcelForwarder, _}, h.id) or h.id == "ash-a2a-otel"
           end)
  end

  defp await_restart(deadline, old) do
    pid =
      AshA2A.Supervisor
      |> Supervisor.which_children()
      |> Enum.find_value(fn {i, p, _, _} -> i == AshA2A.GraphLaw.WasmexHost && p end)

    cond do
      is_pid(pid) and pid != old -> pid
      System.monotonic_time(:millisecond) > deadline -> nil
      true -> await_restart(deadline, old)
    end
  end
end
