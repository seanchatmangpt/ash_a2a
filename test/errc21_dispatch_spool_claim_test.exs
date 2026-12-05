defmodule AshA2A.Errc21DispatchSpoolClaimTest do
  use ExUnit.Case, async: true

  alias AshA2A.C2.ClaimStoreETS
  alias AshA2A.ConsequenceKernel.Closure.DispatcherPolicy
  alias AshA2A.Email.Sender.Spool

  describe "DispatcherPolicy.classify/1" do
    test "known kinds classify" do
      assert DispatcherPolicy.classify(:dispatch) == :consequence
      assert DispatcherPolicy.classify(:dispatch_observe) == :observation
    end

    test "unknown input yields typed refusal, never raises" do
      for bad <- [:nope, "dispatch", nil, 42, %{a: 1}, {:dispatch}, []] do
        assert DispatcherPolicy.classify(bad) ==
                 {:error, {:refused, :unknown_dispatch_kind, bad}}
      end
    end
  end

  describe "Spool with non-binary header keys" do
    defp msg(headers) do
      %{from: "a@example.com", to: "b@example.com", subject: "s", body: "hello", headers: headers}
    end

    test "deliver refuses every invalid header shape and leaves no files" do
      dir = Path.join(System.tmp_dir!(), "errc21_spool_bad_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      bad_headers = [
        %{:atom_key => "v", "X-Ok" => "1", 5 => "n"},
        %{"" => "v"},
        %{"Bad Key" => "v"},
        %{"Bad:Key" => "v"},
        %{"Bad\0Key" => "v"},
        %{"X-K" => "a\r\nBcc: evil@example.com"},
        %{"X-K" => "a\nb"},
        %{"X-K" => "a\0b"},
        %{"X-K" => 5}
      ]

      for h <- bad_headers do
        assert {:error, {:invalid_message, :headers}} = Spool.deliver(msg(h), spool_dir: dir)
      end

      leftovers = if File.dir?(dir), do: File.ls!(dir), else: []
      assert leftovers == []
    end

    test "deliver writes valid headers into the .eml" do
      dir = Path.join(System.tmp_dir!(), "errc21_spool_ok_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      assert {:ok, %{path: path}} =
               Spool.deliver(msg(%{"X-Ok" => "1", "X-Two" => "2"}), spool_dir: dir)

      out = File.read!(path)
      assert out =~ "X-Ok: 1\r\n"
      assert out =~ "X-Two: 2\r\n"
      assert out =~ "\r\n\r\nhello"

      assert Enum.all?(File.ls!(dir), &String.ends_with?(&1, ".eml"))
    end

    test "validate_headers returns typed error" do
      assert Spool.validate_headers(msg(%{:atom_key => "v"})) ==
               {:error, {:invalid_message, :headers}}

      assert Spool.validate_headers(msg(%{"K" => "v"})) == :ok
    end

    test "deliver returns typed error and writes nothing" do
      dir = Path.join(System.tmp_dir!(), "errc21_spool_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)

      assert {:error, {:invalid_message, :headers}} =
               Spool.deliver(msg(%{:atom_key => "v"}), spool_dir: dir)

      refute File.exists?(dir) and File.ls!(dir) != []
    end
  end

  describe "ClaimStoreETS released-entry eviction" do
    test "released entries stay bounded by max_entries" do
      max = 5
      name = :"claim_store_errc21_#{System.unique_integer([:positive])}"
      pid = start_supervised!({ClaimStoreETS, name: name, max_entries: max})
      parent = self()

      for i <- 1..30 do
        {owner, ref} =
          spawn_monitor(fn ->
            send(parent, {:claimed, i, ClaimStoreETS.claim(name, {:digest, i}, i)})
          end)

        assert_receive {:claimed, ^i, :ok}, 2_000
        assert_receive {:DOWN, ^ref, :process, ^owner, _}, 2_000
      end

      # Drain: wait (bounded, deadline) until the store has processed every DOWN.
      deadline = System.monotonic_time(:millisecond) + 5_000
      state = await_monitors_empty(pid, deadline)

      assert :ets.info(state.table, :size) <= max
    end

    test "claim at or below the eviction floor is refused :stale_generation" do
      max = 3
      name = :"claim_store_errc21_floor_#{System.unique_integer([:positive])}"
      pid = start_supervised!({ClaimStoreETS, name: name, max_entries: max})
      parent = self()

      for i <- 1..10 do
        {owner, ref} =
          spawn_monitor(fn ->
            send(parent, {:claimed, i, ClaimStoreETS.claim(name, {:digest, i}, i)})
          end)

        assert_receive {:claimed, ^i, :ok}, 2_000
        assert_receive {:DOWN, ^ref, :process, ^owner, _}, 2_000
      end

      state = await_monitors_empty(pid, System.monotonic_time(:millisecond) + 5_000)
      assert state.floor >= 1
      assert :ets.info(state.table, :size) <= max

      # Unseen digest at the floor: its tombstone may have been evicted, so refuse.
      assert {:error, :stale_generation} =
               ClaimStoreETS.claim(name, {:digest, :fresh}, state.floor)

      assert {:error, :stale_generation} = ClaimStoreETS.claim(name, {:digest, :fresh}, 0)
      # Evicted digest with old generation is refused, not re-admitted.
      assert {:error, :stale_generation} = ClaimStoreETS.claim(name, {:digest, 1}, 1)
      # Above the floor is lawful.
      assert :ok = ClaimStoreETS.claim(name, {:digest, :fresh}, state.floor + 1)
    end

    defp await_monitors_empty(pid, deadline) do
      state = :sys.get_state(pid)

      cond do
        map_size(state.monitors) == 0 -> state
        System.monotonic_time(:millisecond) > deadline -> flunk("DOWN messages not processed")
        true -> await_monitors_empty(pid, deadline)
      end
    end
  end
end
