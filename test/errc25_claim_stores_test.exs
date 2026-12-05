# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc25ClaimStoresTest do
  @moduledoc """
  ERRC25 courts for the two claim stores, on real files and real processes.

  `EffectClaimStore.File`: a shaped-but-corrupt file yields `claims_corrupt`
  (never a crash, file untouched); an unmatched call is `invalid_request`;
  transitions give distinct `effect_claim_not_found` / `effect_claim_state_mismatch`.

  `EffectClaimStore.DurableFile`: negative generation, fence-raised completion,
  results that are funs, and an unrenameable stale lock bounded by the acquire
  deadline. DurableFile refuses volatile tmp roots, so its directories live
  under the mix build path (same convention as the sibling durable courts).
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.Claims.EffectClaim
  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.ConsequenceKernel.EffectClaimStore.File, as: FileStore

  @key :binary.copy(<<7>>, 32)
  @env [:claim_store_key, :claim_store_lock_timeout_ms, :claim_store_lock_stale_ms]

  setup do
    prev =
      for k <- @env do
        case Application.fetch_env(:ash_a2a, k) do
          {:ok, v} -> {k, {:ok, v}}
          :error -> {k, :error}
        end
      end

    Application.put_env(:ash_a2a, :claim_store_key, @key)

    on_exit(fn ->
      for {k, p} <- prev do
        case p do
          {:ok, v} -> Application.put_env(:ash_a2a, k, v)
          :error -> Application.delete_env(:ash_a2a, k)
        end
      end
    end)

    :ok
  end

  defp claim(n, state \\ :claimed) do
    %EffectClaim{
      claim_id: "claim-#{n}",
      request_id: "req-#{n}",
      effect_id: "effect-#{n}",
      prepared_digest: "pd-#{n}",
      subject_digest: "sd-#{n}",
      owner: "owner",
      state: state,
      issued_at_ms: 1,
      mac: "mac"
    }
  end

  defp durable_dir(tag) do
    d =
      Path.join([
        Mix.Project.build_path(),
        "durable_courts",
        "errc25_#{tag}_#{System.unique_integer([:positive])}"
      ])

    Elixir.File.mkdir_p!(d)

    on_exit(fn ->
      Elixir.File.chmod(d, 0o755)
      Elixir.File.rm_rf!(d)
    end)

    d
  end

  describe "EffectClaimStore.File" do
    @describetag :tmp_dir

    test "corrupt-but-shaped file (non-list receipts) refuses ops, survives, leaves file intact",
         %{tmp_dir: tmp} do
      path = Path.join(tmp, "claims.bin")

      bin =
        :erlang.term_to_binary(%{claims: %{}, effects: %{}, receipts: %{"c" => :not_a_list}})

      Elixir.File.write!(path, bin)

      pid = start_supervised!({FileStore, path: path})

      assert {:error, :claims_corrupt} = FileStore.fetch(pid, "c")
      assert {:error, :claims_corrupt} = FileStore.put(pid, claim(1))
      assert {:error, :claims_corrupt} = FileStore.receipts(pid, "c")
      assert {:error, :claims_corrupt} = FileStore.append_receipt(pid, "c", %{})
      assert {:error, :claims_corrupt} = FileStore.transition(pid, "c", :claimed, :doing)
      assert Process.alive?(pid)
      assert Elixir.File.read!(path) == bin
    end

    test "unmatched call and non-claim put are invalid_request", %{tmp_dir: tmp} do
      pid = start_supervised!({FileStore, path: Path.join(tmp, "c.bin")})

      assert {:error, :invalid_request} = GenServer.call(pid, :bogus)
      assert {:error, :invalid_request} = FileStore.put(pid, :not_a_claim)
      assert Process.alive?(pid)
    end

    test "transition errors are distinct: not_found vs state_mismatch", %{tmp_dir: tmp} do
      pid = start_supervised!({FileStore, path: Path.join(tmp, "c.bin")})
      c = claim(1)
      assert :ok = FileStore.put(pid, c)

      assert {:error, :effect_claim_not_found} =
               FileStore.transition(pid, "claim-missing", :claimed, :doing)

      assert {:error, :effect_claim_state_mismatch} =
               FileStore.transition(pid, c.claim_id, :doing, :claimed)

      assert {:ok, %EffectClaim{state: :claimed}} = FileStore.fetch(pid, c.claim_id)
    end
  end

  describe "EffectClaimStore.DurableFile" do
    test "negative generation is invalid_generation and writes nothing" do
      dir = durable_dir("neg")

      assert {:error, :invalid_generation} = DurableFile.claim("d1", -1, dir)
      assert :not_found = DurableFile.fetch("d1", dir)
    end

    test "complete after the fence was raised is stale_generation and stays claimed" do
      dir = durable_dir("fence")

      assert :ok = DurableFile.claim("low", 1, dir)
      assert :ok = DurableFile.claim("high", 5, dir)
      assert {:error, :stale_generation} = DurableFile.complete("low", :r, dir)
      assert {:ok, %{state: :claimed, generation: 1}} = DurableFile.fetch("low", dir)
      assert :ok = DurableFile.complete("high", :r, dir)
      assert {:ok, %{state: :complete, result: :r}} = DurableFile.fetch("high", dir)
    end

    test "a fun result reads back or is claim_result_corrupt for that digest only" do
      dir = durable_dir("fun")

      assert :ok = DurableFile.claim("funny", 1, dir)
      assert :ok = DurableFile.claim("plain", 1, dir)
      assert :ok = DurableFile.complete("funny", fn x -> x + 1 end, dir)
      assert :ok = DurableFile.complete("plain", %{ok: [1, 2, 3]}, dir)

      case DurableFile.fetch("funny", dir) do
        {:ok, %{state: :complete, result: f}} -> assert is_function(f, 1)
        {:error, :claim_result_corrupt} -> :ok
      end

      assert {:ok, %{state: :complete, result: %{ok: [1, 2, 3]}}} =
               DurableFile.fetch("plain", dir)

      assert :ok = DurableFile.claim("later", 2, dir)
    end

    test "unrenameable stale lock does not spin past the acquire deadline" do
      dir = durable_dir("lock")
      Application.put_env(:ash_a2a, :claim_store_lock_timeout_ms, 300)
      Application.put_env(:ash_a2a, :claim_store_lock_stale_ms, 1_000)

      # Holder-less stale lock: eligible for age-only reaping, whose rename the
      # read-only parent refuses.
      lock = Path.join(dir, "lock")
      Elixir.File.mkdir_p!(Path.join(dir, "claims"))
      Elixir.File.mkdir_p!(lock)
      Elixir.File.touch!(lock, {{2020, 1, 1}, {0, 0, 0}})
      Elixir.File.chmod!(dir, 0o555)

      if Elixir.File.write(Path.join(dir, "probe"), "x") == :ok do
        IO.puts("[SKIP] chmod 0555 not enforced (running as root?); rename-failure court not run")
      else
        t0 = System.monotonic_time(:millisecond)

        assert {:error, {:claim_store_lock_held, _}} = DurableFile.claim("d1", 1, dir)

        elapsed = System.monotonic_time(:millisecond) - t0
        assert elapsed < 5_000
        assert Elixir.File.dir?(lock)
      end
    end
  end
end
