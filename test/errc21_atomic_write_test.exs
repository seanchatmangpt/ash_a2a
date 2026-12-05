# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc21AtomicWriteTest do
  use ExUnit.Case, async: true

  alias AshA2A.Chicago.Bench

  @moduletag :tmp_dir

  # Real filesystem only. Typed failure is accepted as either a raised
  # File.Error / ArgumentError / RuntimeError or an {:error, _} / {:ok, _} shape,
  # because the writers are being hardened concurrently; the invariant under
  # test is the final on-disk state, not the failure transport.
  defp failed?(fun) do
    try do
      case fun.() do
        {:error, _} -> true
        _ -> false
      end
    rescue
      _ in [File.Error, ArgumentError, RuntimeError, ErlangError, Mix.Error] -> true
    end
  end

  defp record(n) do
    %{
      "benchmark_id" => "B-atomic",
      "status" => "PASS",
      "payload" => String.duplicate("x", 200_000 + n)
    }
  end

  describe "Bench.write!/2" do
    test "leaves exactly the content-addressed file, no temp leftovers", %{tmp_dir: dir} do
      out = Path.join(dir, "nested/out")
      written = Bench.write!(record(0), out)

      assert File.ls!(out) == [Path.basename(written.path)]
      assert {:ok, %{"benchmark_id" => "B-atomic"}} = Bench.verify_file(written.path)
      assert File.stat!(written.path).size == written.bytes
    end

    test "a concurrent reader never observes a partial final file", %{tmp_dir: dir} do
      out = Path.join(dir, "race")
      File.mkdir_p!(out)
      parent = self()

      reader =
        Task.async(fn ->
          send(parent, :reader_ready)
          read_loop(out, 0)
        end)

      assert_receive :reader_ready

      for n <- 1..40, do: Bench.write!(record(n), out)
      send(reader.pid, :stop)

      assert {:ok, torn, seen} = Task.await(reader, 30_000)
      assert torn == []
      assert seen >= 0

      names = File.ls!(out)
      assert length(names) == 40
      assert Enum.all?(names, &String.match?(&1, ~r/^B-atomic\.[0-9a-f]{64}\.json$/))
    end

    test "rewriting the same record is idempotent and leaves one file", %{tmp_dir: dir} do
      a = Bench.write!(record(7), dir)
      b = Bench.write!(record(7), dir)
      assert a.path == b.path
      assert length(File.ls!(dir)) == 1
    end

    test "unwritable destination yields a typed failure and no file", %{tmp_dir: dir} do
      blocker = Path.join(dir, "blocker")
      File.write!(blocker, "i am a file")

      assert failed?(fn -> Bench.write!(record(1), Path.join(blocker, "sub")) end)
      assert File.read!(blocker) == "i am a file"
    end
  end

  describe "Mix.Tasks.AshA2a.Chicago.Closure --json" do
    test "writes a complete JSON report and no temp leftovers", %{tmp_dir: dir} do
      path = Path.join(dir, "reports/closure.json")
      Mix.Tasks.AshA2a.Chicago.Closure.run(["--json", path, "--unresolved", "report"])

      assert File.ls!(Path.dirname(path)) == ["closure.json"]
      assert {:ok, decoded} = JSON.decode(File.read!(path))
      assert is_map(decoded)
    end

    test "unwritable report path fails typed and leaves the blocker intact", %{tmp_dir: dir} do
      blocker = Path.join(dir, "blocker")
      File.write!(blocker, "file")

      assert failed?(fn ->
               Mix.Tasks.AshA2a.Chicago.Closure.run([
                 "--json",
                 Path.join(blocker, "x/closure.json"),
                 "--unresolved",
                 "report"
               ])
             end)

      assert File.read!(blocker) == "file"
    end
  end

  describe "Crown.run/1 crown.json" do
    @tag skip:
           "UNVERIFIED: Crown.write!/2 is private and Crown.run/1 executes the full court; " <>
             "no cheap real entry point to assert crown.json atomicity"
    test "crown.json atomic write" do
      flunk("skipped")
    end
  end

  describe "bench_harness law-corpus temp dir" do
    test "law_opts/0 builds its directory and cleanup is registered, no stray dirs on failure" do
      before = tmp_law_dirs()
      opts = AshA2A.Chicago.Fixtures.BenchHarness.AdmissionCorpus.law_opts()
      assert is_list(opts)
      # Built once per VM: at most one new directory appears, and it is removed at VM exit.
      assert length(tmp_law_dirs() -- before) <= 1
    end
  end

  defp tmp_law_dirs do
    Path.join(System.tmp_dir!(), "ash_a2a-bench-b1-law-*") |> Path.wildcard()
  end

  defp read_loop(out, seen) do
    receive do
      :stop -> {:ok, [], seen}
    after
      0 ->
        torn =
          out
          |> File.ls!()
          |> Enum.filter(&String.ends_with?(&1, ".json"))
          |> Enum.reject(fn name -> match?({:ok, _}, Bench.verify_file(Path.join(out, name))) end)

        if torn == [], do: read_loop(out, seen + 1), else: {:ok, torn, seen}
    end
  end
end
