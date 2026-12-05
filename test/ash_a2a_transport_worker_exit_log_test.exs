defmodule AshA2A.WorkerExitLog.Note do
  @moduledoc """
  Real ETS fixture resource: `:fast` answers at once (the worker exits right
  after delivering its result), `:slow` blocks on a `receive` gate so it can
  be deterministically canceled while running.
  """

  use Ash.Resource,
    domain: AshA2A.WorkerExitLog.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  actions do
    action :fast, :map do
      run(fn _input, _context -> {:ok, %{done: true}} end)
    end

    action :slow, :map do
      argument(:probe, :string)

      run(fn input, _context ->
        with name when is_binary(name) <- input.arguments[:probe],
             pid when is_pid(pid) <- Process.whereis(String.to_existing_atom(name)) do
          send(pid, {:handler_started, self()})
        end

        receive do
          :release -> :ok
        end

        {:ok, %{done: true}}
      end)
    end
  end

  a2a do
    skill(:fast, :fast, consequence: :observe)
    skill(:slow, :slow, consequence: :observe)
  end
end

defmodule AshA2A.WorkerExitLog.Domain do
  @moduledoc false
  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2A.WorkerExitLog.Note)
  end
end

defmodule AshA2A.WorkerExitLog.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2A.WorkerExitLog.Note,
    name: "worker_exit_log_agent"
end

defmodule AshA2A.Transport.WorkerExitLogTest do
  @moduledoc """
  A send whose handler finishes normally, and a task canceled while its
  handler runs, are normal operation: neither logs an `internal_error`
  `{:worker_exit, _}`. Real agent (`use AshA2A.Agent`, off-mailbox workers),
  real JSON-RPC plug, real logger.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshA2A.Protocol.{JSON, Message, Part}

  setup do
    name = :"worker_exit_log_#{System.unique_integer([:positive])}"
    {:ok, pid} = AshA2A.WorkerExitLog.Agent.start_link(name: name)

    on_exit(fn ->
      try do
        AshA2A.TestSupport.SafeStop.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    %{
      agent_name: name,
      plug_opts:
        AshA2A.Protocol.Plug.init(
          agent: name,
          base_url: "http://localhost:4104/a2a",
          authorize_task: :allow_all
        )
    }
  end

  defp rpc(plug_opts, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => System.unique_integer([:positive]),
        "method" => method,
        "params" => params
      })

    conn =
      :post
      |> Plug.Test.conn("/", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header("a2a-version", "1.0")
      |> authenticate()
      |> AshA2A.Protocol.Plug.call(plug_opts)

    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  # Explicit transport authentication (`allow_anonymous` is false suite-wide): a
  # real Bearer credential verified by a real AshA2A.Protocol.Plug.Auth pass.
  defp authenticate(conn) do
    opts =
      AshA2A.Protocol.Plug.Auth.init(
        schemes: %{"bearer_auth" => %AshA2A.Protocol.SecurityScheme.HTTPAuth{scheme: "bearer"}},
        verify: fn
          "bearer_auth", "w06-valid-token", _conn -> {:ok, %{id: "w06-user"}}
          _scheme, _credential, _conn -> {:error, "invalid token"}
        end
      )

    conn
    |> Plug.Conn.put_req_header("authorization", "Bearer w06-valid-token")
    |> AshA2A.Protocol.Plug.Auth.call(opts)
  end

  # Observable quiescence: the agent's linked Task.Supervisor (held in the agent
  # process dictionary) has no live worker or watcher child left, so every
  # worker_exit report that was going to be logged has been emitted. Then the
  # logger is flushed. Deadline-bounded; flunks if workers never drain.
  defp await_workers_drained(agent_name) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    do_await_drained(Process.whereis(agent_name), deadline)
    Logger.flush()
  end

  defp do_await_drained(agent, deadline) do
    {:dictionary, dict} = Process.info(agent, :dictionary)

    children =
      for {_k, sup} <- dict, is_pid(sup), Process.alive?(sup), reduce: [] do
        acc ->
          try do
            acc ++ Task.Supervisor.children(sup)
          catch
            :exit, _ -> acc
          end
      end

    case children do
      [] ->
        :ok

      pids ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("agent worker supervisor still has #{length(pids)} live children at the deadline")
        end

        pids
        |> Enum.map(&Process.monitor/1)
        |> await_downs(deadline)

        do_await_drained(agent, deadline)
    end
  end

  defp await_downs([], _deadline), do: :ok

  defp await_downs([ref | rest], deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} ->
        await_downs(rest, deadline)
    after
      remaining ->
        flunk("agent worker supervisor child did not exit before the deadline")
    end
  end

  defp send_params(skill, data \\ %{}, extra \\ %{}) do
    message =
      [Part.Data.new(data)]
      |> Message.new_user()
      |> JSON.encode!()
      |> Map.put("metadata", %{"skill" => skill})

    Map.merge(%{"message" => message}, extra)
  end

  defp task_of(%{"result" => %{"task" => task}}), do: task
  defp task_of(%{"result" => %{"id" => _} = task}), do: task

  test "sends that complete normally log no worker_exit error",
       %{plug_opts: plug_opts, agent_name: agent_name} do
    log =
      capture_log(fn ->
        for _ <- 1..300 do
          task = plug_opts |> rpc("message/send", send_params("fast")) |> task_of()
          assert task["status"]["state"] == "TASK_STATE_COMPLETED"
        end

        # The worker watchers report asynchronously; wait for them to drain.
        await_workers_drained(agent_name)
      end)

    refute log =~ "worker_exit"
    refute log =~ "internal_error"
  end

  test "canceling a task while its handler runs logs no worker_exit error",
       %{plug_opts: plug_opts, agent_name: agent_name} do
    probe = :"worker_exit_probe_#{System.unique_integer([:positive])}"
    Process.register(self(), probe)

    on_exit(fn ->
      if Process.whereis(probe) == self(), do: Process.unregister(probe)
    end)

    log =
      capture_log(fn ->
        task =
          plug_opts
          |> rpc(
            "message/send",
            send_params(
              "slow",
              %{"probe" => Atom.to_string(probe)},
              %{"configuration" => %{"returnImmediately" => true}}
            )
          )
          |> task_of()

        assert_receive {:handler_started, worker}, 2_000
        worker_ref = Process.monitor(worker)

        canceled = plug_opts |> rpc("tasks/cancel", %{"id" => task["id"]}) |> task_of()
        assert canceled["status"]["state"] == "TASK_STATE_CANCELED"
        assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 2_000
        await_workers_drained(agent_name)
      end)

    refute log =~ "worker_exit"
    refute log =~ "internal_error"
  end
end
