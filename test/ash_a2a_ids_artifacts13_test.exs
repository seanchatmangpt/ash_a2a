defmodule AshA2AIdsArtifacts13Test do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.{ClientArtifacts, ID}

  @alphabet Enum.concat([?0..?9, ?a..?z, ?A..?Z])

  defmodule BadGen do
    @behaviour AshA2A.Protocol.Id.Generator
    @impl true
    def generate(_kind, _ctx), do: :not_a_binary
  end

  defp put_env(key, value) do
    old = Application.fetch_env(:ash_a2a, key)
    Application.put_env(:ash_a2a, key, value)

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:ash_a2a, key, v)
        :error -> Application.delete_env(:ash_a2a, key)
      end
    end)
  end

  test "ids are unique, 16 bytes, in alphabet" do
    ids = for _ <- 1..10_000, do: ID.generate("tsk")
    assert length(Enum.uniq(ids)) == 10_000

    for "tsk-" <> suffix = id <- ids do
      assert byte_size(id) == 16
      assert suffix |> :binary.bin_to_list() |> Enum.all?(&(&1 in @alphabet))
    end
  end

  test "custom generator returning a non-binary falls back to default" do
    put_env(:id_generator, BadGen)
    assert "tsk-" <> suffix = ID.generate("tsk")
    assert byte_size(suffix) == 12
  end

  test "lastChunk must be boolean or nil" do
    update = %{"artifact" => %{}, "lastChunk" => "false"}
    assert {:error, :invalid_artifact_update} = ClientArtifacts.decode_updates([update])
  end

  test "update count above the cap is refused" do
    put_env(:max_artifact_updates, 3)

    assert {:error, :too_many_artifact_updates} =
             ClientArtifacts.decode_updates(List.duplicate(%{}, 4))

    assert {:error, :invalid_artifact_update} =
             ClientArtifacts.decode_updates(List.duplicate(%{}, 3))
  end

  test "invalid long_poll_timeout_ms falls back to 30_000" do
    put_env(:long_poll_timeout_ms, -5)
    assert ClientArtifacts.long_poll_timeout_ms() == 30_000
    put_env(:long_poll_timeout_ms, "x")
    assert ClientArtifacts.long_poll_timeout_ms() == 30_000
  end
end
