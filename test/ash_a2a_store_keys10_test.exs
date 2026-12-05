# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.StoreKeys10Test do
  @moduledoc """
  Court: durable stores resolve their HMAC key once at open. An env change
  between operations never alters an open handle; reopening under a new key
  refuses records written under the old one.
  """
  use ExUnit.Case, async: false

  alias AshA2A.ConsequenceKernel.EffectClaimStore.DurableFile
  alias AshA2A.ConsequenceKernel.PreparedEffectStore.Journal

  @key_a String.duplicate("a", 32)
  @key_b String.duplicate("b", 32)
  @env_keys [:claim_store_key, :receipt_outbox_key, :receipt_binding_key, :prepared_journal_dir]

  setup do
    prev = for k <- @env_keys, do: {k, Application.get_env(:ash_a2a, k)}

    on_exit(fn ->
      for {k, v} <- prev do
        if v == nil,
          do: Application.delete_env(:ash_a2a, k),
          else: Application.put_env(:ash_a2a, k, v)
      end
    end)

    :ok
  end

  defp dir(tag) do
    d =
      Path.join([
        Mix.Project.build_path(),
        "durable_courts",
        "keys10_#{tag}_#{System.unique_integer([:positive])}"
      ])

    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf!(d) end)
    d
  end

  test "DurableFile: open handle keeps key A after env changes to B" do
    d = dir("claims")
    Application.put_env(:ash_a2a, :claim_store_key, @key_a)
    assert {:ok, h} = DurableFile.open(d)
    assert :ok = DurableFile.claim("dg1", 1, h)

    Application.put_env(:ash_a2a, :claim_store_key, @key_b)

    assert {:ok, %{state: :claimed}} = DurableFile.fetch("dg1", h)
    assert :ok = DurableFile.complete("dg1", :done, h)
    assert {:error, :already_claimed} = DurableFile.claim("dg1", 1, h)
    assert {:ok, %{state: :complete, result: :done}} = DurableFile.fetch("dg1", h)
  end

  test "DurableFile: reopening under key B refuses records written under A" do
    d = dir("claims_reopen")
    Application.put_env(:ash_a2a, :claim_store_key, @key_a)
    {:ok, h} = DurableFile.open(d)
    assert :ok = DurableFile.claim("dg1", 1, h)

    Application.put_env(:ash_a2a, :claim_store_key, @key_b)
    assert {:ok, h2} = DurableFile.open(d)
    assert {:error, :claim_record_corrupt} = DurableFile.fetch("dg1", h2)
    assert {:error, :claim_record_corrupt} = DurableFile.claim("dg2", 1, h2)

    assert {:ok, %{state: :claimed}} = DurableFile.fetch("dg1", h)
  end

  test "DurableFile: open validates the key and the directory" do
    d = dir("claims_invalid")
    Application.delete_env(:ash_a2a, :claim_store_key)
    Application.delete_env(:ash_a2a, :receipt_outbox_key)
    Application.delete_env(:ash_a2a, :receipt_binding_key)
    assert {:error, :claim_key_missing} = DurableFile.open(d)
    assert {:error, :claim_key_unavailable} = DurableFile.open(d, key: "short")
    assert {:ok, _} = DurableFile.open(d, key: @key_a)
    assert {:error, :claim_store_dir_not_durable} = DurableFile.open(nil, key: @key_a)
  end

  test "Journal: from_config handle keeps key A after env changes to B" do
    d = dir("journal")
    Application.put_env(:ash_a2a, :prepared_journal_dir, d)
    Application.put_env(:ash_a2a, :receipt_outbox_key, @key_a)
    assert {:ok, h} = Journal.from_config()
    assert :ok = Journal.put(h, rec("d1"))

    Application.put_env(:ash_a2a, :receipt_outbox_key, @key_b)

    assert {:ok, %{digest: "d1"}} = Journal.fetch(h, "d1")
    assert :ok = Journal.put(h, rec("d2"))
    assert {:ok, 2} = Journal.head(h)
    assert {:ok, [1, 2]} = Journal.sequence(h)
  end

  test "Journal: reopening under key B refuses a log written under A" do
    d = dir("journal_reopen")
    Application.put_env(:ash_a2a, :prepared_journal_dir, d)
    Application.put_env(:ash_a2a, :receipt_outbox_key, @key_a)
    {:ok, h} = Journal.from_config()
    assert :ok = Journal.put(h, rec("d1"))

    Application.put_env(:ash_a2a, :receipt_outbox_key, @key_b)
    assert {:ok, h2} = Journal.from_config()
    assert {:error, :prepared_authentication_failed} = Journal.fetch(h2, "d1")
    assert {:error, :prepared_authentication_failed} = Journal.put(h2, rec("d2"))

    assert {:ok, %{digest: "d1"}} = Journal.fetch(h, "d1")
  end

  defp rec(digest), do: %{digest: digest, bytes: "bytes-" <> digest, tag: "t", state: :prepared}
end
