# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc30NoRaiseBenchEnvelopeTest do
  # async: false -- one test swaps the process-global TMPDIR env var.
  use ExUnit.Case, async: false

  alias AshA2A.Chicago.Bench
  alias AshA2A.Semantic.Envelope

  @fast [only: ["B1"], iterations: 1, warmup: 0]

  setup do
    base = Path.join(System.tmp_dir!(), "errc30-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf(base) end)
    {:ok, base: base}
  end

  describe "Bench.run/1 typed write failure" do
    test "an out path whose parent is a regular file yields {:write_failed, path, posix}", %{
      base: base
    } do
      blocker = Path.join(base, "not_a_dir")
      File.write!(blocker, "i am a file")
      out = Path.join(blocker, "results")

      assert {:error, {:write_failed, path, posix}} = Bench.run([out: out] ++ @fast)
      assert String.starts_with?(path, out)
      assert posix in [:enotdir, :eexist]
      # caller-supplied :out is never removed; the blocking file is untouched
      assert File.read!(blocker) == "i am a file"
    end

    test "a minted tmp dir is removed when the run errors", %{base: base} do
      original = System.get_env("TMPDIR")
      on_exit(fn -> restore_env("TMPDIR", original) end)
      System.put_env("TMPDIR", base)

      run_id = "minted-fail"
      minted = Path.join(base, run_id)
      # a file where the minted out dir would go forces the write to fail
      File.write!(minted, "squatter")

      assert {:error, {:write_failed, _path, _posix}} =
               Bench.run([run_id: run_id] ++ @fast)

      refute File.exists?(minted)
    end

    test "cleanup: true removes the minted dir after a successful run", %{base: base} do
      original = System.get_env("TMPDIR")
      on_exit(fn -> restore_env("TMPDIR", original) end)
      System.put_env("TMPDIR", base)

      assert {:ok, %{out: out, results: [_ | _]}} =
               Bench.run([run_id: "minted-ok", cleanup: true] ++ @fast)

      assert out == Path.join(base, "minted-ok")
      refute File.exists?(out)
    end

    test "without cleanup the minted dir survives a successful run", %{base: base} do
      original = System.get_env("TMPDIR")
      on_exit(fn -> restore_env("TMPDIR", original) end)
      System.put_env("TMPDIR", base)

      assert {:ok, %{out: out, summary_path: summary}} =
               Bench.run([run_id: "minted-keep"] ++ @fast)

      assert File.exists?(summary)
      assert File.dir?(out)
    end

    test "unknown benchmark ids are a typed error, not a raise" do
      assert {:error, {:unknown_benchmarks, ["B99"]}} = Bench.run(only: ["B99"])
    end
  end

  describe "Envelope non-raising serialization" do
    defp envelope(overrides) do
      struct!(
        %Envelope{
          envelope_id: "urn:uuid:errc30",
          kind: "sa2a:Request",
          standing: :candidate,
          standing_history: []
        },
        overrides
      )
    end

    test "encode_json/1 matches to_json/1 for an encodable envelope" do
      env = envelope(subjects: ["urn:example:s1"])
      assert {:ok, json} = Envelope.encode_json(env)
      assert json == Envelope.to_json(env)
    end

    test "pid subjects yield {:error, :envelope_not_encodable}" do
      assert {:error, :envelope_not_encodable} =
               Envelope.encode_json(envelope(subjects: [self()]))
    end

    test "tuple and pid values nested in provenance are not encodable, not a raise" do
      assert {:error, :envelope_not_encodable} =
               Envelope.encode_json(envelope(provenance: %{"agent" => {:a, self()}}))
    end

    test "history_entry/3 and evidence_digest/1 tolerate tuple and pid keys" do
      pid = self()
      evidence = %{{:a, 1} => "x", pid => "y", "plain" => 2, :atom => 3}

      entry = Envelope.history_entry(:candidate, :received, evidence)
      assert entry.from == :candidate
      assert entry.to == :received
      assert length(entry.evidence_keys) == 4
      assert Enum.all?(entry.evidence_keys, &is_binary/1)
      assert entry.evidence_keys == Enum.sort(entry.evidence_keys)
      assert "plain" in entry.evidence_keys
      assert "atom" in entry.evidence_keys
      assert "sha256:" <> hex = entry.evidence_digest
      assert byte_size(hex) == 64

      assert Envelope.evidence_digest(evidence) == entry.evidence_digest
    end

    test "evidence_digest/1 is order independent for non-string keys" do
      a = %{{:k, 1} => 1, self() => 2}
      b = Map.new(Enum.reverse(Map.to_list(a)))
      assert Envelope.evidence_digest(a) == Envelope.evidence_digest(b)
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
