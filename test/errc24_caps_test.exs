# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc24CapsTest do
  @moduledoc """
  Bounded-growth courts: the AuthZEN decision cache (10_000 entries), the sim
  email delivery/attempt logs (1_000 newest) and the sim note publication log
  (10_000 newest). Real ETS table, real Agent, real persistent_term; assertions
  are on final state only.
  """
  use ExUnit.Case, async: false

  alias AshA2A.AuthZEN.DecisionPool
  alias AshA2A.AuthZEN.Types.Decision

  @pool_cap 10_000
  @pool_table Module.concat(DecisionPool, "Cache")
  @email_cap 1_000
  @note_cap 100

  defp decision, do: %Decision{decision: true}

  defp put(i, now, ttl),
    do: DecisionPool.cache_put("pdp-#{i}", "req", decision(), now_ms: now, ttl_ms: ttl)

  describe "AuthZEN DecisionPool cap" do
    setup do
      :ok = DecisionPool.ensure_started()
      DecisionPool.cache_clear()
      on_exit(fn -> DecisionPool.cache_clear() end)
      :ok
    end

    test "table never exceeds the cap when cap + 500 distinct live keys are inserted" do
      results = for i <- 1..(@pool_cap + 500), do: put(i, 1_000, 1_000_000)

      assert :ets.info(@pool_table, :size) == @pool_cap
      assert Enum.count(results, & &1) == @pool_cap
      # first writes survive, overflow writes were refused
      assert {:ok, _} = DecisionPool.cache_get("pdp-1", "req", 2_000)
      assert :miss = DecisionPool.cache_get("pdp-#{@pool_cap + 500}", "req", 2_000)
    end

    test "expired entries are purged first, live entries survive" do
      live = 9_000
      for i <- 1..live, do: assert(put(i, 0, 1_000_000))
      for i <- (live + 1)..@pool_cap, do: assert(put(i, 0, 10))
      assert :ets.info(@pool_table, :size) == @pool_cap

      # now=100: the 1_000 entries with expiry 10 are dead; the new write fits.
      assert put(@pool_cap + 1, 100, 1_000_000)

      assert :ets.info(@pool_table, :size) == live + 1
      assert {:ok, _} = DecisionPool.cache_get("pdp-1", "req", 100)
      assert {:ok, _} = DecisionPool.cache_get("pdp-#{live}", "req", 100)
      assert :miss = DecisionPool.cache_get("pdp-#{live + 1}", "req", 100)
      assert {:ok, _} = DecisionPool.cache_get("pdp-#{@pool_cap + 1}", "req", 100)
    end
  end

  if Code.ensure_loaded?(Bandit) do
    alias AshA2A.Sim.{Email, Note}

    describe "Sim.Email log cap" do
      setup do
        email_state = Process.whereis(AshA2A.Sim.Email.State)

        if email_state == nil do
          sup =
            start_supervised!(%{
              id: :errc24_email_sup,
              start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
            })

          :ok = Email.start(sup)
          on_exit(fn -> Email.stop() end)
        end

        Email.reset_deliveries()

        on_exit(fn ->
          if Process.whereis(AshA2A.Sim.Email.State), do: Email.reset_deliveries()
        end)

        :ok
      end

      test "deliveries keep only the newest #{@email_cap}" do
        total = @email_cap + 250
        for i <- 1..total, do: Email.record_delivery("to#{i}@sim.example", "s#{i}", "t")

        %{deliveries: deliveries} = Email.deliveries()
        assert length(deliveries) == @email_cap
        assert hd(deliveries)["to"] == "to#{total - @email_cap + 1}@sim.example"
        assert List.last(deliveries)["to"] == "to#{total}@sim.example"
      end

      test "attempts keep only the newest #{@email_cap}" do
        conn = Plug.Test.conn(:get, "/email/v1/email:ingest")
        total = @email_cap + 250

        for _ <- 1..total do
          answered = Email.call(conn)
          assert answered.status == 405
        end

        %{attempts: attempts} = Email.deliveries()
        assert length(attempts) == @email_cap
        assert Enum.all?(attempts, &(&1["status"] == 405 and &1["mount"] == "email"))
      end
    end

    describe "Sim.Note publication cap" do
      setup do
        Note.reset_publications()
        Application.put_env(:ash_a2a, :sim_note_publication_cap, @note_cap)

        on_exit(fn ->
          Application.delete_env(:ash_a2a, :sim_note_publication_cap)
          Note.reset_publications()
        end)

        :ok
      end

      test "publications keep only the newest #{@note_cap} titles" do
        total = @note_cap + 200
        for i <- 1..total, do: :ok = Note.record_publication("title-#{i}")

        pubs = Note.publications()
        assert length(pubs) == @note_cap
        assert hd(pubs) == "title-#{total - @note_cap + 1}"
        assert List.last(pubs) == "title-#{total}"
      end
    end
  else
    IO.puts("[SKIP] errc24 email/note caps: Bandit not available, sim modules not compiled")
  end
end
