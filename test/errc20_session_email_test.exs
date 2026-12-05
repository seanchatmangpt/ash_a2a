defmodule AshA2A.Errc20SessionEmailTest do
  use ExUnit.Case, async: false

  alias AshA2A.Email.Sender
  alias AshA2A.Email.Sender.{SMTP, Spool}
  alias AshA2A.Session.{Hibernate, Statem}

  @base %{to: "a@example.com", from: "b@example.com", subject: "hi", body: "body"}

  test "Statem.stop/1 on a Hibernate session terminates it cleanly" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Hibernate.start_link("conn-errc20-stop", 60_000)
    ref = Process.monitor(pid)

    assert :ok = Statem.stop(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 3_000
    refute Process.alive?(pid)
  end

  describe "CR/LF header injection through direct deliver/2" do
    setup do
      dir = Path.join(System.tmp_dir!(), "errc20_spool_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    for key <- [:from, :to, :subject], bad <- ["x\r\nBcc: evil@example.com", "x\ny", "x\rz"] do
      test "Spool rejects #{inspect(bad)} in #{key}; spool dir stays empty", %{dir: dir} do
        msg = Map.put(@base, unquote(key), unquote(bad))
        expected = {:error, {:invalid_message, unquote(key)}}

        assert Spool.deliver(msg, spool_dir: dir) == expected
        assert Sender.deliver(Spool, msg, spool_dir: dir) == expected
        assert File.ls!(dir) == []
      end

      test "SMTP rejects #{inspect(bad)} in #{key} with the validation error" do
        msg = Map.put(@base, unquote(key), unquote(bad))
        assert SMTP.deliver(msg, []) == {:error, {:invalid_message, unquote(key)}}
      end
    end

    test "valid message is still spooled", %{dir: dir} do
      assert {:ok, %{path: path}} = Spool.deliver(@base, spool_dir: dir)
      assert File.ls!(dir) == [Path.basename(path)]
    end
  end
end
