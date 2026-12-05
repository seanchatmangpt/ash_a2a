# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc26SiemDeliveryTest do
  @moduledoc """
  Court for `AshA2A.Telemetry.SIEM` delivery envelope: typed raise collapse,
  async reply contract, unknown platform, and caller non-blocking under retry
  backoff. Adapters below are hand-written real implementations of the
  `AshA2A.Telemetry.SIEM` behaviour (not mocks); assertions are on final
  returned/received values.
  """
  use ExUnit.Case, async: true

  import AshA2A.TestSupport.Eventually, only: [eventually: 2]

  defmodule RaisingAdapter do
    @behaviour AshA2A.Telemetry.SIEM
    def platform, do: :raising_adapter
    def validate_config(config), do: {:ok, config}
    def send_events(_events, _config), do: raise("worker boom")
  end

  defmodule OkAdapter do
    @behaviour AshA2A.Telemetry.SIEM
    def platform, do: :ok_adapter
    def validate_config(config), do: {:ok, config}
    def send_events(_events, _config), do: {:ok, 200}
  end

  defmodule FlakyAdapter do
    @behaviour AshA2A.Telemetry.SIEM
    def platform, do: :flaky_adapter
    def validate_config(config), do: {:ok, config}
    def send_events(_events, _config), do: {:error, {:http_status, 503}}
  end

  defp event(n) do
    %{
      "event_id" => "e#{n}",
      "event_type" => "dispatch",
      "event_time" => "2026-11-30T00:00:00Z",
      "attributes" => %{}
    }
  end

  defp poll_message do
    eventually(
      fn ->
        receive do
          {:siem_delivery, _, _} = msg -> msg
        after
          0 -> nil
        end
      end,
      timeout: 10_000,
      message: "no :siem_delivery message arrived"
    )
  end

  describe "deliver/3" do
    test "worker raise collapses into typed siem_delivery_failed/raised" do
      assert {:error, {:siem_delivery_failed, :raising_adapter, {:raised, _}}} =
               AshA2A.Telemetry.SIEM.deliver(RaisingAdapter, [event(1)], [])
    end

    test "unknown platform atom and non-atom both return :unknown_platform" do
      assert {:error, :unknown_platform} =
               AshA2A.Telemetry.SIEM.deliver(:no_such_platform, [event(1)], [])

      assert {:error, :unknown_platform} =
               AshA2A.Telemetry.SIEM.deliver("splunk_hec", [event(1)], [])
    end

    test "successful adapter returns a report" do
      assert {:ok, %{platform: :ok_adapter, events: 2, batches: 1, http_requests: 1}} =
               AshA2A.Telemetry.SIEM.deliver(OkAdapter, [event(1), event(2)], [])
    end
  end

  describe "deliver_async/4" do
    test "unknown platform returns :unknown_platform and sends nothing" do
      assert {:error, :unknown_platform} =
               AshA2A.Telemetry.SIEM.deliver_async(:no_such_platform, [event(1)], [])

      refute_received {:siem_delivery, _, _}
    end

    test "returns {:ok, ref} and later sends {:siem_delivery, ref, result}" do
      assert {:ok, ref} = AshA2A.Telemetry.SIEM.deliver_async(OkAdapter, [event(1)], [])
      assert is_reference(ref)

      assert {:siem_delivery, ^ref, {:ok, %{platform: :ok_adapter, events: 1}}} =
               poll_message()
    end

    test "raising worker result arrives as typed error message" do
      {:ok, ref} = AshA2A.Telemetry.SIEM.deliver_async(RaisingAdapter, [event(1)], [])

      assert {:siem_delivery, ^ref,
              {:error, {:siem_delivery_failed, :raising_adapter, {:raised, _}}}} =
               poll_message()
    end

    test "reply_to receives the result instead of the caller" do
      parent = self()

      receiver =
        spawn_link(fn ->
          receive do
            {:siem_delivery, _, _} = msg -> send(parent, {:forwarded, msg})
          end
        end)

      {:ok, ref} = AshA2A.Telemetry.SIEM.deliver_async(OkAdapter, [event(1)], [], receiver)

      assert_receive {:forwarded, {:siem_delivery, ^ref, {:ok, _}}}, 5_000
      refute_received {:siem_delivery, _, _}
    end

    test "caller is not blocked by retry backoff; result arrives after retries exhaust" do
      # Worker backoff totals 300 + 600 ms; the call itself must return at once
      # and the worker's result must not yet be in the mailbox (it cannot be:
      # the worker is parked on its backoff timer).
      config = [max_retries: 2, backoff_base_ms: 300, max_backoff_ms: 5_000]

      started = System.monotonic_time(:millisecond)
      {:ok, ref} = AshA2A.Telemetry.SIEM.deliver_async(FlakyAdapter, [event(1)], config)
      returned_in = System.monotonic_time(:millisecond) - started

      refute_received {:siem_delivery, _, _}
      assert returned_in < 300

      assert {:siem_delivery, ^ref,
              {:error,
               {:siem_delivery_failed, :flaky_adapter,
                %{attempts: 3, reason: {:http_status, 503}, unflushed_events: 0}}}} =
               poll_message()
    end
  end
end
