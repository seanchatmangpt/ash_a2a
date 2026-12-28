# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.L07Tls.Transport do
  @moduledoc """
  Connection setup shared by the framed control-plane clients: a unix socket (default) or
  mutual TLS.

  TLS is selected by `ctx.c2_tls`, a map with:

    * `:host` (string, required) and `:port` (integer, required)
    * `:server_name` (string, optional, defaults to `:host`): SNI and hostname check name
    * a pinned CA, one of `:cacerts` (list of DER binaries) or `:cacertfile` (path)
    * a client identity for mutual TLS, one of `:cert` + `:key` (DER, `{type, der}`) or
      `:certfile` + `:keyfile` (paths)
    * `:crypto_profile` (optional, also read from `:required_profile` on `:c2_tls` or `ctx`):
      `0x0014` (`cnsa2-nss`, default) pins CNSA 2.0 `supported_groups` (`[:mlkem1024, :secp384r1]`)
      and `AES-256-GCM-SHA384`, excluding `:secp256r1` and `:x25519mlkem768`;
      `0x0015` (`eu-nato-pqc2-hybrid`) permits hybrid groups
      (`[:x25519mlkem768, :mlkem1024, :secp384r1, :secp256r1]`) and pins `AES-256-GCM-SHA384`
      (`prf: :sha384`), excluding `:sha256` PRFs. Unsupported profiles fail closed with
      `:c2_tls_config_invalid`; conflicting `ctx.required_profile` and `:c2_tls` profile
      fail closed with `:profile_mismatch`.

  Peer verification (`verify_peer`), the pinned CA and the client certificate are not
  optional and cannot be overridden. When `:c2_tls` is present the client never falls back to
  the unix socket: an incomplete configuration or a failed handshake is a refusal.
  """

  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015
  @cnsa2_supported_groups [:mlkem1024, :secp384r1]
  @eu_nato_supported_groups [:x25519mlkem768, :mlkem1024, :secp384r1, :secp256r1]
  @tls13_aes256_gcm_ciphers [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]

  @type conn :: {:gen_tcp | :ssl, port() | term()}

  @doc """
  Opens a connection. `socket_path` is used only when `ctx` has no `:c2_tls`.
  `base_opts` are the framing options (`packet:`, `active: false`, `:binary`).
  Returns `{:ok, conn}` or `{:error, reason}`; reasons are `:c2_tls_config_invalid`,
  `:profile_mismatch`, `:connect_failed` or `{:tls_refused, term}`.
  """
  @spec connect(String.t() | nil, map(), list(), timeout()) :: {:ok, conn()} | {:error, term()}
  def connect(socket_path, ctx, base_opts, timeout) do
    case Map.get(ctx, :c2_tls) do
      nil -> connect_uds(socket_path, base_opts, timeout)
      cfg -> connect_tls(cfg, ctx, base_opts, timeout)
    end
  end

  @doc false
  def send({:gen_tcp, s}, data), do: :gen_tcp.send(s, data)
  def send({:ssl, s}, data), do: :ssl.send(s, data)

  @doc false
  def recv({:gen_tcp, s}, len, timeout), do: :gen_tcp.recv(s, len, timeout)
  def recv({:ssl, s}, len, timeout), do: :ssl.recv(s, len, timeout)

  @doc false
  def close({:gen_tcp, s}), do: :gen_tcp.close(s)
  def close({:ssl, s}), do: :ssl.close(s)

  defp connect_uds(path, base_opts, timeout) when is_binary(path) do
    case :gen_tcp.connect({:local, String.to_charlist(path)}, 0, base_opts, timeout) do
      {:ok, s} -> {:ok, {:gen_tcp, s}}
      {:error, _} -> {:error, :connect_failed}
    end
  end

  defp connect_uds(_, _, _), do: {:error, :connect_failed}

  defp connect_tls(cfg, ctx, base_opts, timeout) do
    case merge_ctx_profile(cfg, ctx) do
      {:error, _} = err ->
        err

      %{} = merged ->
        case tls_options(merged) do
          {:error, _} = err ->
            err

          {:ok, host, port, tls_opts} ->
            case Application.ensure_all_started(:ssl) do
              {:error, reason} ->
                {:error, {:tls_refused, reason}}

              {:ok, _} ->
                case :ssl.connect(String.to_charlist(host), port, tls_opts ++ base_opts, timeout) do
                  {:ok, s} -> {:ok, {:ssl, s}}
                  {:error, reason} -> {:error, {:tls_refused, reason}}
                end
            end
        end

      _other ->
        {:error, :c2_tls_config_invalid}
    end
  end

  defp tls_options(%{host: host, port: port} = cfg)
       when is_binary(host) and host != "" and is_integer(port) and port > 0 do
    sni = Map.get(cfg, :server_name, host)

    with true <- is_binary(sni) and sni != "",
         {:ok, profile} <- resolve_profile(cfg),
         {:ok, ca} <- ca_opts(cfg),
         {:ok, id} <- identity_opts(cfg) do
      opts =
        [
          verify: :verify_peer,
          versions: [:"tlsv1.3"],
          server_name_indication: String.to_charlist(sni),
          depth: 4
        ] ++ profile_tls_opts(profile) ++ ca ++ id

      {:ok, host, port, opts}
    else
      false -> {:error, :c2_tls_config_invalid}
      :invalid -> {:error, :c2_tls_config_invalid}
      {:error, _reason} -> {:error, :c2_tls_config_invalid}
    end
  end

  defp tls_options(_), do: {:error, :c2_tls_config_invalid}

  defp merge_ctx_profile(cfg, ctx) when is_map(cfg) and is_map(ctx) do
    cfg_raw = first_non_nil(cfg, [:crypto_profile, :required_profile, :profile])

    with {:ok, ctx_raw} <- resolve_ctx_profile(ctx) do
      case {cfg_raw, ctx_raw} do
        {nil, nil} -> cfg
        {nil, required} -> Map.put(cfg, :crypto_profile, required)
        {_cfg_p, nil} -> cfg
        {cfg_p, ctx_p} -> check_profile_agreement(cfg, cfg_p, ctx_p)
      end
    end
  end

  defp merge_ctx_profile(cfg, _ctx), do: cfg

  defp resolve_ctx_profile(ctx) do
    case {Map.get(ctx, :required_profile), Map.get(ctx, :crypto_profile)} do
      {nil, nil} -> {:ok, nil}
      {r, nil} -> {:ok, r}
      {nil, c} -> {:ok, c}
      {r, c} -> check_profile_agreement(r, r, c) |> normalize_ctx_pair()
    end
  end

  defp normalize_ctx_pair({:error, _} = err), do: err
  defp normalize_ctx_pair(val), do: {:ok, val}

  defp check_profile_agreement(on_match, p1, p2) do
    case {normalize_profile(p1), normalize_profile(p2)} do
      {{:ok, norm}, {:ok, norm}} -> on_match
      {{:ok, _}, {:ok, _}} -> {:error, :profile_mismatch}
      _ -> {:error, :c2_tls_config_invalid}
    end
  end

  defp first_non_nil(map, keys) do
    case Enum.find_value(keys, fn key ->
           case Map.fetch(map, key) do
             {:ok, val} when not is_nil(val) -> {:ok, val}
             _ -> nil
           end
         end) do
      {:ok, val} -> val
      nil -> nil
    end
  end

  defp resolve_profile(cfg) do
    cfg
    |> first_non_nil([:crypto_profile, :required_profile, :profile])
    |> normalize_profile()
  end

  defp normalize_profile(nil), do: {:ok, @profile_cnsa2}

  defp normalize_profile(p) when p in [@profile_cnsa2, :cnsa2_nss, "cnsa2-nss"],
    do: {:ok, @profile_cnsa2}

  defp normalize_profile(p)
       when p in [@profile_eu_nato_hybrid, :eu_nato_hybrid, "eu-nato-pqc2-hybrid"],
       do: {:ok, @profile_eu_nato_hybrid}

  defp normalize_profile(_), do: :invalid

  @doc """
  Returns TLS 1.3 `supported_groups` and `ciphers` pinned to the given profile
  (`0x0014` CNSA 2.0 or `0x0015` EU/NATO hybrid).
  """
  def profile_tls_opts(@profile_cnsa2) do
    [
      supported_groups: @cnsa2_supported_groups,
      ciphers: @tls13_aes256_gcm_ciphers
    ]
  end

  def profile_tls_opts(@profile_eu_nato_hybrid) do
    [
      supported_groups: @eu_nato_supported_groups,
      ciphers: @tls13_aes256_gcm_ciphers
    ]
  end

  defp ca_opts(%{cacerts: [_ | _] = certs}) do
    if Enum.all?(certs, &is_binary/1), do: {:ok, [cacerts: certs]}, else: :invalid
  end

  defp ca_opts(%{cacertfile: f}) when is_binary(f) and f != "",
    do: {:ok, [cacertfile: String.to_charlist(f)]}

  defp ca_opts(_), do: :invalid

  defp identity_opts(%{cert: c, key: {t, k}}) when is_binary(c) and is_atom(t) and is_binary(k),
    do: {:ok, [cert: c, key: {t, k}]}

  defp identity_opts(%{certfile: c, keyfile: k})
       when is_binary(c) and c != "" and is_binary(k) and k != "",
       do: {:ok, [certfile: String.to_charlist(c), keyfile: String.to_charlist(k)]}

  defp identity_opts(_), do: :invalid
end
