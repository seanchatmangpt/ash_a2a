# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.OcelForwarderCounters7Test do
  # The forwarder's counter state is node-global (one :persistent_term key), so
  # this module must not run beside other forwarder tests.
  use ExUnit.Case, async: false

  alias AshA2A.Telemetry.OcelForwarder

  @n 64

  test "N concurrent first-callers each increment once; none is lost" do
    :ok = OcelForwarder.reset_state!()
    assert OcelForwarder.ignored_count() == 0

    results =
      1..@n
      |> Task.async_stream(
        fn _ -> OcelForwarder.handle_event([:unmatched, :event], %{}, %{}, nil) end,
        max_concurrency: @n,
        ordered: false,
        timeout: :infinity
      )
      |> Enum.to_list()

    assert Enum.all?(results, &(&1 == {:ok, :ok}))
    assert OcelForwarder.ignored_count() == @n
  end

  test "concurrent first-callers on distinct counters do not clobber each other" do
    :ok = OcelForwarder.reset_state!()

    1..@n
    |> Task.async_stream(
      fn i ->
        if rem(i, 2) == 0 do
          OcelForwarder.handle_event([:ash_a2a, :receipt, :committed], %{}, %{}, nil)
        else
          OcelForwarder.handle_event([:unmatched, :event], %{}, %{}, nil)
        end
      end,
      max_concurrency: @n,
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()

    assert OcelForwarder.unconvertible_count() == div(@n, 2)
    assert OcelForwarder.ignored_count() == div(@n, 2)
    assert OcelForwarder.shed_count() == 0
  end

  test "config accessors return their documented types" do
    assert is_integer(OcelForwarder.ingest_timeout_ms())
    assert is_integer(OcelForwarder.log_interval_ms())
    assert is_boolean(OcelForwarder.log_body?())
    sup = OcelForwarder.task_supervisor()
    assert is_atom(sup) or is_pid(sup)
    mif = OcelForwarder.max_in_flight()
    assert mif == :infinity or (is_integer(mif) and mif > 0)
  end
end
