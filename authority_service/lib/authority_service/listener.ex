defmodule AuthorityService.Listener do
  @moduledoc """
  Typed wire: one length-prefixed JSON frame per connection (`<<len::32, json>>`), size
  bounded by `:max_bytes`, response in the same framing. No Erlang distribution.

  Transports: `{:unix, path}` (socket file mode 0660, bound under a 0700 directory and renamed into place,
  never world-accessible at listen time) or
  `{:tls, port, [certfile:, keyfile:, cacertfile:]}` (TLS 1.3, mutual authentication:
  `verify_peer` + `fail_if_no_peer_cert`).

  Ops: `"approve"` (only with a `:mailbox`; deposits `{approver, effect_digest, generation,
  approval}` for `ApproverChannel.Mailbox`) -> `{"ok": true}` or a refusal; `"issue"` -> `{"ok": true, "certificate": ...}` or
  `{"ok": false, "refusal": code, "detail": [...]}`. Anything else is refused. At most 64
  connections are served at once per listener; one more is answered `too_many_connections`.
  """
  use GenServer
  alias AuthorityService.Issuer

  @default_max 65_536
  @recv_timeout 5_000
  # A connection over the cap is answered with one `too_many_connections` refusal frame and
  # closed. The listen backlog is sized well above the cap, so a burst of connects reaches the
  # acceptor and is decided by the cap, never dropped by the kernel accept queue.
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

  @doc "Port of a TLS listener (useful when started with port 0)."
  def port(pid), do: GenServer.call(pid, :port)

  @impl true
  def init(opts) do
    transport = Keyword.fetch!(opts, :transport)

    with {:ok, lsock} <- listen(transport, opts) do
      st = %{
        lsock: lsock,
        kind: kind(transport),
        issuer: Keyword.fetch!(opts, :issuer),
        mailbox: Keyword.get(opts, :mailbox),
        max: Keyword.get(opts, :max_bytes, @default_max),
        conns: :counters.new(1, []),
        transport: transport
      }

      parent = self()
      spawn_link(fn -> accept(st, parent) end)
      {:ok, st}
    else
      {:error, reason} -> {:stop, {:listen_failed, reason}}
    end
  end

  @impl true
  def handle_call(:port, _, %{lsock: l, kind: :tls} = st) do
    {:ok, {_, p}} = :ssl.sockname(l)
    {:reply, p, st}
  end

  def handle_call(:port, _, st), do: {:reply, nil, st}

  defp kind({:unix, _}), do: :unix
  defp kind({:tls, _, _}), do: :tls

  defp listen({:unix, path}, opts) do
    with {:ok, _profile} <- resolve_profile(opts, []) do
      File.rm(path)
      dir = path <> ".lst"
      File.rm_rf(dir)

      with :ok <- File.mkdir(dir),
           :ok <- File.chmod(dir, 0o700),
           tmp = Path.join(dir, "s"),
           {:ok, l} <-
             :gen_tcp.listen(0, [
               :binary,
               {:ifaddr, {:local, String.to_charlist(tmp)}},
               {:active, false},
               {:packet, :raw},
               {:backlog, @backlog}
             ]),
           :ok <- File.chmod(tmp, 0o660),
           :ok <- File.rename(tmp, path) do
        File.rmdir(dir)
        {:ok, l}
      else
        {:error, _} = e ->
          File.rm_rf(dir)
          e
      end
    end
  end

  defp listen({:tls, port, tls}, opts) do
    with {:ok, ssl} <- ssl_options(tls, opts) do
      :ssl.listen(port, ssl)
    end
  end

  @doc """
  Builds TLS 1.3 `:ssl` options parameterized by cryptographic profile:
  - `0x0014` / `:cnsa2_nss`: enforces `supported_groups: [:mlkem1024, :secp384r1]`
    (overriding OTP 29 `:ssl` default `x25519mlkem768` and excluding `:secp256r1`),
    rejecting `:secp256r1`, `:x25519mlkem768`, `:slh_dsa`, or mixed profiles with
    `0xE401` / `0xE824`.
  - `0x0015` / `:eu_nato_hybrid` (default): preserves `[:secp384r1, :secp256r1]`.
  """
  def ssl_options(tls, opts \\ []) when is_list(tls) and is_list(opts) do
    with {:ok, profile} <- resolve_profile(opts, tls),
         {:ok, groups, extra} <- validate_profile_opts(profile, tls, opts) do
      {:ok,
       [
         :binary,
         {:active, false},
         {:packet, :raw},
         {:reuseaddr, true},
         {:backlog, @backlog},
         {:versions, [:"tlsv1.3"]},
         {:supported_groups, groups}
       ] ++
         extra ++
         [
           {:certfile, Keyword.fetch!(tls, :certfile)},
           {:keyfile, Keyword.fetch!(tls, :keyfile)},
           {:cacertfile, Keyword.fetch!(tls, :cacertfile)},
           {:verify, :verify_peer},
           {:fail_if_no_peer_cert, true}
         ]}
    end
  end

  defp resolve_profile(opts, tls) do
    raw_opts = Keyword.get(opts, :profile)
    raw_tls = Keyword.get(tls, :profile)

    cond do
      Keyword.has_key?(opts, :profiles) or Keyword.has_key?(tls, :profiles) ->
        resolve_profile_list(Keyword.get(opts, :profiles) || Keyword.get(tls, :profiles))

      not is_nil(raw_opts) and not is_nil(raw_tls) ->
        with {:ok, p1} <- normalize_profile(raw_opts),
             {:ok, p2} <- normalize_profile(raw_tls) do
          if p1 == p2 do
            {:ok, p1}
          else
            {:error, {:refusal, 0xE824, "conflicting cryptographic profiles 0x0014 and 0x0015"}}
          end
        end

      not is_nil(raw_opts) ->
        normalize_profile(raw_opts)

      not is_nil(raw_tls) ->
        normalize_profile(raw_tls)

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

  defp validate_profile_opts(:cnsa2_nss, tls, opts) do
    requested_groups = Keyword.get(tls, :supported_groups) || Keyword.get(opts, :supported_groups)

    with {:ok, groups} <- validate_cnsa2_groups(requested_groups),
         :ok <- validate_cnsa2_algs(tls, opts) do
      {:ok, groups,
       [{:ciphers, [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]}]}
    end
  end

  defp validate_profile_opts(:eu_nato_hybrid, tls, opts) do
    groups =
      Keyword.get(tls, :supported_groups) || Keyword.get(opts, :supported_groups) || @default_groups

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

  defp validate_cnsa2_algs(tls, opts) do
    candidates =
      for key <- [:alg, :algorithm, :algorithms, :signature_algs, :signature_algs_cert, :pqc_alg],
          src <- [tls, opts],
          val = Keyword.get(src, key),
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

  defp accept(st, parent) do
    case do_accept(st) do
      {:ok, sock} ->
        if :counters.get(st.conns, 1) >= @max_conns do
          refuse_over_cap(st.kind, sock)
        else
          :counters.add(st.conns, 1, 1)

          pid =
            spawn(fn ->
              receive do
                :go ->
                  try do
                    case finish_accept(st.kind, sock) do
                      {:ok, ready_sock} ->
                        try do
                          handle(st, ready_sock)
                        after
                          close(st.kind, ready_sock)
                        end

                      {:error, _} ->
                        close(st.kind, sock)
                    end
                  after
                    :counters.sub(st.conns, 1, 1)
                  end
              end
            end)

          _ = controlling(st.kind, sock, pid)
          send(pid, :go)
        end

        accept(st, parent)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept(st, parent)
    end
  end

  defp refuse_over_cap(:unix, sock) do
    body = Jason.encode!(refusal(:too_many_connections, []))
    _ = send_(:unix, sock, <<byte_size(body)::32, body::binary>>)
    close(:unix, sock)
  end

  defp refuse_over_cap(:tls, sock) do
    pid =
      spawn(fn ->
        receive do
          :go ->
            case finish_accept(:tls, sock) do
              {:ok, ready} ->
                body = Jason.encode!(refusal(:too_many_connections, []))
                _ = send_(:tls, ready, <<byte_size(body)::32, body::binary>>)
                close(:tls, ready)

              {:error, _} ->
                close(:tls, sock)
            end
        end
      end)

    _ = controlling(:tls, sock, pid)
    send(pid, :go)
  end

  defp do_accept(%{kind: :unix, lsock: l}), do: :gen_tcp.accept(l)

  defp do_accept(%{kind: :tls, lsock: l}), do: :ssl.transport_accept(l)

  defp finish_accept(:unix, sock), do: {:ok, sock}
  defp finish_accept(:tls, sock), do: :ssl.handshake(sock, @recv_timeout)

  defp controlling(:unix, s, pid), do: :gen_tcp.controlling_process(s, pid)
  defp controlling(:tls, s, pid), do: :ssl.controlling_process(s, pid)

  defp close(:unix, s), do: :gen_tcp.close(s)
  defp close(:tls, s), do: :ssl.close(s)

  defp recv(:unix, s, n), do: :gen_tcp.recv(s, n, @recv_timeout)
  defp recv(:tls, s, n), do: :ssl.recv(s, n, @recv_timeout)
  defp send_(:unix, s, d), do: :gen_tcp.send(s, d)
  defp send_(:tls, s, d), do: :ssl.send(s, d)

  defp handle(st, sock) do
    reply =
      with {:ok, <<len::32>>} <- recv(st.kind, sock, 4) |> or_malformed(),
           true <- len <= st.max or {:refuse, :request_too_large},
           {:ok, body} <-
             if(len == 0, do: {:ok, <<>>}, else: recv(st.kind, sock, len)) |> or_malformed(),
           {:ok, req} <- Sa2aCrypto.StrictJson.decode(body, canonical: false) |> or_malformed(),
           true <- is_map(req) or {:refuse, :malformed_request} do
        dispatch(req, st)
      else
        {:refuse, code} -> refusal(code, [])
        false -> refusal(:malformed_request, [])
      end

    body = Jason.encode!(reply)
    send_(st.kind, sock, <<byte_size(body)::32, body::binary>>)
  end

  defp or_malformed({:ok, _} = ok), do: ok
  defp or_malformed(_), do: {:refuse, :malformed_request}

  defp dispatch(%{"op" => "issue"} = req, st) do
    case Issuer.issue(st.issuer, req) do
      {:ok, cert} -> %{"ok" => true, "certificate" => cert}
      {:refused, code, detail} -> refusal(code, detail)
    end
  end

  # Approver channel: deposit one signed approval for a later `issue` (the Issuer re-verifies
  # it; this op grants nothing). Only available when a `:mailbox` is configured.
  defp dispatch(
         %{
           "op" => "approve",
           "approver" => approver,
           "effect_digest" => digest,
           "generation" => gen,
           "approval" => approval
         },
         %{mailbox: mb}
       )
       when not is_nil(mb) do
    case AuthorityService.ApproverChannel.Mailbox.submit(mb, approver, digest, gen, approval) do
      :ok -> %{"ok" => true}
      {:error, code} -> refusal(code, [])
    end
  end

  defp dispatch(%{"op" => "approve"}, %{mailbox: mb}) when not is_nil(mb),
    do: refusal(:malformed_request, [])

  defp dispatch(_, _), do: refusal(:unknown_op, [])

  defp refusal(code, detail) when is_list(detail) do
    %{
      "ok" => false,
      "refusal" => format_refusal_code(code),
      "detail" => Enum.map(detail, &if(is_atom(&1), do: Atom.to_string(&1), else: "other"))
    }
  end

  defp refusal(code, detail), do: refusal(code, [detail])

  defp format_refusal_code(code) when is_atom(code), do: Atom.to_string(code)

  defp format_refusal_code(code) when is_tuple(code) and tuple_size(code) > 0,
    do: code |> elem(0) |> format_refusal_code()

  defp format_refusal_code(code) when is_binary(code) do
    if String.valid?(code), do: code, else: inspect(code)
  end

  defp format_refusal_code(code), do: inspect(code)
end
