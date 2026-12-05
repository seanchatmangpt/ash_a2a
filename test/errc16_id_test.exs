defmodule AshA2A.Errc16IdTest do
  use ExUnit.Case, async: false

  alias AshA2A.Protocol.ID

  defmodule FixedGen do
    @behaviour AshA2A.Protocol.Id.Generator
    @impl true
    def generate(kind, ctx), do: "#{kind}-fixed-#{Map.get(ctx, :n, 0)}"
  end

  defmodule BadReturnGen do
    def generate(_kind, _ctx), do: :not_a_binary
  end

  defmodule NoGenerate do
    def other, do: :ok
  end

  setup do
    prior = Application.fetch_env(:ash_a2a, :id_generator)

    on_exit(fn ->
      case prior do
        {:ok, v} -> Application.put_env(:ash_a2a, :id_generator, v)
        :error -> Application.delete_env(:ash_a2a, :id_generator)
      end
    end)

    :ok
  end

  test "default generator: prefix, 12 alphanumerics, distinct values" do
    Application.delete_env(:ash_a2a, :id_generator)
    assert ID.generator() == AshA2A.Protocol.Id.Generator.Default

    ids = for _ <- 1..50, do: ID.generate("tsk")
    assert Enum.all?(ids, &Regex.match?(~r/\Atsk-[0-9A-Za-z]{12}\z/, &1))
    assert length(Enum.uniq(ids)) == 50
  end

  test "configured generator receives kind and ctx" do
    Application.put_env(:ash_a2a, :id_generator, FixedGen)
    assert ID.generator() == FixedGen
    assert ID.generate("msg") == "msg-fixed-0"
    assert ID.generate("msg", %{n: 7}) == "msg-fixed-7"
  end

  test "generator returning a non-binary falls back to the default format" do
    Application.put_env(:ash_a2a, :id_generator, BadReturnGen)
    assert ID.generate("art") =~ ~r/\Aart-[0-9A-Za-z]{12}\z/
  end

  test "invalid settings (module without generate/2, non-atom) fall back to default" do
    Application.put_env(:ash_a2a, :id_generator, NoGenerate)
    assert ID.generator() == AshA2A.Protocol.Id.Generator.Default

    Application.put_env(:ash_a2a, :id_generator, "nope")
    assert ID.generator() == AshA2A.Protocol.Id.Generator.Default
    assert ID.generate("x") =~ ~r/\Ax-[0-9A-Za-z]{12}\z/
  end
end
