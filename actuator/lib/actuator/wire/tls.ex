defmodule Actuator.Wire.TLS do
  @moduledoc """
  mTLS listener: TLS 1.3 only, `verify_peer` with `fail_if_no_peer_cert`, so a client
  without a certificate chaining to the pinned CA never reaches `Actuator.Wire`. Fails
  closed at start when cert, key or CA material is not configured.
  """
  use GenServer
  alias Actuator.Wire

  # Bounded concurrent connections: a connection over the cap is closed before any handshake
  # work is spent on it (the peer sees its TLS handshake fail on an established TCP
  # connection). The listen backlog is sized well above the cap, so a burst of connects reaches
  # the acceptor and is decided by the cap, never dropped by the kernel accept queue.
  @max_conns 64
  @backlog 4 * @max_conns
  @cnsa2_groups [:mlkem1024, :secp384r1]
  @default_groups [:secp384r1, :secp256r1]
  @forbidden_cnsa2_tokens MapSet.new([
                            :secp256r1,
                            :x25519mlkem768,
                            :x25519,
                            :mlkem768,
                            :mlkem512,
                            :secp256r1mlkem768,
                            :slh_dsa,
                            :slh_dsa_sha2_128s,
                            :ml_dsa_65,
                            :ml_kem_768,
                            :rsa,
                            :rs256,
                            :ed25519,
                            :eddsa,
                            :sha256,
                            "secp256r1",
                            "x25519mlkem768",
                            "slh_dsa",
                            "slh-dsa",
                            "SLH-DSA",
                            "ML-KEM-768",
                            "ML-DSA-65",
                            "SHA-256",
                            "sha256"
                          ])

  def max_conns, do: @max_conns
  def backlog, do: @backlog
  def cnsa2_supported_groups, do: @cnsa2_groups

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc """
  SSL options for the listener parameterized by cryptographic profile:
  - `0x0014` / `:cnsa2_nss`: enforces `supported_groups: [:mlkem1024, :secp384r1]`
    (overriding OTP 29 `:ssl` default `x25519mlkem768` and excluding `:secp256r1`),
    rejecting `:secp256r1`, `:x25519mlkem768`, `:slh_dsa`, or mixed profiles with
    `0xE401` / `0xE824`.
  - `0x0015` / `:eu_nato_hybrid` (default): preserves `[:secp384r1, :secp256r1]`.
  Returns `{:error, :mtls_config_incomplete}` when cert, key, or CA files are absent.
  """
  def ssl_options(opts) when is_list(opts) do
    with {:ok, profile} <- resolve_profile(opts),
         {:ok, groups, extra} <- validate_profile_opts(profile, opts) do
      files = for k <- [:certfile, :keyfile, :cacertfile], do: opts[k]

      if Enum.all?(files, &regular_file?/1) do
        {:ok,
         [
           :binary,
           {:packet, 4},
           {:packet_size, Wire.max_frame()},
           {:active, false},
           {:reuseaddr, true},
           {:backlog, @backlog},
           {:ip, Keyword.get(opts, :ip, {127, 0, 0, 1})},
           {:versions, [:"tlsv1.3"]},
           {:supported_groups, groups}
         ] ++
           extra ++
           [
             {:certfile, String.to_charlist(opts[:certfile])},
             {:keyfile, String.to_charlist(opts[:keyfile])},
             {:cacertfile, String.to_charlist(opts[:cacertfile])},
             {:verify, :verify_peer},
             {:fail_if_no_peer_cert, true}
           ]}
      else
        {:error, :mtls_config_incomplete}
      end
    end
  end

  defp resolve_profile(opts) do
    cond do
      Keyword.has_key?(opts, :profiles) ->
        resolve_profile_list(Keyword.get(opts, :profiles))

      Keyword.has_key?(opts, :profile) ->
        normalize_profile(Keyword.get(opts, :profile))

      true ->
        {:ok, :eu_nato_hybrid}
    end
  end

  defp resolve_profile_list(list) when is_list(list) do
    parsed = Enum.map(list, &normalize_profile/1)

    case Enum.find(parsed, &match?({:error, _}, &1)) do
      {:error, _} = err ->
        err

      nil ->
        unique = parsed |> Enum.map(fn {:ok, p} -> p end) |> Enum.uniq()

        case unique do
          [single] -> {:ok, single}
          [] -> {:error, {:refusal, 0xE824, "empty cryptographic profile list"}}
          _ -> {:error, {:refusal, 0xE824, "mixed cryptographic profiles 0x0014 and 0x0015 forbidden"}}
        end
    end
  end

  defp resolve_profile_list(_), do: {:error, {:refusal, 0xE824, "invalid cryptographic profiles"}}

  defp normalize_profile(p)
       when p in [0x0014, :"0x0014", "0x0014", :cnsa2_nss, :cnsa2_nss_0x0014, "cnsa2-nss"],
       do: {:ok, :cnsa2_nss}

  defp normalize_profile(p)
       when p in [0x0015, :"0x0015", "0x0015", :eu_nato_hybrid, :eu_nato_hybrid_0x0015, "eu-nato-hybrid"],
       do: {:ok, :eu_nato_hybrid}

  defp normalize_profile(list) when is_list(list), do: resolve_profile_list(list)

  defp normalize_profile(other) do
    {:error, {:refusal, 0xE824, "unsupported cryptographic profile: #{inspect(other)}"}}
  end

  defp validate_profile_opts(:cnsa2_nss, opts) do
    requested_groups = Keyword.get(opts, :supported_groups)

    with {:ok, groups} <- validate_cnsa2_groups(requested_groups),
         :ok <- validate_cnsa2_algs(opts) do
      {:ok, groups,
       [{:ciphers, [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]}]}
    end
  end

  defp validate_profile_opts(:eu_nato_hybrid, opts) do
    groups = Keyword.get(opts, :supported_groups) || @default_groups
    {:ok, groups, []}
  end

  defp validate_cnsa2_groups(nil), do: {:ok, @cnsa2_groups}

  defp validate_cnsa2_groups(groups) when is_list(groups) and groups != [] do
    case Enum.find(groups, &(&1 not in @cnsa2_groups)) do
      nil ->
        {:ok, groups}

      bad ->
        {:error,
         {:refusal, 0xE401,
          "forbidden group #{inspect(bad)} under 0x0014 (CNSA2-NSS requires [:mlkem1024, :secp384r1])"}}
    end
  end

  defp validate_cnsa2_groups(other) do
    {:error, {:refusal, 0xE401, "invalid supported_groups under 0x0014: #{inspect(other)}"}}
  end

  defp validate_cnsa2_algs(opts) do
    candidates =
      for key <- [:alg, :algorithm, :algorithms, :signature_algs, :signature_algs_cert, :pqc_alg],
          val = Keyword.get(opts, key),
          not is_nil(val),
          item <- List.wrap(val) do
        item
      end

    case Enum.find(candidates, &forbidden_cnsa2_alg?/1) do
      nil ->
        :ok

      bad ->
        {:error,
         {:refusal, 0xE401, "forbidden algorithm #{inspect(bad)} under 0x0014 (CNSA2-NSS)"}}
    end
  end

  defp forbidden_cnsa2_alg?(alg) when is_atom(alg) or is_binary(alg) do
    MapSet.member?(@forbidden_cnsa2_tokens, alg) or
      (is_binary(alg) and String.contains?(String.downcase(alg), "slh"))
  end

  defp forbidden_cnsa2_alg?({hash, _sig}) when hash in [:sha256, :sha1, :md5], do: true
  defp forbidden_cnsa2_alg?({_hash, sig}) when sig in [:rsa, :rsa_pss_rsae, :ed25519, :ed448, :slh_dsa], do: true
  defp forbidden_cnsa2_alg?(_), do: false

  defp regular_file?(path) when is_binary(path) and path != "" do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp regular_file?(_), do: false

  @impl true
  def init(opts) do
    with {:ok, ssl} <- ssl_options(opts),
         {:ok, lsock} <- :ssl.listen(Keyword.get(opts, :port, 0), ssl) do
      store = Keyword.fetch!(opts, :store)
      ctx_fun = Keyword.fetch!(opts, :ctx_fun)
      conns = :counters.new(1, [])
      spawn_link(fn -> accept(lsock, store, ctx_fun, conns) end)
      {:ok, %{lsock: lsock}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  def port(pid), do: GenServer.call(pid, :port)

  @impl true
  def handle_call(:port, _, %{lsock: l} = st) do
    {:ok, {_, p}} = :ssl.sockname(l)
    {:reply, p, st}
  end

  defp accept(lsock, store, ctx_fun, conns) do
    case :ssl.transport_accept(lsock) do
      {:ok, t} ->
        if :counters.get(conns, 1) >= @max_conns do
          reject(t)
        else
          :counters.add(conns, 1, 1)

          spawn(fn ->
            try do
              case :ssl.handshake(t, 10_000) do
                {:ok, sock} -> serve(sock, store, ctx_fun)
                _ -> :ok
              end
            after
              :counters.sub(conns, 1, 1)
            end
          end)
        end

        accept(lsock, store, ctx_fun, conns)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept(lsock, store, ctx_fun, conns)
    end
  end

  # `:ssl.close/1` refuses a transport-accepted socket (`notsup_on_transport_accept_socket`)
  # and would leave the TCP connection open. A zero-timeout handshake is the supported way to
  # drop it: it fails at once and closes the connection without spending handshake work.
  defp reject(t) do
    case :ssl.handshake(t, 0) do
      {:ok, sock} -> :ssl.close(sock)
      _ -> :ok
    end
  end

  defp serve(sock, store, ctx_fun) do
    case :ssl.recv(sock, 0, 10_000) do
      {:ok, frame} ->
        _ = :ssl.send(sock, Wire.handle(store, ctx_fun, frame))
        serve(sock, store, ctx_fun)

      _ ->
        :ssl.close(sock)
    end
  end
end
