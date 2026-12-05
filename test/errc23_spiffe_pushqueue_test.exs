# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc23SpiffePushQueueTest do
  @moduledoc """
  ERRC-23 courts (real collaborators, final-state assertions):

    (a) a Workload API update whose SPIFFE ID field differs from the leaf cert
        URI SAN is refused and the last-known-good bundle is retained; a
        matching update is admitted;
    (b) `TrustBundle.digest/1` differs for different DER groupings of the same
        concatenated bytes;
    (c) `PushQueue.pending/1` equals the count of enqueued-not-completed jobs
        across mixed enqueue/complete/drop sequences; the per-key cap answers
        `:dropped` before the global `{:error, :queue_full}`.
  """

  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureLog

  alias AshA2A.A2ATransport.PushQueue
  alias AshA2A.SPIFFE.TrustBundle
  alias AshA2A.SPIFFE.WorkloadWatcher

  # ------------------------------------------------------------------
  # (a) SPIFFE ID field vs leaf URI SAN
  # ------------------------------------------------------------------

  describe "WorkloadWatcher SPIFFE ID / SAN binding" do
    setup do
      path = Path.join(System.tmp_dir!(), "e23-#{System.unique_integer([:positive])}.sock")
      File.rm(path)

      {:ok, listen} =
        :gen_tcp.listen(0, ifaddr: {:local, to_charlist(path)}, mode: :binary, active: false)

      ca = __MODULE__.Certs.root_ca()
      ca2 = __MODULE__.Certs.root_ca()
      id = "spiffe://td.test/workload/a"
      good_svid = __MODULE__.Certs.svid(ca, id, 3600)

      agent = spawn_link(fn -> agent(listen, frame(id, good_svid, ca.cert)) end)

      on_exit(fn ->
        Process.unlink(agent)
        Process.exit(agent, :kill)
        :gen_tcp.close(listen)
        File.rm(path)
      end)

      watcher =
        start_supervised!(
          {WorkloadWatcher,
           name: :"e23_watcher_#{System.unique_integer([:positive])}",
           socket_path: path,
           rotation_lead_ms: 60_000,
           reconnect_backoff_ms: 60_000}
        )

      assert {:ok, %TrustBundle{}} =
               poll(fn -> ok_or_nil(WorkloadWatcher.trust_bundle(watcher)) end)

      {:ok, agent: agent, watcher: watcher, ca: ca, ca2: ca2, id: id, good_svid: good_svid}
    end

    test "mismatched ID field is refused, last-known-good retained; matching update passes",
         %{agent: agent, watcher: watcher, ca: ca, ca2: ca2, id: id, good_svid: good_svid} do
      lkg_digest = TrustBundle.digest([ca.cert])
      assert {:ok, ^lkg_digest} = WorkloadWatcher.bundle_digest(watcher)

      # ID field claims .../evil while the leaf cert SAN is .../a, delivered with a
      # different root (admission would change the digest to ca2's).
      cert_for_a = __MODULE__.Certs.svid(ca2, id, 3600)
      mismatched = frame("spiffe://td.test/workload/evil", cert_for_a, ca2.cert)

      # matching sentinel on the original root, a distinct leaf
      sentinel_cert = __MODULE__.Certs.svid(ca, id, 3000)
      sentinel = frame(id, sentinel_cert, ca.cert)

      log =
        capture_log(fn ->
          send(agent, {:push, mismatched})
          send(agent, {:push, sentinel})

          # frames are processed in stream order: once the sentinel is the current
          # SVID, the mismatched frame has already been decided.
          poll(fn ->
            case WorkloadWatcher.current_svid(watcher) do
              {:ok, %{cert: ^sentinel_cert}} -> true
              _ -> nil
            end
          end)
        end)

      assert log =~ "refused delivery"

      refute log =~
               "trust bundle rotated (digest #{Base.encode16(TrustBundle.digest([ca2.cert]), case: :lower)}"

      # final state: the ca2 bundle was never admitted; the matching sentinel was
      assert {:ok, ^lkg_digest} = WorkloadWatcher.bundle_digest(watcher)
      assert {:ok, %{cert: ^sentinel_cert}} = WorkloadWatcher.current_svid(watcher)
      refute sentinel_cert == good_svid
    end
  end

  # ------------------------------------------------------------------
  # (b) digest grouping
  # ------------------------------------------------------------------

  describe "TrustBundle.digest/1" do
    test "different DER groupings of the same concatenated bytes digest differently" do
      groupings = [["abcdef"], ["abc", "def"], ["a", "bcdef"], ["abcde", "f"], ["ab", "cd", "ef"]]

      for g <- groupings, do: assert(Enum.join(g) == "abcdef")

      digests = Enum.map(groupings, &TrustBundle.digest/1)
      assert length(Enum.uniq(digests)) == length(groupings)
    end

    test "same grouping digests identically; order matters" do
      assert TrustBundle.digest(["abc", "def"]) == TrustBundle.digest(["abc", "def"])
      refute TrustBundle.digest(["abc", "def"]) == TrustBundle.digest(["def", "abc"])
    end
  end

  # ------------------------------------------------------------------
  # (c) PushQueue pending accounting
  # ------------------------------------------------------------------

  describe "PushQueue.pending/1" do
    test "equals enqueued-not-completed across mixed enqueue/complete/drop" do
      start = fn
        :bad -> :error
        _job -> {:ok, make_ref()}
      end

      pq = PushQueue.new()
      assert PushQueue.pending(pq) == 0

      {pq, :ok} = PushQueue.enqueue(pq, :a, :a1, start, 10)
      {pq, :ok} = PushQueue.enqueue(pq, :a, :a2, start, 10)
      {pq, :ok} = PushQueue.enqueue(pq, :a, :a3, start, 10)
      {pq, :ok} = PushQueue.enqueue(pq, :b, :b1, start, 10)
      assert PushQueue.pending(pq) == 4

      # complete a's running job: a2 starts
      pq = PushQueue.down(pq, running_ref(pq, :a), start)
      assert PushQueue.pending(pq) == 3

      # a job whose start fails is dropped on its turn, never counted afterwards
      {pq, :ok} = PushQueue.enqueue(pq, :a, :bad, start, 10)
      assert PushQueue.pending(pq) == 4

      pq = PushQueue.down(pq, running_ref(pq, :a), start)
      assert PushQueue.pending(pq) == 3

      # a3 completes, :bad is started -> :error -> dropped; key a drains
      pq = PushQueue.down(pq, running_ref(pq, :a), start)
      assert PushQueue.pending(pq) == 1
      assert PushQueue.active_keys(pq) == 1

      # an unknown ref changes nothing
      assert PushQueue.pending(PushQueue.down(pq, make_ref(), start)) == 1

      pq = PushQueue.down(pq, running_ref(pq, :b), start)
      assert PushQueue.pending(pq) == 0
      assert PushQueue.active_keys(pq) == 0
    end

    test "a job that fails to start on an idle key is not pending" do
      {pq, :ok} = PushQueue.enqueue(PushQueue.new(), :k, :bad, fn _ -> :error end, 5)
      assert PushQueue.pending(pq) == 0
      assert PushQueue.active_keys(pq) == 0
    end

    test "per-key cap answers :dropped before the global :queue_full" do
      start = fn _ -> {:ok, make_ref()} end

      # cap 1 queued-behind-running per key; global max 2
      {pq, :ok} = PushQueue.enqueue(PushQueue.new(), :a, 1, start, 1, 2)
      {pq, :ok} = PushQueue.enqueue(pq, :a, 2, start, 1, 2)
      assert PushQueue.pending(pq) == 2

      # key a is over its cap AND the global bound is reached: per-key wins
      assert {^pq, :dropped} = PushQueue.enqueue(pq, :a, 3, start, 1, 2)

      # a fresh key is under its own cap but the global bound is reached
      assert {^pq, {:error, :queue_full}} = PushQueue.enqueue(pq, :b, 1, start, 1, 2)

      # rejections never alter the count
      assert PushQueue.pending(pq) == 2
    end
  end

  defp running_ref(pq, key) do
    {ref, ^key} = Enum.find(pq.refs, fn {_ref, k} -> k == key end)
    ref
  end

  # ------------------------------------------------------------------
  # helpers (copied from errc20_security_test.exs)
  # ------------------------------------------------------------------

  defp ok_or_nil({:ok, _} = ok), do: ok
  defp ok_or_nil(_), do: nil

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

  # Real UNIX-socket SPIRE-agent emulation: pushes the initial frame on accept,
  # then relays {:push, frame} messages onto the same stream.
  defp agent(listen, initial) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        :gen_tcp.send(socket, initial)
        relay(socket)

      {:error, _} ->
        :ok
    end
  end

  defp relay(socket) do
    receive do
      {:push, frame} ->
        :gen_tcp.send(socket, frame)
        relay(socket)
    end
  end

  defp frame(spiffe_id, svid_der, bundle_der) do
    update =
      len_field(1, len_field(1, spiffe_id) <> len_field(2, svid_der)) <>
        len_field(3, bundle_der)

    <<0::8, byte_size(update)::32, update::binary>>
  end

  defp len_field(field, value) do
    tag = field <<< 3 ||| 2
    <<tag::8, varint(byte_size(value))::binary, value::binary>>
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, rem(n, 128)::7, varint(div(n, 128))::binary>>

  defmodule Certs do
    @moduledoc false

    def root_ca do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      now = System.system_time(:second)
      cn = "E23 Root #{System.unique_integer([:positive])}"

      tbs =
        tbs(1, cn, cn, now - 60, now + 3600, spki(key), [
          {:Extension, {2, 5, 29, 19}, true, {:BasicConstraints, true, :asn1_NOVALUE}}
        ])

      %{cert: :public_key.pkix_sign(tbs, key), key: key, cn: cn}
    end

    def svid(ca, spiffe_id, ttl) do
      key = :public_key.generate_key({:rsa, 2048, 65_537})
      now = System.system_time(:second)

      tbs =
        tbs(:rand.uniform(2 ** 31), "Workload", ca.cn, now - 60, now + ttl, spki(key), [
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
