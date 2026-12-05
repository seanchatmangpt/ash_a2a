# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc20SecurityTest do
  @moduledoc """
  ERRC-20 security regression courts. Each test fails on the pre-fix behavior:

    1. DLP plug fails closed (413/400, halted, inner plug never reached) and
       redacts array-shaped JSON-RPC `params`;
    2. DataResidency refuses map/list-shaped tags and treats blank
       `:data_jurisdiction` overrides as absent;
    3. CMEK refuses a non-256-bit DEK with `:refused_cmek_tamper_detected`;
    4. WorkloadWatcher schedules rotation in milliseconds (read from the real
       watcher's live timer).

  Real collaborators only: real Plug.Conn, real AES-GCM, real X.509 certs and
  a real UNIX-socket SPIRE-agent emulation. No mocks, no fixed sleeps.
  """

  use ExUnit.Case, async: true

  import Bitwise

  alias AshA2A.Security.CMEK
  alias AshA2A.Security.DataResidency
  alias AshA2A.Security.DLPFilter
  alias AshA2A.SPIFFE.WorkloadWatcher

  @dlp_key String.duplicate("k", 32)

  # ------------------------------------------------------------------
  # Inner plugs / adapters (real implementations, not mocks)
  # ------------------------------------------------------------------

  defmodule ReachedInner do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      conn
      |> assign(:seen_body, body)
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "INNER_REACHED")
    end
  end

  defmodule ForbiddenInner do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts

    def call(_conn, _opts), do: raise("inner plug must not be reached on a fail-closed refusal")
  end

  defmodule UnreadableAdapter do
    @moduledoc false
    # Wraps the real Plug.Test adapter; the request body read fails.
    def read_req_body({_mod, _state}, _opts), do: {:error, :timeout}

    def send_resp({mod, state}, status, headers, body) do
      {:ok, sent, state} = mod.send_resp(state, status, headers, body)
      {:ok, sent, {mod, state}}
    end
  end

  # ------------------------------------------------------------------
  # (1) DLP plug
  # ------------------------------------------------------------------

  describe "DLP plug" do
    test "oversized body is refused 413 and halted without reaching the inner plug" do
      opts = DLPFilter.Plug.init(inner: ForbiddenInner, dlp: [key: @dlp_key])
      body = :binary.copy("a", 65_000_000)

      conn =
        :post
        |> Plug.Test.conn("/", body)
        |> DLPFilter.Plug.call(opts)

      assert conn.halted
      assert conn.status == 413

      assert %{"error" => "dlp_body_too_large"} =
               Jason.decode!(Plug.Test.sent_resp(conn) |> elem(2))
    end

    test "unreadable body is refused 400 and halted without reaching the inner plug" do
      opts = DLPFilter.Plug.init(inner: ForbiddenInner, dlp: [key: @dlp_key])
      base = Plug.Test.conn(:post, "/", "{}")
      conn = %{base | adapter: {UnreadableAdapter, base.adapter}}

      conn = DLPFilter.Plug.call(conn, opts)

      assert conn.halted
      assert conn.status == 400
    end

    test "array-shaped JSON-RPC params are redacted before the inner plug reads them" do
      opts = DLPFilter.Plug.init(inner: ReachedInner, dlp: [key: @dlp_key])

      request =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "message/send",
          "params" => ["my ssn is 123-45-6789", "card 4111 1111 1111 1111"]
        })

      conn =
        :post
        |> Plug.Test.conn("/", request)
        |> DLPFilter.Plug.call(opts)

      assert conn.status == 200
      seen = conn.assigns.seen_body
      refute seen =~ "123-45-6789"
      refute seen =~ "4111 1111 1111 1111"
      assert seen =~ "dlt1_"
      assert %{"params" => [_, _]} = Jason.decode!(seen)
    end

    test "object-shaped params are still redacted (control)" do
      opts = DLPFilter.Plug.init(inner: ReachedInner, dlp: [key: @dlp_key])

      request =
        Jason.encode!(%{
          "jsonrpc" => "2.0",
          "method" => "m",
          "params" => %{"t" => "ssn 123-45-6789"}
        })

      conn = :post |> Plug.Test.conn("/", request) |> DLPFilter.Plug.call(opts)

      refute conn.assigns.seen_body =~ "123-45-6789"
    end
  end

  # ------------------------------------------------------------------
  # (2) Data residency
  # ------------------------------------------------------------------

  describe "DataResidency" do
    test "map-shaped tag is a residency violation, not untagged" do
      workload = %{"data_jurisdiction" => %{"region" => "eu"}}

      assert {:error, :refused_data_residency_violation, _} =
               DataResidency.admit(workload, node_region: "eu-west-1")
    end

    test "list-shaped tag is a residency violation, not untagged" do
      workload = %{"metadata" => %{"data_jurisdiction" => ["EU", "US"]}}

      assert {:error, :refused_data_residency_violation, _} =
               DataResidency.admit(workload, node_region: "eu-west-1")
    end

    test "map-shaped tag on a node of unknown region fails closed" do
      workload = %{data_jurisdiction: %{"region" => "eu"}}
      refute match?({:ok, _}, DataResidency.admit(workload, node_region: "us-east-1"))
    end

    test "blank or whitespace override counts as untagged" do
      for blank <- ["", "   ", "\t\n", nil] do
        assert {:ok, %{matched_via: :untagged}} =
                 DataResidency.admit(%{}, data_jurisdiction: blank, node_region: "us-east-1")
      end
    end

    test "blank override falls through to the workload's own tag" do
      assert {:error, :refused_data_residency_violation, _} =
               DataResidency.admit(%{"data_jurisdiction" => "EU"},
                 data_jurisdiction: "  ",
                 node_region: "us-east-1"
               )

      assert {:ok, %{matched_via: :group}} =
               DataResidency.admit(%{"data_jurisdiction" => "EU"},
                 data_jurisdiction: "",
                 node_region: "eu-west-1"
               )
    end
  end

  # ------------------------------------------------------------------
  # (3) CMEK
  # ------------------------------------------------------------------

  describe "CMEK decrypt_payload/2" do
    setup do
      dek = CMEK.generate_dek()
      {:ok, payload} = CMEK.encrypt_payload("top secret", dek)

      envelope =
        Map.merge(payload, %{wrapped_dek: "wrapped", kek_version_id: 1})

      {:ok, dek: dek, envelope: envelope}
    end

    test "control: a 256-bit DEK round-trips", %{dek: dek, envelope: envelope} do
      assert {:ok, "top secret"} = CMEK.decrypt_payload(envelope, dek)
    end

    test "DEKs that are not 256 bits are refused as tamper", %{envelope: envelope} do
      for bad <- [
            :crypto.strong_rand_bytes(16),
            :crypto.strong_rand_bytes(24),
            <<>>,
            :crypto.strong_rand_bytes(33),
            nil,
            123
          ] do
        assert {:error, :refused_cmek_tamper_detected, _} = CMEK.decrypt_payload(envelope, bad)
      end
    end
  end

  # ------------------------------------------------------------------
  # (4) WorkloadWatcher rotation scheduling
  # ------------------------------------------------------------------

  describe "WorkloadWatcher schedule_rotation" do
    setup do
      path =
        Path.join(System.tmp_dir!(), "e20-#{System.unique_integer([:positive])}.sock")

      File.rm(path)

      {:ok, listen} =
        :gen_tcp.listen(0, ifaddr: {:local, to_charlist(path)}, mode: :binary, active: false)

      ca = __MODULE__.Certs.root_ca()
      svid = __MODULE__.Certs.svid(ca, "spiffe://td.test/workload/a", 3600)

      update =
        len_field(1, len_field(1, "spiffe://td.test/workload/a") <> len_field(2, svid)) <>
          len_field(3, ca.cert)

      frame = <<0::8, byte_size(update)::32, update::binary>>
      agent = spawn_link(fn -> accept_loop(listen, frame) end)

      on_exit(fn ->
        Process.unlink(agent)
        Process.exit(agent, :kill)
        :gen_tcp.close(listen)
        File.rm(path)
      end)

      {:ok, path: path}
    end

    test "cert far from rotation: timer is armed in milliseconds (>= 1000, ~expiry-lead)", %{
      path: path
    } do
      watcher =
        start_supervised!(
          {WorkloadWatcher,
           name: unique_name(),
           socket_path: path,
           rotation_lead_ms: 60_000,
           reconnect_backoff_ms: 60_000}
        )

      assert {:ok, _} = poll(fn -> ok_or_nil(WorkloadWatcher.trust_bundle(watcher)) end)
      ref = poll(fn -> timer_ref(watcher) end)

      remaining = Process.read_timer(ref)
      assert is_integer(remaining)
      assert remaining >= 1_000
      # rotation_due_at = min(expiry - lead, now + lead): the re-check horizon is
      # one lead (60s) => ~60_000 ms; seconds-as-ms would be ~60
      assert remaining > 30_000
      assert remaining <= 60_000
      assert WorkloadWatcher.status(watcher) == :watching
    end

    test "rotation due on arrival: bundle is admitted and watcher stays :watching (no livelock)",
         %{
           path: path
         } do
      watcher =
        start_supervised!(
          {WorkloadWatcher,
           name: unique_name(),
           socket_path: path,
           rotation_lead_ms: 7_200_000,
           reconnect_backoff_ms: 600_000}
        )

      # Lead (2h) exceeds the 1h SVID validity, so rotation is due at once. A
      # freshly admitted bundle must not force-rotate away its own push: the
      # bundle is admitted and the watcher keeps its stream (:watching) rather
      # than dropping into the 600s reconnect backoff (:degraded).
      assert {:ok, _} = poll(fn -> ok_or_nil(WorkloadWatcher.trust_bundle(watcher)) end)
      assert WorkloadWatcher.status(watcher) == :watching

      # Hold the observation across a bounded window: the status must never
      # leave :watching (a livelock would show :degraded). Poll until the
      # deadline, failing immediately on any other status.
      deadline = System.monotonic_time(:millisecond) + 500

      stable? =
        Stream.repeatedly(fn ->
          status = WorkloadWatcher.status(watcher)
          # SLEEP-CLASS: POLL-STEP (audited AshA2A.TestSupport.Eventually.pause)
          AshA2A.TestSupport.Eventually.pause(20)
          status
        end)
        |> Enum.reduce_while(true, fn status, _ ->
          cond do
            status != :watching -> {:halt, false}
            System.monotonic_time(:millisecond) > deadline -> {:halt, true}
            true -> {:cont, true}
          end
        end)

      assert stable?
      assert {:ok, _} = WorkloadWatcher.trust_bundle(watcher)
    end
  end

  # ------------------------------------------------------------------
  # helpers
  # ------------------------------------------------------------------

  defp unique_name, do: :"e20_watcher_#{System.unique_integer([:positive])}"

  defp ok_or_nil({:ok, _} = ok), do: ok
  defp ok_or_nil(_), do: nil

  defp timer_ref(watcher) do
    case :sys.get_state(watcher) do
      %{rotation_ref: ref} when is_reference(ref) -> ref
      _ -> nil
    end
  end

  defp poll(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_poll(fun, deadline)
  end

  defp do_poll(fun, deadline) do
    case fun.() do
      nil ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("condition not met within deadline")
        else
          # SLEEP-CLASS: POLL-STEP (audited AshA2A.TestSupport.Eventually.pause)
          AshA2A.TestSupport.Eventually.pause(20)
          do_poll(fun, deadline)
        end

      value ->
        value
    end
  end

  defp accept_loop(listen, frame) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        :gen_tcp.send(socket, frame)
        # keep the socket owned (open) by this process; accept the next
        # (reconnect) connection too
        accept_loop(listen, frame)

      {:error, _} ->
        :ok
    end
  end

  defp len_field(field, value) do
    tag = field <<< 3 ||| 2
    <<tag::8, varint(byte_size(value))::binary, value::binary>>
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, rem(n, 128)::7, varint(div(n, 128))::binary>>

  defmodule Certs do
    @moduledoc false
    # Real X.509 via :public_key, exact-second validity.

    def root_ca do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      now = System.system_time(:second)

      tbs =
        tbs(1, "E20 Root", "E20 Root", now - 60, now + 3600, spki(key), [
          {:Extension, {2, 5, 29, 19}, true, {:BasicConstraints, true, :asn1_NOVALUE}}
        ])

      %{cert: :public_key.pkix_sign(tbs, key), key: key}
    end

    def svid(ca, spiffe_id, ttl) do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      now = System.system_time(:second)

      tbs =
        tbs(:rand.uniform(2 ** 31), "Workload", "E20 Root", now - 60, now + ttl, spki(key), [
          {:Extension, {2, 5, 29, 17}, false,
           [{:uniformResourceIdentifier, String.to_charlist(spiffe_id)}]}
        ])

      :public_key.pkix_sign(tbs, ca.key)
    end

    defp tbs(serial, subject, issuer, nb, na, spki, exts) do
      {:OTPTBSCertificate, :v3, serial,
       {:SignatureAlgorithm, {1, 2, 840, 113_549, 1, 1, 11}, :asn1_NOVALUE}, name(issuer),
       {:Validity, {:utcTime, utc(nb)}, {:utcTime, utc(na)}}, name(subject), spki, :asn1_NOVALUE,
       :asn1_NOVALUE, exts}
    end

    defp utc(secs) do
      %{year: y, month: mo, day: d, hour: h, minute: mi, second: s} =
        DateTime.from_unix!(secs, :second)

      "~2..0B~2..0B~2..0B~2..0B~2..0B~2..0BZ"
      |> :io_lib.format([rem(y, 100), mo, d, h, mi, s])
      |> IO.iodata_to_binary()
    end

    defp name(cn),
      do: {:rdnSequence, [[{:AttributeTypeAndValue, {2, 5, 4, 3}, {:printableString, cn}}]]}

    defp spki({:RSAPrivateKey, _v, n, e, _d, _p, _q, _dp, _dq, _qi, _other}) do
      {:OTPSubjectPublicKeyInfo,
       {:PublicKeyAlgorithm, {1, 2, 840, 113_549, 1, 1, 1}, :asn1_NOVALUE}, {:RSAPublicKey, n, e}}
    end
  end
end
