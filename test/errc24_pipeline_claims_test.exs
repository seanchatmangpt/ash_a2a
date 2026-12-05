# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc24PipelineClaimsTest do
  @moduledoc """
  ERRC-24 claims: real stores, final-state assertions.

  * the runtime pipeline surfaces an unknown outcome when the effect ran but the independent
    claim store cannot record the outcome (real store implementation whose completion path fails);
  * `C2.MemoryClaimStore.complete/2` is once-only;
  * `EffectClaimStore.DurableFile` leaves its record on disk and no stray temp files.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Memory, as: PreparedMemory
  alias AshA2A.ConsequenceKernel.EffectClaimStore.Memory, as: ClaimMemory
  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.C2.MemoryClaimStore

  defmodule Auth do
    def revalidate("p", _), do: :ok
    def revalidate(_, _), do: {:error, :authority_revoked}
  end

  defmodule Eff do
    def apply(_), do: {:ok, :done}
  end

  # A real EffectClaimStore implementation backed by the real Memory store, whose only
  # difference is that moving a claim out of `doing` fails (outcome cannot be recorded).
  defmodule OutcomeFailingStore do
    @behaviour AshA2A.ConsequenceKernel.EffectClaimStore
    alias AshA2A.ConsequenceKernel.EffectClaimStore.Memory

    @impl true
    def put(h, c), do: Memory.put(h, c)
    @impl true
    def fetch(h, id), do: Memory.fetch(h, id)
    @impl true
    def fetch_effect(h, id), do: Memory.fetch_effect(h, id)
    @impl true
    def append_receipt(h, id, r), do: Memory.append_receipt(h, id, r)
    @impl true
    def receipts(h, id), do: Memory.receipts(h, id)

    @impl true
    def transition(_h, _id, :doing, _to), do: {:error, :disk_full}
    def transition(h, id, from, to), do: Memory.transition(h, id, from, to)
  end

  defp prepared do
    id = Base.encode16(:crypto.strong_rand_bytes(6))

    %{
      prepared_digest: "sha256:" <> id,
      instance: %{
        request_id: "r-" <> id,
        effect_id: "e-" <> id,
        subject_digest: "sha256:subject-" <> id
      },
      consequence_class: :change
    }
  end

  test "effect ran but claim outcome unrecorded -> {:unknown, ...} :claim_outcome_unrecorded" do
    {:ok, store} = PreparedMemory.start_link()
    {:ok, claims} = ClaimMemory.start_link()
    p = prepared()

    opts = [
      store: PreparedMemory,
      store_handle: store,
      owner: self(),
      authority: Auth,
      principal: "p",
      effector: Eff,
      claim_store: OutcomeFailingStore,
      claim_store_handle: claims,
      claim_key: String.duplicate("k", 32)
    ]

    # begin_do uses transition(:claimed -> :doing) which succeeds; only record_outcome fails.
    # The failing store rejects transitions *from* :doing, so begin_do (from :claimed) passes.
    assert {:unknown, unknown} = ConsequenceKernel.execute(p, opts)
    assert unknown.reason == {:claim_outcome_unrecorded, {:error, :disk_full}}
    assert unknown.effect_id == p.instance.effect_id

    # Final state: claim stuck in :doing (replay-blocking), effect itself persisted as done.
    assert {:ok, %{state: :doing}} = ClaimMemory.fetch_effect(claims, p.instance.effect_id)
    assert {:ok, %{state: :completed}} = PreparedMemory.fetch(store, p.prepared_digest)
  end

  test "C2.MemoryClaimStore.complete/2 twice returns already_complete with the prior result" do
    case MemoryClaimStore.start_link() do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    digest = "errc24-" <> Base.encode16(:crypto.strong_rand_bytes(6))
    assert :ok = MemoryClaimStore.claim(digest, 1)
    assert :ok = MemoryClaimStore.complete(digest, :first)

    assert {:error, {:already_complete, :first}} = MemoryClaimStore.complete(digest, :second)
    # prior result is preserved, a re-claim is still refused
    assert {:error, {:already_complete, :first}} = MemoryClaimStore.complete(digest, :third)
    assert {:error, :already_claimed} = MemoryClaimStore.claim(digest, 1)
  end

  describe "DurableFile" do
    setup do
      # must be outside any tmp root: durable_path?/1 refuses volatile dirs
      dir =
        Path.join([File.cwd!(), "tmp", "errc24_durable_#{System.unique_integer([:positive])}"])

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    test "a write leaves the record on disk and no stray temp files", %{dir: dir} do
      {:ok, h} = DurableFile.open(dir, key: String.duplicate("s", 32))

      assert :ok = DurableFile.claim("digest-1", 1, h)
      assert :ok = DurableFile.complete("digest-1", :result, h)

      assert File.exists?(Path.join(dir, "fence"))
      claim_files = File.ls!(Path.join(dir, "claims"))
      assert length(claim_files) == 1
      assert Enum.all?(claim_files, &File.regular?(Path.join([dir, "claims", &1])))

      all_names =
        (File.ls!(dir) ++ claim_files)
        |> Enum.filter(&String.contains?(&1, ".tmp."))

      assert all_names == []
      refute File.exists?(Path.join(dir, "lock"))

      # survives: a freshly opened handle reads the completed record from disk
      {:ok, h2} = DurableFile.open(dir, key: String.duplicate("s", 32))
      assert {:ok, %{state: :complete, result: :result}} = DurableFile.fetch("digest-1", h2)
    end
  end
end
