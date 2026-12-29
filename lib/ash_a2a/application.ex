# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Application do
  @moduledoc """
  Starts the A2A agent supervisor, the default replay receipt store, and the
  default semantic `AshA2A.Semantic.PackageStore` (GAP B: receipt -> feedback
  -> replan closure needs a real, addressable place to resolve a caller's
  `:continuation_fingerprint` back to the full `AshA2A.Semantic.
  ExecutionPackage` it names -- see that module's `@moduledoc` for why this is
  a separate store from `:receipt_store`, not a field on it).

  Host applications may replace `:receipt_store` with another
  `AshA2A.ReceiptStore` implementation; non-default stores own their own
  supervision lifecycle. `AshA2A.Semantic.PackageStore` is always started
  under its own default registered name -- it has no swappable-behaviour
  config today (no host has needed a second implementation yet).

  The same automatic-wiring treatment now also covers `:authority_broker`
  (v26.9.17): choosing `AshA2A.Authority.Broker.Ekv` starts a second,
  distinctly-named-and-pathed `EKV` instance on the broker's behalf, the same
  way choosing `AshA2A.ReceiptStore.Ekv` already does for the receipt store.
  Before this, `docs/how-to/authenticate-agent-requests.md`'s own primary
  example (`config :ash_a2a, :authority_broker, AshA2A.Authority.Broker.Ekv`)
  was not actually config-only: `AshA2A.Authority.Broker.Ekv`'s moduledoc is
  explicit that it "does not start or supervise `EKV` itself," so a host that
  followed the doc verbatim, with no separate supervision-tree change of
  their own, got `:broker_unavailable`/`false` on every real `granted?/3`
  call the moment traffic arrived -- a real gap between what the config
  claimed to do and what the running system did, closed here.
  `AshA2A.Authority.Broker.InMemory` keeps its existing host-started
  convention (this project's own test suite starts it explicitly in
  `test/test_helper.exs`, matching `AshA2A.Authority.Broker`'s own
  moduledoc); only the durable `Ekv` broker gets automatic wiring, matching
  the receipt-store precedent exactly (`AshA2A.ReceiptStore.Memory` also
  keeps its non-`Ekv` clause auto-started below -- that asymmetry with the
  broker's `InMemory` is deliberate: this application already owned starting
  `ReceiptStore.Memory` before this change, so extending that same clause to
  the broker's `InMemory` would double-start the one GenServer the existing
  test suite starts itself, for a broker whose whole model is exactly this
  "host starts it in their own supervision tree" convention -- see
  `AshA2A.Authority.Broker`'s moduledoc, unlike the receipt store, which
  never asked hosts to hand-start `Memory`).

  ## Outbox reconciler (OBS-08 / R7 / DEP-10)

  `AshA2A.ReceiptOutbox.Reconciler` is started by default, after the receipt
  store and authority broker, so receipts journaled before a crash are
  drained and its `[:ash_a2a, :receipt_outbox, :reconciler, :tick | :stuck]`
  backlog signals exist without host wiring. Opt out with
  `config :ash_a2a, :outbox_reconciler, false` (for example when a host
  supervises its own instance with custom options). Behaviour change: before
  this, the reconciler was opt-in and never started here.

  ## Enterprise supervision (ARD v26.10.4 §2)

  `AshA2A.Enterprise.Supervisor` is listed unconditionally as the last child
  of this tree. With no enterprise key configured (the dev/test default) its
  `init/1` returns `:ignore` -- dev/test boots are unchanged, no extra
  process. Setting any enterprise key (`:spiffe_socket`, `:authzen_pdp_url`,
  `:kms`, `:finops`, `:drain`, `:affidavit`, `:siem`) starts that key's
  children under it; see `AshA2A.Enterprise.Supervisor`'s moduledoc for the
  key table and its fail-closed skip semantics.

  ## Runtime configuration facts (OBS-07)

  At boot this application emits `[:ash_a2a, :runtime, :configured]` with
  `%{system_time: _}` and the facts from `AshA2A.Health.runtime_facts/0`
  (receipt store module, whether it is durable, whether its data dir or the
  receipt outbox dir is under the OS tmp directory, the authority broker).
  When `config :ash_a2a, :env` is `:prod` (the default) and receipts are not
  durable, it logs ONE warning. With `config :ash_a2a,
  :require_durable_receipts, true` it refuses to start instead
  (`{:error, {:non_durable_receipt_store, facts}}`).

  ## OpenTelemetry and gRPC (W22)

  `AshA2A.Protocol.Telemetry.OTel.attach/0` is called once at start; an absent
  OTel API (`{:error, :opentelemetry_not_loaded}`) is ignored and never fails
  boot.

  `config :ash_a2a, :grpc, port: 50051, handler: MyApp.A2APlug` (keyword list
  or map) appends `{AshA2A.Transport.GRPC.Supervisor, opts}` as the last
  child. Keys: `:port` (required, `0` = ephemeral), `:handler` (required),
  plus the optional `:ctx`, `:versions`, `:extensions`, `:auth`, `:cred`,
  `:endpoint`, `:name` accepted by that supervisor. Without both required keys
  no child is added and the tree is unchanged.

  ## Boot enforcement (RFC-SA2A-007)

  Before anything else in `start/2`, `AshA2A.SecurityProfile.Boot.run!/0`
  enforces the build's `AshA2A.SecurityProfile`:

    * `:strict` (default) raises `AshA2A.Authority.SecurityPreflight.Error`
      unless the outbox is keyed and durable, the receipt store is not
      in-memory, `:capability_release_mode` is `:strict`, an authority broker
      and a `:kill_switch_class` are configured and the
      `:transport_verified_grants_capability` policy is absent; it also runs
      `SecurityPreflight.check!/1` (forced) and `ReceiptStore.boot_check/0`.
    * `:legacy_compat` REFUSES boot with the same typed error whenever any
      strict-boot key is missing -- the warn-and-boot fallback is removed
      (DIV-LOUPE-04); with every key present it still emits
      `[:ash_a2a, :security_profile, :legacy_compat]`.
    * `:dev_bypass` (compiled out of prod) prints a boot banner and emits
      `[:ash_a2a, :security_profile, :dev_bypass]`. It is the only escape
      hatch from the mandatory strict-boot keys, it can only be selected in
      build config before boot, and even a compiled `:dev_bypass` build is
      refused when `config :ash_a2a, :security_profile_dev_bypass_enabled,
      false` is set before boot.

  `ReceiptStore.boot_check/0` failures raise under `:strict` or
  `config :ash_a2a, :production, true`, and are logged otherwise. Nothing in
  this module enforces anything beyond that list.
  """

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # RFC-SA2A-007: profile enforcement runs before any child (or hook) starts.
    :ok = AshA2A.SecurityProfile.Boot.run!()

    boot(agents(), &start_supervisor/1)
  end

  @doc false
  # Boot sequence with an injectable supervisor start function so the
  # failure paths are exercisable against real telemetry state.
  @spec boot([module()], (list() -> Supervisor.on_start())) :: Supervisor.on_start()
  def boot(agents, start_fun) when is_function(start_fun, 1) do
    # Seeds this runtime's standing-ledger key before any envelope can be
    # sealed, so two concurrent first-transitions cannot race on generating it.
    # `AshA2A.Semantic.Standing` seals every standing transition under this key
    # and re-verifies the seal on the next one -- that chain is what makes
    # `%AshA2A.Semantic.Envelope{standing: :admitted}` a refusal rather than a
    # standing. See that module's "Standing cannot be forged" section.
    facts = AshA2A.Health.runtime_facts()
    :ok = report_runtime(facts)

    with :ok <- enforce_durability(facts),
         # The ledger key is written only once durability enforcement passed,
         # so a refused boot leaves no key behind.
         :ok <- AshA2A.Semantic.Standing.ensure_ledger_key(),
         {:ok, pid} = started <- start_fun.(agents) do
      # `AshA2A.Telemetry.OcelForwarder.attach!/0` makes OCEL forwarding
      # live-by-default (idempotent; handlers only POST when
      # `:ocel_ingest_url` is set). Handlers are global, so they are attached
      # only AFTER a successful supervisor start: a refused durability check
      # or failed start must not leave them attached with no tree behind them.
      # A raise mid-attach detaches everything and stops the supervisor.
      try do
        :ok = AshA2A.Telemetry.OcelForwarder.attach!()
        _ = AshA2A.Telemetry.OcelForwarder.warn_if_unconfigured()
        _ = attach_otel()
        started
      rescue
        e -> attach_failed(pid, e)
      catch
        kind, reason -> attach_failed(pid, {kind, reason})
      end
    end
  end

  # The OCEL forwarder owns its full handler-id set (including the boundary,
  # cancel and observe handlers); `OcelForwarder.detach/0` removes all of them.
  @handler_ids ["ash-a2a-otel"]

  @impl true
  def stop(_state) do
    detach_all()
    :ok
  end

  @doc false
  # Detaches every telemetry handler id this application attaches;
  # `{:error, :not_found}` is ignored.
  @spec detach_all() :: :ok
  def detach_all do
    _ = AshA2A.Telemetry.OcelForwarder.detach()

    # Sweep the live handler table too: any OcelForwarder-owned tuple id
    # (including ids a future attach path adds that `detach/0` does not
    # enumerate) and the fixed ids are removed, so none can outlive stop/1.
    live_ids =
      for %{id: id} <- :telemetry.list_handlers([]),
          id in @handler_ids or
            (is_tuple(id) and tuple_size(id) > 0 and elem(id, 0) == AshA2A.Telemetry.OcelForwarder),
          do: id

    Enum.each(Enum.uniq(@handler_ids ++ live_ids), fn id ->
      _ = :telemetry.detach(id)
    end)
  end

  defp attach_failed(pid, reason) do
    detach_all()

    try do
      Supervisor.stop(pid)
    catch
      :exit, :noproc -> :ok
      :exit, {:noproc, _} -> :ok
      :exit, :normal -> :ok
      :exit, {:normal, _} -> :ok
      :exit, :shutdown -> :ok
      :exit, {:shutdown, _} -> :ok
      :exit, {{:shutdown, _}, _} -> :ok
      :exit, _exit_reason -> :ok
    end

    {:error, {:attach_failed, reason}}
  end

  @doc "Configured agent modules: `config :ash_a2a, :agents` (default `[]`)."
  def agents, do: Application.get_env(:ash_a2a, :agents, [])

  @doc "Host-declared env posture: `config :ash_a2a, :env` (default `:prod`)."
  def env, do: Application.get_env(:ash_a2a, :env, :prod)

  @doc "Boot-time durability enforcement switch: `config :ash_a2a, :require_durable_receipts` (default `false`)."
  def require_durable_receipts?,
    do: Application.get_env(:ash_a2a, :require_durable_receipts, false)

  @doc "Configured receipt store module: `config :ash_a2a, :receipt_store` (default `AshA2A.ReceiptStore.Memory`)."
  @spec receipt_store() :: module()
  def receipt_store, do: Application.get_env(:ash_a2a, :receipt_store, AshA2A.ReceiptStore.Memory)

  @doc "Raw EKV options for the default-wired receipt store: `config :ash_a2a, :receipt_store_ekv_opts` (default `[]`; `:name`/`:data_dir`/`:cluster_size` wiring defaults are added by the supervision tree)."
  @spec receipt_store_ekv_opts() :: keyword()
  def receipt_store_ekv_opts, do: Application.get_env(:ash_a2a, :receipt_store_ekv_opts, [])

  @doc "Outbox reconciler enabled switch: `config :ash_a2a, :outbox_reconciler` (default `true`)."
  @spec outbox_reconciler?() :: boolean()
  def outbox_reconciler?, do: Application.get_env(:ash_a2a, :outbox_reconciler, true)

  defp start_supervisor(agents) do
    # Core stores and authority brokers share a `:rest_for_one` subtree so a
    # store restart propagates to dependent brokers without tearing down
    # independent transports, agents, or the Wasmtime host.
    core_children = receipt_store_children() ++ authority_broker_children()

    core_store_subtree =
      if core_children == [] do
        []
      else
        [
          %{
            id: AshA2A.CoreStoreSupervisor,
            type: :supervisor,
            shutdown: :infinity,
            start:
              {Supervisor, :start_link,
               [core_children, [strategy: :rest_for_one, name: AshA2A.CoreStoreSupervisor]]}
          }
        ]
      end

    # ARD v26.10.4 §2: the enterprise subtree is listed unconditionally;
    # with no enterprise key configured (dev/test default) it starts as
    # `:ignore` and the boot is unchanged. See
    # `AshA2A.Enterprise.Supervisor` for the per-key gate table.
    children =
      core_store_subtree ++
        outbox_reconciler_children() ++
        [
          # A2A-2602: the OCEL forwarder's per-event supervised tasks are
          # BOUNDED. `max_children` is the hard concurrency ceiling for the
          # observational egress; beyond it `Task.Supervisor.start_child/2`
          # returns `{:error, :max_children}`, which the forwarder accounts
          # as an explicit shed (counter + telemetry), never as an unbounded
          # process fan-out. Default 256 concurrent in-flight HTTP POSTs;
          # tune per host via `config :ash_a2a, :ocel_max_in_flight, n`.
          {Task.Supervisor,
           name: AshA2A.Telemetry.TaskSupervisor,
           max_children: AshA2A.Telemetry.OcelForwarder.max_in_flight()},
          # Supervised, bounded home for push-notification webhook deliveries
          # (`AshA2A.Protocol.PushNotification`). Default 256 concurrent
          # deliveries; tune per host via `config :ash_a2a, :push_max_in_flight, n`.
          {Task.Supervisor,
           name: AshA2A.Protocol.PushTaskSupervisor,
           max_children: Application.get_env(:ash_a2a, :push_max_in_flight, 256)},
          {AshA2A.Semantic.PackageStore, []},
          # Supervised owner of the `:a2a_jwks_cache` ETS table, so the lazy
          # unlinked `JwksCacheOwner.ensure_started/0` is a no-op.
          {AshA2A.Protocol.Plug.SecurityValidators.JwksCacheOwner, []},
          # `AshA2A.KillSwitch`: class-level halt primitive (see its moduledoc).
          # Started here as a node-wide singleton, the same idiom as
          # `AshA2A.Semantic.PackageStore` above. `AshA2A.CommandBus`
          # consults it via `check_kill_switch/1` (during `run/4` and
          # `admit_gates/2`) and `pre_do_gate/3` (immediately before DO)
          # whenever `:kill_switch_class` is configured per call or host-wide,
          # failing closed if the switch cannot be consulted.
          {AshA2A.KillSwitch, []},
          # RFC-SA2A-001 S12/S79: the real `praxis-graphlaw` WebAssembly
          # law package, hosted by `AshA2A.GraphLaw.WasmexHost`. A Wasmtime
          # instance over a 3.2 MB module is not free to create, so it is
          # created once here and reused; that GenServer also serializes
          # the multi-step wasm-bindgen ABI transactions, which is what
          # makes the single shared instance safe for concurrent BEAM
          # callers (see its moduledoc). Starting it is safe with the
          # artifact absent -- `init/1` degrades to a typed-error state and
          # logs a warning rather than crashing the supervision tree, the
          # same "missing native artifact is a typed error, not a crash"
          # convention `AshA2A.Planning.HddlSolver` already follows. It
          # carries NO authority: GraphLaw derives and validates, it never
          # authorizes and never actuates (RFC S4.4/S17), so starting it
          # changes no existing admission or dispatch behavior.
          {AshA2A.GraphLaw.WasmexHost, []},
          {AshA2A.Protocol.AgentSupervisor, agents: agents}
        ] ++
        [{AshA2A.Enterprise.Supervisor, []}, {AshA2A.Transport.Live.Supervisor, []}] ++
        grpc_children()

    # `:one_for_one` at the root isolates independent services (reconciler,
    # task supervisors, package store, kill switch, WasmexHost, transports)
    # while `AshA2A.CoreStoreSupervisor` handles `:rest_for_one` ordering for
    # the core stores and brokers.
    #
    # L1: the flat child list is pinned by callers (`Supervisor.terminate_child(
    # AshA2A.Supervisor, WasmexHost)` in bench/), so children keep their ids;
    # optional/heavy children get an explicit `:shutdown` and the root restart
    # budget is widened (20 per 30 s) so one crash-looping optional child is
    # less likely to exhaust it and take unrelated agents down.
    # L2 (note): core store restarts are `:rest_for_one` inside
    # `AshA2A.CoreStoreSupervisor`; an in-memory store loses its state on
    # restart by design -- durable stores (Ekv) are the recovery path.
    children = Enum.map(children, &with_shutdown/1)

    Supervisor.start_link(children,
      strategy: :one_for_one,
      max_restarts: 20,
      max_seconds: 30,
      name: AshA2A.Supervisor
    )
  end

  # Explicit `:shutdown` for optional worker children (Wasmtime host gets
  # longer to release the instance); supervisors and others are untouched.
  defp with_shutdown({AshA2A.GraphLaw.WasmexHost, _} = child),
    do: Supervisor.child_spec(child, shutdown: 10_000)

  defp with_shutdown({AshA2A.KillSwitch, _} = child),
    do: Supervisor.child_spec(child, shutdown: 5_000)

  defp with_shutdown({AshA2A.Semantic.PackageStore, _} = child),
    do: Supervisor.child_spec(child, shutdown: 5_000)

  defp with_shutdown(other), do: other

  @doc false
  # Config-driven gRPC listener child. Empty unless `config :ash_a2a, :grpc`
  # is a keyword list or map carrying both `:port` and `:handler`.
  @spec grpc_children() :: [{module(), keyword()}]
  def grpc_children do
    opts =
      case Application.get_env(:ash_a2a, :grpc) do
        kw when is_list(kw) -> if Keyword.keyword?(kw), do: kw, else: []
        %{} = map -> Map.to_list(map)
        _ -> []
      end

    if Keyword.has_key?(opts, :port) and Keyword.has_key?(opts, :handler),
      do: [{AshA2A.Transport.GRPC.Supervisor, opts}],
      else: []
  end

  @doc false
  # The only expected failure is the optional OTel API being absent, which
  # `OTel.attach/0` reports as `{:error, :opentelemetry_not_loaded}` (guarded
  # by `Code.ensure_loaded?`). Any other error is a bug and must surface.
  def attach_otel, do: AshA2A.Protocol.Telemetry.OTel.attach()

  @doc false
  # Public (undocumented) so the default and the opt-out can be exercised
  # against the real config without restarting the application.
  @spec outbox_reconciler_children() :: [Supervisor.child_spec() | {module(), keyword()}]
  def outbox_reconciler_children do
    if outbox_reconciler?() == false,
      do: [],
      else: [{AshA2A.ReceiptOutbox.Reconciler, []}]
  end

  @doc false
  @spec report_runtime(map()) :: :ok
  def report_runtime(facts) do
    :telemetry.execute(
      [:ash_a2a, :runtime, :configured],
      %{system_time: System.system_time()},
      facts
    )

    if Application.get_env(:ash_a2a, :env, :prod) == :prod and non_durable?(facts) do
      Logger.warning(
        "AshA2A: receipts are not durable in this runtime " <>
          "(receipt_store=#{inspect(facts.receipt_store)}, durable=#{facts.durable}, " <>
          "data_dir_tmp=#{facts.data_dir_tmp}, " <>
          "receipt_outbox_dir_tmp=#{facts.receipt_outbox_dir_tmp}). " <>
          "Configure AshA2A.ReceiptStore.Ekv with a persistent :data_dir and a " <>
          "persistent :receipt_outbox_dir, or set config :ash_a2a, :env to a " <>
          "non-:prod value for development."
      )
    end

    :ok
  end

  @doc false
  @spec enforce_durability(map()) :: :ok | {:error, {:non_durable_receipt_store, map()}}
  def enforce_durability(facts) do
    if Application.get_env(:ash_a2a, :require_durable_receipts, false) == true and
         non_durable?(facts),
       do: {:error, {:non_durable_receipt_store, facts}},
       else: :ok
  end

  defp non_durable?(facts), do: not facts.durable or facts.receipt_outbox_dir_tmp

  defp receipt_store_children do
    case receipt_store() do
      AshA2A.ReceiptStore.Memory ->
        [{AshA2A.ReceiptStore.Memory, []}]

      AshA2A.ReceiptStore.Ekv ->
        # `AshA2A.ReceiptStore.Ekv` needs a real, already-started `EKV`
        # instance under its configured `:name` -- unlike
        # `AshA2A.ReceiptStore.Memory`, which owns its own GenServer, `EKV`
        # is a separate supervised child this application starts on the
        # store's behalf so choosing `AshA2A.ReceiptStore.Ekv` gets the same
        # automatic wiring the default store gets, rather than requiring
        # every host to hand-start `EKV` itself.
        [{EKV, receipt_store_ekv_children_opts()}]

      _custom_store ->
        []
    end
  end

  # `:name`, `:data_dir`, and `:cluster_size` are given sensible defaults so
  # `receipt_store: AshA2A.ReceiptStore.Ekv` works with zero extra config;
  # a host overrides any of them via `config :ash_a2a,
  # receipt_store_ekv_opts: [...]` (for example a real persistent
  # `:data_dir` outside the OS tmp directory for production durability --
  # the tmp-dir default below is fine for local/dev use, where surviving a
  # single BEAM restart is the point, but is not guaranteed to survive a
  # host reboot on every platform).
  defp receipt_store_ekv_children_opts do
    default_data_dir = Path.join(System.tmp_dir!(), "ash_a2a_receipt_store_ekv")

    receipt_store_ekv_opts()
    |> Keyword.put_new(:name, AshA2A.ReceiptStore.Ekv)
    |> Keyword.put_new(:data_dir, default_data_dir)
    |> Keyword.put_new(:cluster_size, 1)
  end

  # Mirrors `receipt_store_children/0` for the authority-broker layer.
  # `:authority_broker` may be a bare module or a `{module, broker_opts}`
  # tuple (see `AshA2A.Authority.Grant.resolve_broker/1`); both forms are
  # normalized here the same way `resolve_broker/1` does, so a host that
  # names a custom `:name` in `broker_opts` gets that exact `EKV` instance
  # started rather than this function silently falling back to the default.
  defp authority_broker_children do
    case Application.get_env(:ash_a2a, :authority_broker) do
      AshA2A.Authority.Broker.Ekv ->
        [{EKV, authority_broker_ekv_opts([])}]

      {AshA2A.Authority.Broker.Ekv, broker_opts} when is_list(broker_opts) ->
        [{EKV, authority_broker_ekv_opts(broker_opts)}]

      _other ->
        # `nil` (unconfigured), `AshA2A.Authority.Broker.InMemory` (host- or
        # test-started, see the moduledoc above), and any custom broker all
        # own their own supervision lifecycle -- exactly
        # `receipt_store_children/0`'s own `_custom_store -> []` precedent.
        []
    end
  end

  # Deliberately a DIFFERENT default `:name` and `:data_dir` than
  # `receipt_store_ekv_children_opts/0`: `AshA2A.Authority.Broker.Ekv`'s own moduledoc
  # states distinct `EKV` instances are how more than one independently
  # configured broker/store avoids colliding on unrelated key spaces (grant
  # revocation state vs. receipt/claim state) -- reusing the receipt store's
  # instance here would put authority grants and command receipts in the same
  # on-disk keyspace for no reason other than accident.
  defp authority_broker_ekv_opts(broker_opts) do
    default_data_dir = Path.join(System.tmp_dir!(), "ash_a2a_authority_broker_ekv")

    # Host-level `config :ash_a2a, :authority_broker_ekv_opts, [...]` is the
    # base; explicit `{Broker.Ekv, opts}` tuple options override it.
    configured =
      case Application.get_env(:ash_a2a, :authority_broker_ekv_opts, []) do
        kw when is_list(kw) -> if Keyword.keyword?(kw), do: kw, else: []
        _ -> []
      end

    configured
    |> Keyword.merge(broker_opts)
    |> Keyword.put_new(:name, AshA2A.Authority.Broker.Ekv)
    |> Keyword.put_new(:data_dir, default_data_dir)
    |> Keyword.put_new(:cluster_size, 1)
  end
end
