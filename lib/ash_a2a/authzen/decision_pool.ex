# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.AuthZEN.DecisionPool do
  @moduledoc """
  Real HTTP connection pool and local TTL decision cache for AuthZEN PDP
  evaluation. `post/4` runs the actual POST to the PDP through a named
  `Finch` pool; `cache_get/3` and `cache_put/4` provide local decision
  caching with a configured TTL.

  The pool process is a GenServer that owns the Finch pool and the ETS
  cache table. `child_spec/1` is provided so operators can run it under
  their own supervision tree; `ensure_started/0` lazily starts it (unlinked,
  temporary) when no supervisor owns it, so a bare evaluation call still
  has a real pool behind it. If the process dies, the cache dies with it
  and the next `ensure_started/0` rebuilds both — the failure mode is a
  cache miss, never a stale allow.
  """

  use GenServer

  @finch Module.concat(__MODULE__, "Finch")
  @table Module.concat(__MODULE__, "Cache")
  @max_entries 10_000
  @default_timeout 5_000

  @doc "Supervision child spec: one GenServer owning one Finch pool and the ETS cache."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    %{
      id: name,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Lazily starts the pool if it is not already running. Unlinked
  (`GenServer.start/3`): the pool outlives the calling process. Returns
  `:ok` when the pool is (now) already running (with a matching `:profile`) or
  a typed error otherwise (`{:error, {:profile_mismatch, running, requested}}`
  if a pool is already running under a different profile).
  """
  @spec ensure_started(keyword()) :: :ok | {:error, term()}
  def ensure_started(opts \\ []) do
    with {:ok, requested} <- parse_profile(opts) do
      case GenServer.whereis(__MODULE__) do
        nil ->
          case GenServer.start(__MODULE__, opts, name: __MODULE__) do
            {:ok, _pid} -> :ok
            {:error, :normal} -> {:error, :pool_unavailable}
            {:error, {:already_started, pid}} -> verify_running_profile(pid, requested)
            {:error, _reason} = error -> error
          end

        pid when is_pid(pid) ->
          verify_running_profile(pid, requested)
      end
    end
  end

  defp verify_running_profile(pid, requested) do
    case GenServer.call(pid, :profile) do
      ^requested -> :ok
      running -> {:error, {:profile_mismatch, running, requested}}
    end
  catch
    :exit, _ -> {:error, :pool_unavailable}
  end

  @doc """
  Runs the real POST to the PDP endpoint through the named Finch pool.
  Requires an `"https://"` URL unless `allow_http: true` is explicitly passed
  for a local test seam; non-HTTPS URLs fail closed with
  `{:error, :https_required}`. Transport failure or timeout collapses to the
  typed `{:error, :pdp_unreachable}` fail-closed refusal; non-2xx collapses to
  `{:error, {:pdp_error, status}}`. Returns `{:ok, status, body}` on 2xx.
  """
  @spec post(String.t(), iodata(), [{String.t(), String.t()}], keyword()) ::
          {:ok, pos_integer(), binary()}
          | {:error, :https_required}
          | {:error, :pdp_unreachable}
          | {:error, {:pdp_error, pos_integer()}}
  def post(url, body, headers, opts \\ []) when is_list(opts) do
    with :ok <- validate_post_scheme(url, opts) do
      request = Finch.build(:post, url, headers, body)
      timeout = Keyword.get(opts, :receive_timeout, @default_timeout)

      try do
        case Finch.request(request, @finch, receive_timeout: timeout) do
          {:ok, %Finch.Response{status: status, body: body}} when status in 200..299 ->
            {:ok, status, body}

          {:ok, %Finch.Response{status: status}} ->
            {:error, {:pdp_error, status}}

          {:error, _exception} ->
            {:error, :pdp_unreachable}
        end
      catch
        :exit, _ -> {:error, :pdp_unreachable}
      end
    end
  end

  defp validate_post_scheme(url, opts) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        case String.downcase(scheme) do
          "https" ->
            :ok

          "http" ->
            if Keyword.get(opts, :allow_http, false) === true do
              :ok
            else
              {:error, :https_required}
            end

          _ ->
            {:error, :https_required}
        end

      _ ->
        {:error, :https_required}
    end
  end

  defp validate_post_scheme(_url, _opts), do: {:error, :https_required}

  @doc """
  Reads a cached decision for `{endpoint, encoded_request}` (scoped by
  `:policy_decision_point` or `:scope` when provided in `opts` or `{pdp, endpoint}`)
  that has not passed its TTL. Returns `{:ok, decision}` (the cached
  `%AshA2A.AuthZEN.Types.Decision{}`), `:miss`, or `:expired`.
  """
  @spec cache_get(String.t() | {term(), String.t()}, iodata(), integer(), keyword()) ::
          {:ok, AshA2A.AuthZEN.Types.Decision.t()} | :miss | :expired
  def cache_get(endpoint, encoded_request, now_ms, opts \\ []) when is_list(opts) do
    key = cache_key(endpoint, encoded_request, opts)

    case :ets.lookup(@table, key) do
      [{_key, {decision, expires_at}}] when is_integer(expires_at) ->
        if expires_at > now_ms, do: {:ok, decision}, else: :expired

      _ ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc """
  Stores a decision under `{endpoint, encoded_request}` until `now_ms +
  ttl_ms`. `ttl_ms <= 0` writes nothing (dead entries are never stored),
  and a cold table degrades to `false` (write lost, next read is a miss) —
  both failure modes are cache misses, never stale allows.
  """
  @spec cache_put(
          String.t() | {term(), String.t()},
          iodata(),
          AshA2A.AuthZEN.Types.Decision.t(),
          keyword()
        ) :: boolean()
  def cache_put(endpoint, encoded_request, decision, opts) do
    cache_insert(endpoint, encoded_request, decision, opts) == :ok
  end

  @doc """
  Like `cache_put/4` but with a typed result. The 10_000-entry cap is hard:
  the check-and-insert runs inside the owning GenServer, so concurrent
  callers are serialized and the table can never exceed the cap.

  Returns `:ok`, `{:error, :cache_full}` (cap reached after sweeping expired
  entries), `{:error, :ttl_not_positive}`, or `{:error, :pool_unavailable}`
  (owner not running).
  """
  @spec cache_insert(
          String.t() | {term(), String.t()},
          iodata(),
          AshA2A.AuthZEN.Types.Decision.t(),
          keyword()
        ) ::
          :ok
          | {:error, :cache_full}
          | {:error, :ttl_not_positive}
          | {:error, :pool_unavailable}
  def cache_insert(endpoint, encoded_request, decision, opts) do
    now_ms = Keyword.fetch!(opts, :now_ms)
    ttl_ms = Keyword.fetch!(opts, :ttl_ms)

    if is_integer(ttl_ms) and ttl_ms > 0 do
      key = cache_key(endpoint, encoded_request, opts)

      try do
        GenServer.call(__MODULE__, {:insert, key, decision, now_ms, now_ms + ttl_ms})
      catch
        :exit, _ -> {:error, :pool_unavailable}
      end
    else
      {:error, :ttl_not_positive}
    end
  end

  # Runs only inside the owning process. Replacing an existing key never grows
  # the table; at capacity, expired entries are swept first.
  defp insert_bounded(key, decision, now_ms, expires_at) do
    if :ets.member(@table, key) or room_for_entry?(now_ms) do
      :ets.insert(@table, {key, {decision, expires_at}})
      :ok
    else
      {:error, :cache_full}
    end
  end

  defp room_for_entry?(now_ms) do
    if :ets.info(@table, :size) < @max_entries do
      true
    else
      :ets.select_delete(@table, [{{:_, {:_, :"$1"}}, [{:"=<", :"$1", now_ms}], [true]}])
      :ets.info(@table, :size) < @max_entries
    end
  end

  @doc "Drops all cached decisions. Real invalidation witness for tests and operators."
  @spec cache_clear() :: :ok
  def cache_clear do
    if :ets.whereis(@table) == :undefined do
      :ok
    else
      :ets.delete_all_objects(@table)
      :ok
    end
  end

  @impl GenServer
  def init(opts) do
    profile =
      case parse_profile(opts) do
        {:ok, normalized} ->
          normalized

        {:error, {:unsupported_profile, other}} ->
          raise ArgumentError, "unsupported TLS profile: #{inspect(other)}"
      end

    transport_opts = transport_opts_for(profile)

    {:ok, _finch_pid} =
      Finch.start_link(
        name: @finch,
        pools: %{
          default: [
            protocols: [:http1],
            conn_opts: [
              protocols: [:http1],
              transport_opts: transport_opts
            ]
          ]
        }
      )

    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    {:ok, %{profile: profile}}
  end

  defp parse_profile(opts) do
    case Keyword.get(opts, :profile, :"0x0014") do
      p when p in [:"0x0014", 0x0014] -> {:ok, :"0x0014"}
      p when p in [:"0x0015", 0x0015] -> {:ok, :"0x0015"}
      other -> {:error, {:unsupported_profile, other}}
    end
  end

  defp transport_opts_for(profile) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get()
    ] ++ profile_transport_opts(profile)
  end

  defp profile_transport_opts(:"0x0014") do
    [
      versions: [:"tlsv1.3"],
      supported_groups: [:mlkem1024, :secp384r1],
      ciphers: [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]
    ]
  end

  defp profile_transport_opts(:"0x0015") do
    [
      supported_groups: [:secp384r1, :secp256r1]
    ]
  end

  @impl GenServer
  def handle_call(:profile, _from, %{profile: profile} = state) do
    {:reply, profile, state}
  end

  def handle_call({:insert, key, decision, now_ms, expires_at}, _from, state) do
    {:reply, insert_bounded(key, decision, now_ms, expires_at), state}
  end

  defp cache_key({pdp, endpoint}, encoded_request, opts) do
    scope = cache_scope(opts) || pdp
    hash_cache_key(scope, endpoint, encoded_request)
  end

  defp cache_key(endpoint, encoded_request, opts) do
    scope = cache_scope(opts)
    hash_cache_key(scope, endpoint, encoded_request)
  end

  defp cache_scope(opts) do
    case Keyword.fetch(opts, :policy_decision_point) do
      {:ok, pdp} when not is_nil(pdp) -> pdp
      _ -> Keyword.get(opts, :scope)
    end
  end

  defp hash_cache_key(scope, endpoint, encoded_request) do
    :crypto.hash(
      :sha512,
      :erlang.term_to_binary({scope, endpoint, IO.iodata_to_binary(encoded_request)}, [:deterministic])
    )
  end
end
