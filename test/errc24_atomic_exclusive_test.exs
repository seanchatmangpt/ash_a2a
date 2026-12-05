# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc24AtomicExclusiveTest do
  use ExUnit.Case, async: true

  alias AshA2A.GraphLaw.WasmDriver
  alias AshA2A.Protocol.CardCache
  alias AshA2A.Semantic.RootManifest
  alias AshA2A.Semantic.RootManifest.LawCorpus

  @card %{
    "name" => "atomic-agent",
    "description" => "d",
    "url" => "https://example.com",
    "version" => "1.0.0",
    "skills" => [],
    "supportedInterfaces" => [],
    "capabilities" => %{},
    "defaultInputModes" => ["text/plain"],
    "defaultOutputModes" => ["text/plain"]
  }

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "errc24_#{System.unique_integer([:positive])}_#{:erlang.phash2(make_ref())}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  defp tree(dir) do
    dir |> Path.join("**/*") |> Path.wildcard(match_dot: true) |> Enum.filter(&File.regular?/1)
  end

  test "card cache write leaves no .tmp-* sibling and the entry reads back", %{dir: dir} do
    cache_dir = Path.join(dir, "cache")
    body = Jason.encode!(@card)

    plug = fn conn ->
      conn
      |> Plug.Conn.put_resp_header("etag", "\"v1\"")
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, body)
    end

    now = System.system_time(:millisecond)

    assert {:ok, card, :fresh} =
             CardCache.fetch("https://agent.example.com",
               cache_dir: cache_dir,
               plug: plug,
               now: now
             )

    assert card.name == "atomic-agent"

    files = File.ls!(cache_dir)
    assert [entry] = files
    assert String.ends_with?(entry, ".json")
    refute Enum.any?(files, &String.contains?(&1, ".tmp-"))

    # Entry reads back: a warm fetch is served from disk with no plug at all.
    assert {:ok, again, warm} =
             CardCache.fetch("https://agent.example.com", cache_dir: cache_dir, now: now)

    assert warm in [:cached, :stale]
    assert again.name == "atomic-agent"
  end

  test "RootManifest.write!/2 leaves exactly the target and replaces a pre-existing file", %{
    dir: dir
  } do
    target = Path.join([dir, "manifest", "root.json"])
    File.mkdir_p!(Path.dirname(target))
    File.write!(target, "stale garbage, not json")

    manifest = %RootManifest{}
    assert :ok = RootManifest.write!(manifest, target)

    assert File.read!(target) == RootManifest.to_json(manifest)
    assert Enum.map(tree(Path.join(dir, "manifest")), &Path.basename/1) == ["root.json"]

    # Second write over the now-existing file is also clean.
    assert :ok = RootManifest.write!(manifest, target)
    assert Enum.map(tree(Path.join(dir, "manifest")), &Path.basename/1) == ["root.json"]
  end

  test "LawCorpus.build leaves only content-addressed docs, replacing pre-existing ones", %{
    dir: dir
  } do
    root = Path.join(dir, "corpus")
    bytes = "@prefix ex: <http://example.com/> .\nex:a ex:b ex:c .\n"
    docs = [{"ontology_root", bytes}]

    # Build result (manifest vs typed refusal) depends on engine availability;
    # the files-on-disk law holds either way, so only the disk state is asserted.
    _ = LawCorpus.build(root, docs)

    files = tree(root)
    assert [doc] = Enum.filter(files, &String.ends_with?(&1, ".doc"))
    assert File.read!(doc) == bytes
    refute Enum.any?(files, &String.contains?(&1, ".tmp-"))

    # Corrupt the pinned doc, rebuild: the file is atomically replaced with the true bytes.
    File.write!(doc, "corrupted")
    _ = LawCorpus.build(root, docs)
    assert File.read!(doc) == bytes
    refute Enum.any?(tree(root), &String.contains?(&1, ".tmp-"))
  end

  test "WasmDriver request file creation failure is typed :graphlaw_request_write_failed", %{
    dir: dir
  } do
    if WasmDriver.available?() do
      # The [:exclusive] collision itself is unreachable through the public API
      # (the path embeds System.unique_integer/1, unpredictable to a caller).
      # The same File.write error branch is reachable deterministically with a
      # tmp_dir that does not exist, which yields the identical typed refusal.
      missing = Path.join(dir, "no_such_dir")

      assert {:error, %{code: :graphlaw_request_write_failed, reason: :enoent, path: path}} =
               WasmDriver.call_many([{"graphlaw_version", []}],
                 transport: :node,
                 tmp_dir: missing
               )

      assert String.starts_with?(path, missing)
      refute File.exists?(path)
    else
      IO.puts(
        "[SKIP] errc24 WasmDriver request-write: node, wasm or driver script unavailable " <>
          "(WasmDriver.available?/0 == false)"
      )
    end
  end

  test "SKIP (loud): :graphlaw_job_write_failed [:exclusive] collision is not reachable" do
    IO.puts(
      "[SKIP] errc24 graphlaw_job_write_failed: job path in wasmtime_runtime.ex embeds a " <>
        "unique integer and no public option pre-seeds it; not exercised"
    )

    assert true
  end
end
