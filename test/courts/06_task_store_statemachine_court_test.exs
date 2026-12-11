defmodule AshA2A.Courts.TaskStoreStateMachineCourtTest do
  @moduledoc """
  Court C06: one shared task state-machine sequence run against the real ETS
  and real EKV task-store backends. Final state is read back with `get/2`.

  Laws:
    1. submitted -> working -> completed stores each state.
    2. A stale (lower generation) write never replaces a newer row.
    3. A write that changes the state of a terminal task is refused with
       `{:error, _}` and `get/2` returns the byte-identical terminal task.
    4. A non-terminal rewrite is still accepted (the refusal is not blanket).
    5. Stopping the started stores leaks no ETS table.

  The Ash backend needs a data layer and domain bootstrap and is not started
  here.
  """

  use ExUnit.Case, async: false

  alias AshA2A.Protocol.Task

  @terminal_attacks [
    {"tsk-completed", :completed},
    {"tsk-failed", :failed},
    {"tsk-canceled", :canceled}
  ]

  defp task(id, state, generation) do
    %Task{
      id: id,
      context_id: "ctx-c06",
      status: %Task.Status{
        state: state,
        timestamp: DateTime.new!(Date.new!(2026, 10, 1), Time.new!(1, 0, 0)),
        message: nil
      },
      generation: generation,
      metadata: %{"keep" => "me"}
    }
  end

  defp state_of(store, ref, id) do
    {:ok, %Task{status: %Task.Status{state: state}}} = store.get(ref, id)
    state
  end

  defp start_ets do
    name = :"c06_ets_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({AshA2A.Protocol.TaskStore.ETS, [name: name]}, id: {:c06, name})
    )

    {AshA2A.Protocol.TaskStore.ETS, name, {:c06, name}}
  end

  defp start_ekv do
    id = System.unique_integer([:positive])
    name = :"c06_ekv_#{id}"
    dir = Path.join(System.tmp_dir!(), "c06_ekv_#{id}")
    File.rm_rf!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    start_supervised!(
      Supervisor.child_spec(AshA2A.TaskStore.Ekv.child_spec(name: name, data_dir: dir),
        id: {:c06, name}
      )
    )

    {AshA2A.TaskStore.Ekv, name, {:c06, name}}
  end

  # The shared sequence. Asserts only on state read back from the store.
  defp run_sequence(store, ref) do
    # Law 1: legal path, each state stored.
    id = "tsk-path"
    assert :ok = store.put(ref, task(id, :submitted, 1))
    assert :submitted = state_of(store, ref, id)
    assert :ok = store.put(ref, task(id, :working, 2))
    assert :working = state_of(store, ref, id)

    # Law 2: stale lower generation leaves the newer row in place.
    stale = store.put(ref, task(id, :input_required, 1))
    assert stale == :ok or match?({:error, _}, stale)
    assert {:ok, %Task{generation: 2} = kept} = store.get(ref, id)
    assert kept.status.state == :working

    # Law 4: non-terminal rewrite at a newer generation is accepted.
    assert :ok = store.put(ref, task(id, :input_required, 3))
    assert :input_required = state_of(store, ref, id)
    assert :ok = store.put(ref, task(id, :working, 4))
    assert :working = state_of(store, ref, id)

    assert :ok = store.put(ref, task(id, :completed, 5))
    assert :completed = state_of(store, ref, id)

    # Law 3: every terminal state refuses a state-changing write.
    for {tid, terminal} <- @terminal_attacks do
      assert :ok = store.put(ref, task(tid, :submitted, 1))
      assert :ok = store.put(ref, task(tid, :working, 2))
      assert :ok = store.put(ref, task(tid, terminal, 3))

      {:ok, before} = store.get(ref, tid)
      assert before.status.state == terminal

      for generation <- [4, 99] do
        assert {:error, _} = store.put(ref, task(tid, :working, generation))
      end

      {:ok, after_attack} = store.get(ref, tid)
      assert :erlang.term_to_binary(after_attack) == :erlang.term_to_binary(before)
    end

    # The terminal task from the legal path is also immutable.
    {:ok, done} = store.get(ref, id)
    assert {:error, _} = store.put(ref, task(id, :working, 6))
    assert {:ok, same} = store.get(ref, id)
    assert :erlang.term_to_binary(same) == :erlang.term_to_binary(done)
  end

  for backend <- [:ets, :ekv] do
    test "RED WITNESS: terminal refusal in state machine sequence over the real #{backend} backend and no ETS table leak" do
      before_tables = length(:ets.all())

      {store, ref, child_id} =
        case unquote(backend) do
          :ets -> start_ets()
          :ekv -> start_ekv()
        end

      run_sequence(store, ref)

      :ok = stop_supervised(child_id)
      assert length(:ets.all()) - before_tables == 0
    end
  end
end
