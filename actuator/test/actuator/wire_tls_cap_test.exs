defmodule Actuator.WireTlsCapTest do
  @moduledoc """
  W2-06. The mTLS listener's
  connection cap, driven over real :ssl connections with a real openssl-made PKI.
  """
  use ExUnit.Case, async: false
  alias Actuator.{Kit, Store}
  alias Actuator.Wire.TLS

  @openssl System.find_executable("openssl")

  @tag skip: if(@openssl, do: false, else: "openssl not installed")
  test "mTLS connections beyond the cap are closed, the listener survives and recovers" do
    Process.flag(:trap_exit, true)
    dir = Kit.tmp_dir("tlscap")
    {:ok, store} = Store.start_link(state_dir: dir)
    pki = make_pki(dir)
    b = Kit.build(state_dir: dir)

    {:ok, tls} =
      TLS.start_link(
        store: store,
        ctx_fun: fn -> {:ok, b.ctx} end,
        port: 0,
        certfile: pki.server_cert,
        keyfile: pki.server_key,
        cacertfile: pki.ca
      )

    port = TLS.port(tls)

    opts = [
      :binary,
      {:packet, 4},
      {:active, false},
      {:versions, [:"tlsv1.3"]},
      {:verify, :verify_peer},
      {:cacertfile, String.to_charlist(pki.ca)},
      {:server_name_indication, ~c"localhost"},
      {:certfile, String.to_charlist(pki.client_cert)},
      {:keyfile, String.to_charlist(pki.client_key)}
    ]

    connect = fn -> :ssl.connect(~c"127.0.0.1", port, opts, 5_000) end

    # The acceptor is sequential and counts a connection before handshaking it, so once
    # connect/4 returns for the Nth client, that client is already counted.
    held =
      for _ <- 1..TLS.max_conns() do
        {:ok, s} = connect.()
        s
      end

    over =
      case connect.() do
        {:ok, s} ->
          _ = :ssl.send(s, ~s({"op":"health"}))
          r = :ssl.recv(s, 0, 3_000)
          :ssl.close(s)
          r

        {:error, _} = e ->
          e
      end

    assert {:error, _} = over

    # a held connection is still served: the cap refuses new peers, it does not drop old ones
    [first | rest] = held
    :ok = :ssl.send(first, ~s({"op":"health"}))
    assert {:ok, resp} = :ssl.recv(first, 0, 5_000)
    assert %{"ok" => true} = Jason.decode!(resp)

    Enum.each([first | rest], &:ssl.close/1)

    # slots are released asynchronously when the server sees the close; retry, bounded
    assert recovered?(connect, 50)
  end

  @tag skip: if(@openssl, do: false, else: "openssl not installed")
  test "burst: cap+N bare TCP connects all reach the listener; exactly cap handshake, N are closed by the cap" do
    Process.flag(:trap_exit, true)
    dir = Kit.tmp_dir("tlsburst")
    {:ok, store} = Store.start_link(state_dir: dir)
    pki = make_pki(dir)
    b = Kit.build(state_dir: dir)

    {:ok, tls} =
      TLS.start_link(
        store: store,
        ctx_fun: fn -> {:ok, b.ctx} end,
        port: 0,
        certfile: pki.server_cert,
        keyfile: pki.server_key,
        cacertfile: pki.ca
      )

    port = TLS.port(tls)
    extra = 32
    assert TLS.backlog() >= TLS.max_conns() + extra

    ssl_opts = [
      {:versions, [:"tlsv1.3"]},
      {:verify, :verify_peer},
      {:cacertfile, String.to_charlist(pki.ca)},
      {:server_name_indication, ~c"localhost"},
      {:certfile, String.to_charlist(pki.client_cert)},
      {:keyfile, String.to_charlist(pki.client_key)}
    ]

    # The burst: bare TCP connects, no handshake in between. Every one must be established
    # (none dropped by the kernel accept queue).
    tcp =
      for _ <- 1..(TLS.max_conns() + extra) do
        assert {:ok, s} =
                 :gen_tcp.connect(~c"127.0.0.1", port, [
                   :binary,
                   {:packet, :raw},
                   {:active, false}
                 ])

        s
      end

    # The acceptor takes connections in arrival order and counts each before its handshake,
    # so the first `cap` handshakes succeed and every later one is closed by the cap.
    outcomes =
      for s <- tcp do
        t0 = System.monotonic_time(:millisecond)

        case :ssl.connect(s, ssl_opts, 5_000) do
          {:ok, t} ->
            :ok = :ssl.setopts(t, [{:packet, 4}])
            :ok = :ssl.send(t, ~s({"op":"health"}))
            assert {:ok, resp} = :ssl.recv(t, 0, 5_000)
            assert %{"ok" => true} = Jason.decode!(resp)
            {:served, t}

          {:error, why} ->
            # closed by the listener at once, not left open until the client gives up
            assert why != :timeout
            assert System.monotonic_time(:millisecond) - t0 < 2_000
            :refused
        end
      end

    kinds = Enum.map(outcomes, fn o -> if o == :refused, do: :refused, else: :served end)
    assert Enum.frequencies(kinds) == %{served: TLS.max_conns(), refused: extra}
    assert Enum.take(kinds, TLS.max_conns()) |> Enum.uniq() == [:served]
    for {:served, t} <- outcomes, do: :ssl.close(t)
  end

  @tag :cnsa2_0x0014
  @tag skip: if(@openssl, do: false, else: "openssl not installed")
  test "0x0014 (:cnsa2_nss) enforces supported_groups [:mlkem1024, :secp384r1] and serves real P-384 mTLS" do
    Process.flag(:trap_exit, true)
    dir = Kit.tmp_dir("tlscnsa2")
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = make_pki(dir, "secp384r1", "sha384")

    base_opts = [
      certfile: pki.server_cert,
      keyfile: pki.server_key,
      cacertfile: pki.ca
    ]

    assert {:ok, ssl_opts} = TLS.ssl_options(Keyword.put(base_opts, :profile, 0x0014))
    assert Keyword.get(ssl_opts, :supported_groups) == [:mlkem1024, :secp384r1]
    assert {:ok, ssl_opts_atom} = TLS.ssl_options(Keyword.put(base_opts, :profile, :cnsa2_nss))
    assert Keyword.get(ssl_opts_atom, :supported_groups) == [:mlkem1024, :secp384r1]

    {:ok, tls} =
      TLS.start_link(
        [
          store: :cnsa2_noop_store,
          ctx_fun: fn -> {:error, :unused} end,
          port: 0,
          profile: 0x0014
        ] ++ base_opts
      )

    port = TLS.port(tls)

    client_base = [
      :binary,
      {:packet, 4},
      {:active, false},
      {:versions, [:"tlsv1.3"]},
      {:verify, :verify_peer},
      {:cacertfile, String.to_charlist(pki.ca)},
      {:server_name_indication, ~c"localhost"},
      {:certfile, String.to_charlist(pki.client_cert)},
      {:keyfile, String.to_charlist(pki.client_key)}
    ]

    assert {:ok, s} =
             :ssl.connect(
               ~c"127.0.0.1",
               port,
               client_base ++ [{:supported_groups, [:mlkem1024, :secp384r1]}],
               5_000
             )

    :ok = :ssl.send(s, ~s({"op":"health"}))
    assert {:ok, resp} = :ssl.recv(s, 0, 5_000)
    assert %{"ok" => true} = Jason.decode!(resp)
    :ssl.close(s)

    # Disallowed groups cannot negotiate TLS 1.3 with 0x0014 listener
    assert {:error, _} =
             :ssl.connect(
               ~c"127.0.0.1",
               port,
               client_base ++ [{:supported_groups, [:secp256r1]}],
               5_000
             )

    assert {:error, _} =
             :ssl.connect(
               ~c"127.0.0.1",
               port,
               client_base ++ [{:supported_groups, [:x25519mlkem768]}],
               5_000
             )
  end

  @tag :cnsa2_0x0014
  @tag skip: if(@openssl, do: false, else: "openssl not installed")
  test "RED WITNESS: 0x0014 rejects :secp256r1, :x25519mlkem768, :slh_dsa (0xE401) and 0x0014+0x0015 mix (0xE824)" do
    Process.flag(:trap_exit, true)
    dir = Kit.tmp_dir("tlscnsa2rw")
    on_exit(fn -> File.rm_rf!(dir) end)
    pki = make_pki(dir, "secp384r1", "sha384")

    base_opts = [
      certfile: pki.server_cert,
      keyfile: pki.server_key,
      cacertfile: pki.ca
    ]

    assert {:error, {:refusal, 0xE401, _}} =
             TLS.ssl_options(base_opts ++ [profile: 0x0014, supported_groups: [:secp256r1]])

    assert {:error, {:refusal, 0xE401, _}} =
             TLS.ssl_options(base_opts ++ [profile: :cnsa2_nss, supported_groups: [:x25519mlkem768]])

    assert {:error, {:refusal, 0xE401, _}} =
             TLS.ssl_options(base_opts ++ [profile: 0x0014, alg: :slh_dsa])

    assert {:error, {:refusal, 0xE824, _}} =
             TLS.ssl_options(base_opts ++ [profile: [0x0014, 0x0015]])

    assert {:error, {:refusal, 0xE824, _}} =
             TLS.start_link(
               [
                 store: :cnsa2_noop_store,
                 ctx_fun: fn -> {:error, :unused} end,
                 port: 0,
                 profile: [0x0014, 0x0015]
               ] ++ base_opts
             )

    assert {:error, {:refusal, 0xE401, _}} =
             TLS.start_link(
               [
                 store: :cnsa2_noop_store,
                 ctx_fun: fn -> {:error, :unused} end,
                 port: 0,
                 profile: 0x0014,
                 supported_groups: [:secp256r1]
               ] ++ base_opts
             )
  end

  defp recovered?(_connect, 0), do: false

  defp recovered?(connect, n) do
    with {:ok, s} <- connect.(),
         :ok <- :ssl.send(s, ~s({"op":"health"})),
         {:ok, resp} <- :ssl.recv(s, 0, 1_000) do
      :ssl.close(s)
      match?(%{"ok" => true}, Jason.decode!(resp))
    else
      _ ->
        # wait on a timer message rather than sleeping the test process unconditionally
        ref = make_ref()
        Process.send_after(self(), {:retry, ref}, 100)

        receive do
          {:retry, ^ref} -> :ok
        end

        recovered?(connect, n - 1)
    end
  end

  defp make_pki(dir, curve \\ "prime256v1", digest \\ "sha256") do
    f = &Path.join(dir, &1)

    sh = fn args ->
      {out, 0} = System.cmd(@openssl, args, stderr_to_stdout: true)
      out
    end

    sh.(
      ~w(req -x509 -newkey ec -pkeyopt ec_paramgen_curve:#{curve} -#{digest} -nodes -days 2 -subj /CN=actuator-test-ca -keyout #{f.("ca.key")} -out #{f.("ca.pem")})
    )

    for {name, cn, ext} <- [
          {"server", "localhost", "subjectAltName=DNS:localhost,IP:127.0.0.1"},
          {"client", "authority", "subjectAltName=DNS:authority"}
        ] do
      sh.(
        ~w(req -newkey ec -pkeyopt ec_paramgen_curve:#{curve} -#{digest} -nodes -subj /CN=#{cn} -keyout #{f.(name <> ".key")} -out #{f.(name <> ".csr")})
      )

      File.write!(f.(name <> ".ext"), ext <> "\n")

      sh.(
        ~w(x509 -req -in #{f.(name <> ".csr")} -CA #{f.("ca.pem")} -CAkey #{f.("ca.key")} -CAcreateserial -#{digest} -days 2 -extfile #{f.(name <> ".ext")} -out #{f.(name <> ".pem")})
      )
    end

    %{
      ca: f.("ca.pem"),
      server_cert: f.("server.pem"),
      server_key: f.("server.key"),
      client_cert: f.("client.pem"),
      client_key: f.("client.key")
    }
  end
end
