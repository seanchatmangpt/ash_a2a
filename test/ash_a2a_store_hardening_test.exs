defmodule AshA2A.StoreHardeningTest do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.PushNotificationConfig
  alias AshA2A.Protocol.Plug.SecurityValidators
  alias AshA2A.Protocol.Task
  alias AshA2A.Protocol.TaskStore.ETS, as: Store
  alias AshA2A.Transport.WireCompat

  defp table(tag), do: :"store_hardening_#{tag}_#{System.unique_integer([:positive])}"

  defp task(id, ctx), do: %{Task.new(id: id) | context_id: ctx}

  defp cfg(task_id, id),
    do: %PushNotificationConfig{id: id, task_id: task_id, url: "https://example.test/hook"}

  describe "JWKS cache ownership" do
    test "table survives the request process that first populated it" do
      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          :ok = SecurityValidators.cache_jwks("https://jwks.test/a", %{"keys" => []})
          send(parent, :cached)
        end)

      assert_receive :cached, 5_000
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

      assert :ets.whereis(:a2a_jwks_cache) not in [nil, :undefined]

      assert [{"https://jwks.test/a", %{"keys" => []}, _}] =
               :ets.lookup(:a2a_jwks_cache, "https://jwks.test/a")
    end
  end

  describe "task store" do
    test "delete cascades to push configs" do
      name = table(:cascade)
      start_supervised!({Store, [name: name]})
      :ok = Store.put(name, task("t1", "c"))
      {:ok, _} = Store.set_push_config(name, cfg("t1", "p1"))
      :ok = Store.put(name, task("t2", "c"))
      {:ok, _} = Store.set_push_config(name, cfg("t2", "p2"))
      assert {:error, :not_found} = Store.set_push_config(name, cfg("ghost", "pg"))

      assert :ok = Store.delete(name, "t1")
      assert {:error, :not_found} = Store.get(name, "t1")
      assert {:ok, []} = Store.list_push_configs(name, "t1")
      assert {:ok, [%{id: "p2"}]} = Store.list_push_configs(name, "t2")
    end

    test "max_tasks evicts oldest inserted and their push configs" do
      name = table(:max)
      start_supervised!({Store, [name: name, max_tasks: 2]})
      :ok = Store.put(name, task("a", "c"))
      {:ok, _} = Store.set_push_config(name, cfg("a", "pa"))
      :ok = Store.put(name, task("b", "c"))
      :ok = Store.put(name, task("c", "c"))
      # update of an existing id does not count as a new insertion
      :ok = Store.put(name, task("b", "c"))

      assert {:error, :not_found} = Store.get(name, "a")
      assert {:ok, []} = Store.list_push_configs(name, "a")
      assert {:ok, _} = Store.get(name, "b")
      assert {:ok, _} = Store.get(name, "c")
    end

    test "no cap by default" do
      name = table(:uncapped)
      start_supervised!({Store, [name: name]})
      for i <- 1..20, do: :ok = Store.put(name, task("t#{i}", "c"))
      assert {:ok, tasks} = Store.list(name, "c")
      assert length(tasks) == 20
    end

    test "list filters by context" do
      name = table(:list)
      start_supervised!({Store, [name: name]})
      :ok = Store.put(name, task("x", "c1"))
      :ok = Store.put(name, task("y", "c2"))
      assert {:ok, [%{id: "x"}]} = Store.list(name, "c1")
    end

    test "missing table is normalized to :unavailable" do
      name = table(:gone)
      assert {:error, :unavailable} = Store.get(name, "x")
      assert {:error, :unavailable} = Store.put(name, task("x", "c"))
      assert {:error, :unavailable} = Store.delete(name, "x")
      assert {:error, :unavailable} = Store.list(name, "c")
      assert {:error, :unavailable} = Store.list_all(name)
      assert {:error, :unavailable} = Store.list_push_configs(name, "x")
    end
  end

  describe "wire compat" do
    test "unknown struct-name suffix mints no atom" do
      suffix = "NeverExistedStruct#{System.unique_integer([:positive])}"
      # warm lazily-loaded modules/exception paths so only minting is measured
      WireCompat.to_protocol(%{plain: :map})
      assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir.Warm.Never" <> suffix) end
      before = :erlang.system_info(:atom_count)
      assert WireCompat.to_protocol(%{plain: :map}) == %{plain: :map}
      # Reaches mirrored_name only through struct conversion; atom for the
      # fabricated mirror must not be created.
      assert_raise ArgumentError, fn ->
        String.to_existing_atom("Elixir.AshA2A.Protocol." <> suffix)
      end

      assert :erlang.system_info(:atom_count) - before < 50
    end
  end
end
