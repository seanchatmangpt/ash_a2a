# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.BurnIn.Soak do
  # Pinned constants must precede the moduledoc: the docs interpolate them,
  # and a module attribute is only readable after its definition.
  @default_cycles 200
  @default_churn_every 10
  @ticks_per_cycle 2
  @replay_events 1000
  @replay_budget_ms 5000

  @moduledoc """
  COURT-07 simulated quiet-host burn-in: a deterministic bounded soak
  harness (Phase-0 honest).

  `run/1` executes `cycles` (default #{@default_cycles}) fully deterministic
  burn-in cycles against the real pplan collaborators, with every timestamp
  entering through the injected `:now_fn` integer clock. **The soak loop
  performs zero wall-clock reads**: all time is the caller-injected exact
  integer clock (default: a deterministic counter advancing 60 exact seconds
  per read -- no clock read, no sleep, no timing-based coordination anywhere
  in the loop).

  Per cycle, the soak drives the real collaborators:

    1. an anonymous `AshPPlan.Cron.Lease` arbiter GenServer: acquire ->
       complete ticks sealed onto the receipt digest chain (`prev_digest`
       law, CRON-E003 class), each tick with its own injected integer
       instant;
    2. an anonymous `AshPPlan.Breaker`: one admitted actuation, a
       blast-radius ceiling trip (`HWC-E008`), the typed open-state admit
       refusal, the typed early-probe refusal (`HWC-E009` cool-down law),
       a probe pass restoring CLOSED, and a refusal-spike trip (`HWC-E008`
       `:refusal_spike`);
    3. one `AshA2A.HumanOracle.Quorum.reconcile/2` approved verdict batch
       and one typed `:quorum_unmet` refusal batch, both bound to the
       lease chain's sealed digest.

  Every `churn_every` cycles (default #{@default_churn_every}) a churn event
  restarts a lease process: the cycle's arbiter is stopped synchronously and
  a fresh anonymous incarnation runs one further tick with the chain
  restarted from seq 1 (the modeled restart-recovery path).

  After the final cycle the soak audits leaks:

    * zero leaked **named** ETS tables attributable to the soak
      (`:ets.all/0` baseline diff over the soak window, filtered to
      `named_table` -- the lease's private tables are anonymous and die
      with their GenServer owner);
    * zero leaked processes: the full `Process.list/0` count delta across
      the soak window, plus a hard check that every GenServer pid the soak
      started is dead (each stop is a synchronous `GenServer.stop/3`, so
      the pid check is exact, not timing-based).

  The offline replay probe is the ONE legitimate wall-clock observation in
  the module, disclosed here per the burn-in law: a #{@replay_events}-event
  canonical SHA-512 digest chain (each link `SHA-512(raw(prev) <> event)`,
  every digest in canonical RFC 6920 `ni:` form through
  `AshA2A.Genesis.DigestCanon.encode_canon/1`) is generated, every link is
  re-verified through the public `verify_chain/1`, and the wall-clock cost
  of that re-verification is measured once with `System.monotonic_time/1`.
  The budget law is `< #{@replay_budget_ms} ms`; `run/1` reports the
  measured integer in the summary and the court asserts the bound.

  Refusal laws use the consequence_kernel registered vocabulary: exact
  integer only (`canonical_float_forbidden` / `canonical_type_forbidden`,
  both `:blocked_invalid` class), and digest-chain integrity
  (`canonical_digest_mismatch`, `:blocked_invalid`). Zero new wire codes,
  zero B-9 deferred band atoms.

  Summary shape: `{:ok, %{cycles, churns, replay_ms, replay_events,
  digest_links_verified, leaks: %{ets_named, ets_total, processes,
  pids_alive}}}` -- on a green soak `leaks` is all zeros and an empty pid
  list.

  `:ash_pplan` is an optional dep; the calls compile under
  `Code.ensure_loaded?/1` discipline via `@compile {:no_warn_undefined,
  ...}` and require the `AshPPlan.Cron.Lease` / `AshPPlan.Breaker` modules
  at soak runtime (path mode `ASH_A2A_LOCAL_DEPS=1`, or a pin carrying both
  modules).
  """

  @moduledoc since: "26.12.15"

  @compile {:no_warn_undefined, [AshPPlan.Cron.Lease, AshPPlan.Breaker]}

  alias AshA2A.Genesis.DigestCanon
  alias AshA2A.HumanOracle.Quorum

  @chain_domain "RFC-BURNIN-0001|SOAK-CHAIN|v1|"
  @genesis_raw :crypto.hash(:sha512, @chain_domain <> "genesis")

  @typedoc "Injected exact-integer clock: zero-arity fn; the loop reads no clock."
  @type now_fn :: (-> integer())

  @typedoc "One digest-chain link: event bytes plus the canonical ni-form link digest."
  @type chain_link :: %{:index => pos_integer(), :event => binary(), :digest => String.t()}

  @typedoc "Green soak summary."
  @type summary :: %{
          cycles: pos_integer(),
          churns: non_neg_integer(),
          replay_ms: non_neg_integer(),
          replay_events: pos_integer(),
          digest_links_verified: pos_integer(),
          leaks: %{
            ets_named: non_neg_integer(),
            ets_total: non_neg_integer(),
            processes: integer(),
            pids_alive: [pid()]
          }
        }

  # -- public API

  @doc """
  Runs the deterministic bounded soak.

  Options:

    * `:cycles` -- exact non-negative integer (default #{@default_cycles}).
      A float is a typed refusal; any other non-integer type is a typed
      refusal; both refuse before any process starts.
    * `:churn_every` -- exact positive integer (default
      #{@default_churn_every}); the churn-restart cadence.
    * `:now_fn` -- zero-arity injected integer clock (default: a
      deterministic counter advancing 60 exact seconds per read). The soak
      loop itself never reads a clock.
    * `:replay_events` -- exact positive integer (default
      #{@replay_events}); digest-chain length for the replay probe.

  Returns `{:ok, summary}` (shape in the moduledoc) or a typed refusal map
  with a consequence_kernel registered `:reason` atom.
  """
  @doc since: "26.12.15"
  @spec run(keyword()) :: {:ok, summary()} | {:error, map()}
  def run(opts \\ []) when is_list(opts) do
    with {:ok, cfg} <- validate_opts(opts) do
      soak(cfg)
    end
  end

  @doc """
  Builds the canonical SHA-512 digest chain over `events` (list of binary
  event payloads): link 1 is `SHA-512(genesis <> event_1)`, link i is
  `SHA-512(raw_{i-1} <> event_i)`, every digest in canonical RFC 6920
  `ni:` form via `AshA2A.Genesis.DigestCanon.encode_canon/1`.

      iex> chain = AshA2A.BurnIn.Soak.digest_chain([<<1>>, <<2>>])
      iex> [%{index: 1}, %{index: 2}] = chain
      [%{index: 1}, %{index: 2}]
      iex> {:ok, %{links_verified: 2}} = AshA2A.BurnIn.Soak.verify_chain(chain)
      {:ok, %{links_verified: 2}}

  """
  @doc since: "26.12.15"
  @spec digest_chain([binary()]) :: [chain_link()]
  def digest_chain(events) when is_list(events) do
    genesis = @genesis_raw

    # Enum.scan would feed the previous EMITTED link map (not the previous
    # raw) as the accumulator; map_reduce keeps the raw chain explicit,
    # mirroring verify_chain/1.
    {links, _final_raw} =
      Enum.map_reduce(events, genesis, fn event, prev_raw ->
        raw = :crypto.hash(:sha512, prev_raw <> event)
        {:ok, digest} = DigestCanon.encode_canon(raw)
        link = %{event: event, digest: digest, index: 0}
        {link, raw}
      end)

    links
    |> Enum.with_index(1)
    |> Enum.map(fn {link, index} -> Map.put(link, :index, index) end)
  end

  @doc """
  Re-verifies every link of a digest chain: each link digest must decode to
  raw bytes whose recomputation over the carried event bytes equals the
  chain. Returns `{:ok, %{links_verified: n}}` or the typed refusal
  `{:error, %{reason: :canonical_digest_mismatch, index: i, ...}}` naming
  the first tampered link (a flipped event or a corrupted digest both
  refuse at the carrying link).

      iex> chain = AshA2A.BurnIn.Soak.digest_chain([<<1>>, <<2>>])
      iex> tampered = List.update_at(chain, 1, &%{&1 | event: <<99>>})
      iex> {:error, %{reason: reason, index: index}} = AshA2A.BurnIn.Soak.verify_chain(tampered)
      iex> {reason, index}
      {:canonical_digest_mismatch, 2}

  """
  @doc since: "26.12.15"
  @spec verify_chain([chain_link()]) ::
          {:ok, %{links_verified: non_neg_integer()}} | {:error, map()}
  def verify_chain(chain) when is_list(chain) do
    # Dual of digest_chain/1: fold the genesis raw through every carried
    # event, recomputing raw_n = SHA-512(raw_{n-1} <> event_n) and comparing
    # it against the link's decoded digest. The accumulator carries the
    # verdict whole ({:ok, raw} / {:error, refusal}) so no destructuring can
    # collapse it into a bare atom.
    result =
      Enum.reduce_while(chain, {:ok, @genesis_raw}, fn link, {:ok, prev_raw} ->
        case verify_link(link, prev_raw) do
          :ok -> {:cont, {:ok, link_raw(link, prev_raw)}}
          {:error, _} = refusal -> {:halt, refusal}
        end
      end)

    case result do
      {:ok, _final_raw} -> {:ok, %{links_verified: length(chain)}}
      {:error, _} = refusal -> refusal
    end
  end

  @doc """
  The real probe collaborator passed to `AshPPlan.Breaker.request_probe/4`
  during each soak cycle. It runs inside the breaker process and always
  passes (`:ok`), so each cycle's trip -> probe -> recover transition is
  the real breaker state machine, not a stub.
  """
  @doc since: "26.12.15"
  def burnin_probe_ok, do: :ok

  # -- soak core

  defp soak(cfg) do
    baseline_ets = :ets.all()
    baseline_pid_count = length(Process.list())

    acc =
      if cfg.cycles == 0 do
        fresh_acc()
      else
        Enum.reduce(1..cfg.cycles//1, fresh_acc(), fn cycle, acc ->
          acc = lease_phase(cycle, cfg, acc)
          acc = breaker_phase(acc, cfg.now_fn)
          quorum_phase(acc)
        end)
      end

    summary_base = %{cycles: cfg.cycles, churns: acc.churns, replay_events: cfg.replay_events}
    {summary, leaks} = replay_and_audit(summary_base, baseline_ets, baseline_pid_count, acc)
    {:ok, Map.put(summary, :leaks, leaks)}
  end

  # Phase 1: anonymous lease arbiter, acquire -> complete ticks on the
  # receipt digest chain; churn restarts the lease process every Nth cycle.
  defp lease_phase(cycle, cfg, acc) do
    {:ok, lease} = start_anonymous_lease()
    acc = track(acc, lease)
    sid = {:burnin, :soak, cycle}

    {digest, acc} = run_ticks(lease, sid, acc, cfg.now_fn, 0, nil, @ticks_per_cycle)

    if rem(cycle, cfg.churn_every) == 0 do
      :ok = GenServer.stop(lease, :normal)

      # Restart: a fresh anonymous incarnation; the chain restarts from
      # seq 1 on a clean arbiter (the modeled restart-recovery path).
      {:ok, fresh} = start_anonymous_lease()
      acc = track(acc, fresh)

      {churn_digest, acc} =
        run_ticks(fresh, {:burnin, :soak, cycle, :churn}, acc, cfg.now_fn, 0, nil, 1)

      :ok = GenServer.stop(fresh, :normal)
      %{acc | churns: acc.churns + 1, prev_digest: churn_digest}
    else
      :ok = GenServer.stop(lease, :normal)
      %{acc | prev_digest: digest}
    end
  end

  defp run_ticks(_server, _sid, acc, _now_fn, _seq, prev, 0), do: {prev, acc}

  defp run_ticks(server, sid, acc, now_fn, seq, prev, remaining) do
    scheduled = now_fn.()

    acquire_opts =
      if is_nil(prev),
        do: [tick_seq: seq + 1, now: scheduled],
        else: [tick_seq: seq + 1, now: scheduled, prev_digest: prev]

    {:ok, _lease} = AshPPlan.Cron.Lease.acquire(server, sid, scheduled, acquire_opts)

    completed = now_fn.()
    {:ok, %{digest: digest}} = AshPPlan.Cron.Lease.complete(server, sid, scheduled, now: completed)

    run_ticks(server, sid, acc, now_fn, seq + 1, digest, remaining - 1)
  end

  # Phase 2: breaker admits / refuses / trips / probes -- the real state
  # machine, every instant the injected integer clock.
  defp breaker_phase(acc, now_fn) do
    policy = %{burnin_cpu: 10, burnin_mem: 10}
    {:ok, breaker} = AshPPlan.Breaker.start_link(policy: policy, r_max: 2, cool_down: 5)
    acc = track(acc, breaker)

    t0 = now_fn.()
    {:ok, _admitted} = AshPPlan.Breaker.admit(breaker, %{burnin_cpu: 2, burnin_mem: 2}, now: t0)

    # Ceiling breach trips atomically (HWC-E008, :blast_radius_ceiling_breach).
    {:error,
     %{
       reason: :blast_radius_ceiling_breach,
       refusal_code: "HWC-E008",
       breaker_state: :open_tripped,
       trip: %{tripped_at: tripped_at}
     }} = AshPPlan.Breaker.admit(breaker, %{burnin_cpu: 100}, now: now_fn.())

    # Admit while OPEN_TRIPPED is a typed refusal.
    {:error, %{reason: :breaker_open_tripped}} =
      AshPPlan.Breaker.admit(breaker, %{burnin_cpu: 1}, now: now_fn.())

    # Early probe: cool-down not elapsed (HWC-E009 class). The instant is
    # pinned to the trip receipt's own tripped_at, so the refusal is
    # deterministic under ANY injected clock granularity.
    {:error, %{reason: :cool_down_not_elapsed, refusal_code: "HWC-E009"}} =
      AshPPlan.Breaker.request_probe(breaker, {__MODULE__, :burnin_probe_ok, []},
        "burnin-remediation",
        now: tripped_at
      )

    # Injected cool-down elapsed (exactly tripped_at + cool_down): the probe
    # pass restores CLOSED.
    {:ok, %{state: :closed}} =
      AshPPlan.Breaker.request_probe(breaker, {__MODULE__, :burnin_probe_ok, []},
        "burnin-remediation",
        now: tripped_at + 5
      )

    # Refusal-spike trip (HWC-E008, :refusal_spike) at r_max = 2.
    {:ok, %{state: :closed}} = AshPPlan.Breaker.report_refusal(breaker, now: now_fn.())

    {:ok, %{state: :open_tripped, trip: %{reason: :refusal_spike}}} =
      AshPPlan.Breaker.report_refusal(breaker, now: now_fn.())

    :ok = GenServer.stop(breaker, :normal)
    acc
  end

  # Phase 3: quorum verdict batches over the lease chain's sealed digest.
  defp quorum_phase(acc) do
    digest = acc.prev_digest

    verdicts = [
      %{did: "did:key:z6MkSoakA", verdict: :approved, dossier_digest: digest},
      %{did: "did:key:z6MkSoakB", verdict: :approved, dossier_digest: digest}
    ]

    {:ok, :attest_approved, %{outcome: :attest_approved}} =
      Quorum.reconcile(verdicts, k: 2)

    {:error, %{outcome: :quorum_unmet}} =
      Quorum.reconcile([hd(verdicts)], k: 2)

    acc
  end

  # Replay probe (the ONE wall-clock observation) + leak audit.
  defp replay_and_audit(summary_base, baseline_ets, baseline_pid_count, acc) do
    events =
      Enum.map(1..summary_base.replay_events, fn i ->
        :erlang.term_to_binary({:burnin_event, i, rem(i, 7)}, [:deterministic])
      end)

    chain = digest_chain(events)

    t0 = System.monotonic_time(:millisecond)
    {:ok, %{links_verified: verified}} = verify_chain(chain)
    replay_ms = System.monotonic_time(:millisecond) - t0

    :erlang.garbage_collect()

    leaked_ets = :ets.all() -- baseline_ets
    named_leaks = Enum.count(leaked_ets, &:ets.info(&1, :named_table) == true)
    pid_count_delta = length(Process.list()) - baseline_pid_count
    alive_pids = for pid <- acc.pids, Process.alive?(pid), do: pid

    leaks = %{
      ets_named: named_leaks,
      ets_total: length(leaked_ets),
      processes: pid_count_delta,
      pids_alive: alive_pids
    }

    summary =
      summary_base
      |> Map.put(:replay_ms, replay_ms)
      |> Map.put(:digest_links_verified, verified)

    {summary, leaks}
  end

  # -- helpers

  defp start_anonymous_lease do
    AshPPlan.Cron.Lease.start_link(name: nil)
  end

  defp track(acc, pid), do: %{acc | pids: [pid | acc.pids]}

  defp fresh_acc, do: %{churns: 0, pids: [], prev_digest: nil}

  defp verify_link(%{digest: digest, event: event, index: index}, prev_raw)
       when is_binary(event) do
    case DigestCanon.decode(digest) do
      {:ok, actual_raw} when is_binary(actual_raw) ->
        expected_raw = :crypto.hash(:sha512, prev_raw <> event)

        if expected_raw == actual_raw do
          :ok
        else
          {:error,
           %{
             reason: :canonical_digest_mismatch,
             index: index,
             expected: elem(DigestCanon.encode_canon(expected_raw), 1),
             got: digest
           }}
        end

      {:error, reason} ->
        {:error,
         %{
           reason: :canonical_digest_mismatch,
           index: index,
           detail: reason
         }}

      other ->
        {:error,
         %{
           reason: :canonical_digest_mismatch,
           index: index,
           detail: {:unexpected_decode_result, other}
         }}
    end
  end

  defp verify_link(malformed, _prev_raw) do
    index = if is_map(malformed), do: Map.get(malformed, :index), else: nil

    {:error,
     %{
       reason: :canonical_digest_mismatch,
       index: index,
       detail: :malformed_link
     }}
  end

  defp link_raw(link, prev_raw), do: :crypto.hash(:sha512, prev_raw <> link.event)

  # -- option validation (fail-closed before any process starts)

  defp validate_opts(opts) do
    with {:ok, cycles} <- opt(opts, :cycles, @default_cycles, :non_neg_integer),
         {:ok, churn_every} <- opt(opts, :churn_every, @default_churn_every, :pos_integer),
         {:ok, replay_events} <- opt(opts, :replay_events, @replay_events, :pos_integer),
         {:ok, now_fn} <- now_fn_opt(opts) do
      {:ok,
       %{cycles: cycles, churn_every: churn_every, replay_events: replay_events, now_fn: now_fn}}
    end
  end

  defp opt(opts, key, default, kind) do
    value = Keyword.get(opts, key, default)

    cond do
      is_integer(value) and kind == :non_neg_integer and value >= 0 -> {:ok, value}
      is_integer(value) and kind == :pos_integer and value >= 1 -> {:ok, value}
      is_float(value) -> {:error, %{reason: :canonical_float_forbidden, field: key, value: value}}
      true -> {:error, %{reason: :canonical_type_forbidden, field: key, value: value}}
    end
  end

  defp now_fn_opt(opts) do
    case Keyword.get(opts, :now_fn, default_now_fn()) do
      f when is_function(f, 0) -> {:ok, f}
      other -> {:error, %{reason: :canonical_type_forbidden, field: :now_fn, value: other}}
    end
  end

  # Deterministic counter clock: advances 60 exact integer seconds per
  # read. No wall-clock read anywhere -- the loop's time is injected.
  defp default_now_fn do
    ref = :counters.new(1, [:write_concurrency])

    fn ->
      :counters.add(ref, 1, 60)
      :counters.get(ref, 1)
    end
  end
end
