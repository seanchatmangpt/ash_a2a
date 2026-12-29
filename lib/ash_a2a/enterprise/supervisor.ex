# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Enterprise.Supervisor do
  @moduledoc """
  The ARD v26.10.4 §2 enterprise supervision subtree
  (`docs/archive/jira/v26.10.4/ARD.md` §2): an optional, config-gated layer of
  enterprise children under the application root (`AshA2A.Supervisor`,
  `AshA2A.Application`).

  Every enterprise child is default-OFF. Each child starts only when its
  config key is present under `:ash_a2a`, so dev/test boots are unchanged
  and production opts in per key. `nil` and `false` both mean OFF. The
  child table:

  | config key (`config :ash_a2a, ...`) | child | value shape |
  |---|---|---|
  | `:spiffe_socket` | `AshA2A.SPIFFE.WorkloadWatcher` | SPIRE agent UDS path (`String.t`) |
  | `:authzen_pdp_url` | `AshA2A.AuthZEN.DecisionPool` | PDP endpoint URL (`String.t`); the URL is passed per-call by `AshA2A.AuthZEN.Client`, so the key's presence gates the pool, not the endpoint string |
  | `:kms` | `AshA2A.Security.KeyManager` | `[client: module(), kek_id: String.t()]` |
  | `:finops` | `AshA2A.FinOps.BudgetStore` | quota keyword list (`keyword()`) |
  | `:drain` | `AshA2A.Cluster.DrainManager` + `AshA2A.TaskSupervisor` | `true` or `keyword()` of DrainManager opts |
  | `:affidavit` | `AshA2A.Evidence.AffidavitPool` | `[wasm_path: String.t()]` |
  | `:siem` | `AshA2A.Telemetry.OcelBroadcaster` | `[endpoints: [String.t()]]` |

  `:drain` starts two children: the drain manager plus the
  `AshA2A.TaskSupervisor` `Task.Supervisor` it drains (ARD §3.4 Phase 2 gives
  in-flight tasks under `AshA2A.TaskSupervisor` until the drain deadline), so
  one key gates exactly the pair it governs.

  `:drain` installs the real OS signal disposition (`:os.set_signal(:sigterm,
  :handle)` inside `AshA2A.Cluster.DrainManager.init`, default on): the OS
  `SIGTERM` arrives as a `:sigterm` message and the two-phase drain begins.
  Pass `install_signal_handler: false` in the `:drain` keyword when another
  component owns the node's signal disposition.

  ## Fail-closed semantics

  The supervision layer never fakes a capability. Two typed skips are
  logged (`Logger.warning`) and never silent:

    * `{:module_unavailable, module}` — the child module is not compiled into
      this release. The capability is ABSENT, not degraded: the enforcement
      points behind it refuse fail-closed on their own surfaces
      (`AshA2A.Security.KeyManager` refuses `:refused_cmek_kms_unavailable`
      without a KMS binding, `AshA2A.AuthZEN.Client` refuses
      `:pdp_unreachable` when the PDP is unreachable,
      `AshA2A.SPIFFE.SvidValidator` refuses on an absent/expired bundle).
      Configure the key only when the release carrying the child is pinned.
    * `{:not_startable, module}` — the module is compiled but defines no
      `child_spec/1`. No process is fabricated for a stateless module. As of
      now every gated child (`AshA2A.Security.KeyManager` included, via its
      supervised `child_spec/1`) is startable, so this skip is a fail-closed
      guard for future children, not a live case.

  Exception: the `:kms` binding is applied even while no process child is
  startable. When `kms: [client: mod, ...]` names a client and the host has
  not set `:cmek_kms_client`, it is projected onto
  `config :ash_a2a, :cmek_kms_client` at supervisor start (explicit host
  config wins; the fail-closed resolution order inside
  `AshA2A.Security.KeyManager` is untouched). This is what makes the `:kms`
  key real today instead of advisory-only.

  ## Options

    * `:name` — supervisor registered name (default `__MODULE__`).
    * `:overrides` — keyword keyed by child module, merged over the
      builder-derived child opts (test seam for unique registered names;
      the children are the real GenServers, never fakes).

  A supervisor with no enabled children returns `:ignore` from `init/1`: dev
  and test boots are literally unchanged (no extra process), and the
  application root lists this child unconditionally without paying a process
  for it until an enterprise key is configured.
  """

  use Supervisor

  require Logger

  @typedoc "Gate keys; `nil`/`false` = OFF, anything else enables the key's children."
  @type gate_key ::
          :spiffe_socket
          | :authzen_pdp_url
          | :kms
          | :finops
          | :drain
          | :affidavit
          | :siem

  @typedoc "Why a gated-on child is not started (logged, never silent)."
  @type skip_reason :: {:module_unavailable | :not_startable, module()}

  @gates [
    %{key: :spiffe_socket, module: AshA2A.SPIFFE.WorkloadWatcher, mode: :spiffe},
    %{key: :authzen_pdp_url, module: AshA2A.AuthZEN.DecisionPool, mode: :authzen},
    %{key: :kms, module: AshA2A.Security.KeyManager, mode: :presence},
    %{key: :finops, module: AshA2A.FinOps.BudgetStore, mode: :value_opts},
    %{key: :drain, module: AshA2A.Cluster.DrainManager, mode: :drain},
    %{key: :affidavit, module: AshA2A.Evidence.AffidavitPool, mode: :value_opts},
    %{key: :siem, module: AshA2A.Telemetry.OcelBroadcaster, mode: :value_opts}
  ]

  @doc "The enterprise gate keys, in child order."
  @spec gates() :: [gate_key()]
  def gates, do: Enum.map(@gates, & &1.key)

  @doc """
  Starts the enterprise subtree for the current config. Returns `:ignore`
  when no enterprise key is configured (dev/test default).
  """
  @spec start_link(keyword()) :: {:ok, pid()} | :ignore | {:error, term()}
  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Reads the current `:ash_a2a` enterprise config into child specs and typed
  skips. Reads the real app env (no injection seam): courts set the real
  keys with `Application.put_env/3`. `overrides` merges per-module child
  opts (test seam for unique registered names).
  """
  @spec resolve(keyword()) :: %{
          children: [Supervisor.child_spec()],
          skipped: [{gate_key(), module(), skip_reason()}]
        }
  def resolve(overrides \\ []) do
    acc =
      Enum.reduce(@gates, %{children: [], skipped: []}, fn spec, acc ->
        apply_gate(acc, spec, overrides)
      end)

    %{acc | children: Enum.reverse(acc.children), skipped: Enum.reverse(acc.skipped)}
  end

  @impl true
  def init(opts) do
    resolution = resolve(Keyword.get(opts, :overrides, []))

    Enum.each(resolution.skipped, fn {key, module, reason} ->
      Logger.warning(
        "AshA2A.Enterprise.Supervisor: config :ash_a2a, #{inspect(key)} is set but " <>
          "#{inspect(module)} is not startable (#{inspect(reason)}); " <>
          "the capability stays ABSENT and its enforcement points refuse fail-closed"
      )
    end)

    case resolution.children do
      [] ->
        :ignore

      children ->
        :ok = apply_kms_binding()
        Supervisor.init(children, strategy: :one_for_one, max_restarts: 20, max_seconds: 30)
    end
  end

  # ------------------------------------------------------------------
  # Gate builders (declaration order = child order under the supervisor)
  # ------------------------------------------------------------------

  defp apply_gate(acc, spec, overrides) do
    case gate(spec.key) do
      :off -> acc
      {:on, value} -> build_gate_children(acc, spec, value, overrides)
    end
  end

  defp build_gate_children(acc, %{key: key, module: module, mode: :presence}, _value, overrides) do
    opts = override(overrides, module)
    put_child(acc, key, module, opts)
  end

  defp build_gate_children(acc, %{key: key, module: module, mode: :authzen}, value, overrides) do
    unless valid_authzen_pdp_url?(value) do
      raise ArgumentError,
            "enterprise gate #{inspect(key)} must be a non-empty binary, boolean, or keyword list, got: #{describe_value_shape(value)}"
    end

    base_opts = if is_list(value), do: value, else: []
    opts = Keyword.merge(base_opts, override(overrides, module))
    put_child(acc, key, module, opts)
  end

  defp build_gate_children(acc, %{key: key, module: module, mode: :value_opts}, value, overrides) do
    opts =
      value_opts(value)
      |> Keyword.merge(override(overrides, module))

    put_child(acc, key, module, opts)
  end

  defp build_gate_children(
         acc,
         %{key: key, module: module, mode: :spiffe},
         socket_path,
         overrides
       ) do
    unless is_binary(socket_path) and socket_path != "" do
      raise ArgumentError,
            "enterprise gate #{inspect(key)} must be a non-empty binary, got: #{describe_value_shape(socket_path)}"
    end

    opts =
      [
        name: module,
        socket_path: socket_path,
        trust_domain: Application.get_env(:ash_a2a, :spiffe_trust_domain)
      ]
      |> Keyword.merge(override(overrides, module))

    put_child(acc, key, module, opts)
  end

  defp build_gate_children(acc, %{key: key, module: module, mode: :drain}, value, overrides) do
    drain_opts = if value == true, do: [], else: value_opts(value)

    case check_startable(module) do
      :ok ->
        ts_overrides = override(overrides, AshA2A.TaskSupervisor)
        default_ts_name = Keyword.get(ts_overrides, :name, AshA2A.TaskSupervisor)

        ts_opts =
          [name: default_ts_name]
          |> Keyword.merge(ts_overrides)

        task_supervisor_name = Keyword.fetch!(ts_opts, :name)

        dm_opts =
          [
            name: module,
            task_supervisor: task_supervisor_name
          ]
          |> Keyword.merge(drain_opts)
          |> Keyword.merge(override(overrides, module))

        ts_spec = Supervisor.child_spec({Task.Supervisor, ts_opts}, id: task_supervisor_name)
        dm_spec = Supervisor.child_spec({module, dm_opts}, [])

        drain_sup_spec =
          Supervisor.child_spec(
            %{
              id: {module, :drain_supervisor},
              start: {Supervisor, :start_link, [[ts_spec, dm_spec], [strategy: :rest_for_one]]},
              type: :supervisor
            },
            []
          )

        %{acc | children: [drain_sup_spec | acc.children]}

      {:error, reason} ->
        skip(acc, key, module, reason)
    end
  end

  # ------------------------------------------------------------------
  # Internals
  # ------------------------------------------------------------------

  defp gate(key) do
    case Application.get_env(:ash_a2a, key) do
      value when value in [nil, false] -> :off
      value -> {:on, value}
    end
  end

  defp override(overrides, module), do: Keyword.get(overrides, module, [])

  defp valid_authzen_pdp_url?(value) when is_boolean(value), do: true
  defp valid_authzen_pdp_url?(value) when is_binary(value), do: value != ""
  defp valid_authzen_pdp_url?(value) when is_list(value), do: Keyword.keyword?(value)
  defp valid_authzen_pdp_url?(_value), do: false

  defp value_opts(value) when is_list(value) do
    if Keyword.keyword?(value) do
      value
    else
      raise ArgumentError,
            "enterprise gate config must be a keyword list or map with atom keys, got: #{describe_value_shape(value)}"
    end
  end

  defp value_opts(value) when is_map(value) and not is_struct(value) do
    if value |> Map.keys() |> Enum.all?(&is_atom/1) do
      Map.to_list(value)
    else
      raise ArgumentError,
            "enterprise gate config must be a keyword list or map with atom keys, got: #{describe_value_shape(value)}"
    end
  end

  defp value_opts(other) do
    raise ArgumentError,
          "enterprise gate config must be a keyword list or map with atom keys, got: #{describe_value_shape(other)}"
  end

  defp describe_value_shape(%mod{}), do: "struct #{inspect(mod)}"

  defp describe_value_shape(value) when is_map(value) do
    if value |> Map.keys() |> Enum.all?(&is_atom/1) do
      "map with atom keys (size #{map_size(value)})"
    else
      "map with non-atom keys (size #{map_size(value)})"
    end
  end

  defp describe_value_shape(value) when is_list(value) do
    cond do
      Keyword.keyword?(value) -> "keyword list"
      proper_list?(value) -> "non-keyword list"
      true -> "improper list"
    end
  end

  defp describe_value_shape(value) when is_binary(value),
    do: "binary (byte_size #{byte_size(value)})"

  defp describe_value_shape(value) when is_bitstring(value),
    do: "bitstring (bit_size #{bit_size(value)})"

  defp describe_value_shape(value) when is_tuple(value),
    do: "tuple (size #{tuple_size(value)})"

  defp describe_value_shape(value) when is_boolean(value), do: "boolean"
  defp describe_value_shape(value) when is_atom(value), do: "atom"
  defp describe_value_shape(value) when is_integer(value), do: "integer"
  defp describe_value_shape(value) when is_float(value), do: "float"
  defp describe_value_shape(value) when is_pid(value), do: "pid"
  defp describe_value_shape(value) when is_port(value), do: "port"
  defp describe_value_shape(value) when is_reference(value), do: "reference"
  defp describe_value_shape(value) when is_function(value), do: "function"
  defp describe_value_shape(_value), do: "term"

  defp proper_list?([]), do: true
  defp proper_list?([_ | rest]), do: proper_list?(rest)
  defp proper_list?(_), do: false

  defp check_startable(module) do
    cond do
      not Code.ensure_loaded?(module) -> {:error, {:module_unavailable, module}}
      not function_exported?(module, :child_spec, 1) -> {:error, {:not_startable, module}}
      true -> :ok
    end
  end

  defp put_child(acc, key, module, opts) do
    case check_startable(module) do
      :ok ->
        spec = Supervisor.child_spec({module, opts}, [])
        %{acc | children: [spec | acc.children]}

      {:error, reason} ->
        skip(acc, key, module, reason)
    end
  end

  defp skip(acc, key, module, reason) do
    %{acc | skipped: [{key, module, reason} | acc.skipped]}
  end

  defp apply_kms_binding do
    binding = Application.get_env(:ash_a2a, :kms)

    if check_startable(AshA2A.Security.KeyManager) == :ok and
         is_list(binding) and Keyword.keyword?(binding) do
      client = Keyword.get(binding, :client)

      if is_atom(client) and not is_nil(client) and not is_boolean(client) and
           Code.ensure_loaded?(client) and
           Application.get_env(:ash_a2a, :cmek_kms_client) in [nil, false] do
        Application.put_env(:ash_a2a, :cmek_kms_client, client)
      end

      kek_id = Keyword.get(binding, :kek_id)

      if is_binary(kek_id) and kek_id != "" and
           Application.get_env(:ash_a2a, :cmek_kek_id) in [nil, false, ""] do
        Application.put_env(:ash_a2a, :cmek_kek_id, kek_id)
      end
    end

    :ok
  end
end
