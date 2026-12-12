# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CommandBus.AdmissionAdapter do
  @moduledoc """
  Behaviour for pluggable `AshA2A.CommandBus` admission.

  Pass `admission: MyAdapter` to `AshA2A.CommandBus.run/4`. The adapter runs
  inside admission, after the built-in authority/consequence check passed and
  before the kill switch and lease gate. Default is no adapter.

  `ctx` is `%{opts: run_opts, consequence: consequence}`. A refusal is
  `{:refuse, code_atom, detail}` and yields the normal refusal path.
  """

  alias AshA2A.Command

  @callback admit(Command.t(), skill :: term(), ctx :: map()) ::
              :ok | {:refuse, atom(), String.t()}
end

defmodule AshA2A.CommandBus.AdmissionAdapter.GraphLaw do
  @moduledoc """
  SHACL admission adapter over `AshA2A.Semantic.Engine.AshGraphLaw`.

  Options read from `ctx.opts`:

    * `:shapes` -- SHACL shapes graph (Turtle string). Absent: adapter admits
      (nothing configured to enforce).
    * `:graphlaw_engine` -- module exposing `available?/0` and
      `validate_shacl/2` (default `AshA2A.Semantic.Engine.AshGraphLaw`).
    * `:shacl_data_fun` -- `(command -> String.t() | map())` building the data
      graph; default projects the command to Turtle.

  Shapes configured but engine unavailable refuses closed with
  `:graphlaw_unavailable`; a non-conforming or unreadable report refuses with
  `:shacl_nonconformant`.
  """

  @behaviour AshA2A.CommandBus.AdmissionAdapter

  @default_engine AshA2A.Semantic.Engine.AshGraphLaw

  @impl true
  def admit(command, _skill, %{opts: opts}) do
    case Keyword.get(opts, :shapes) do
      nil -> :ok
      shapes when is_binary(shapes) -> validate(command, shapes, opts)
      _ -> {:refuse, :graphlaw_unavailable, "shapes must be a binary"}
    end
  end

  defp validate(command, shapes, opts) do
    engine = Keyword.get(opts, :graphlaw_engine, @default_engine)

    if engine_available?(engine) do
      data_fun = Keyword.get(opts, :shacl_data_fun, &command_turtle/1)

      case engine.validate_shacl(data_fun.(command), shapes) do
        {:ok, report} -> conforms(report)
        {:error, _} -> {:refuse, :shacl_nonconformant, "SHACL validation refused"}
      end
    else
      {:refuse, :graphlaw_unavailable, "shapes configured but graphlaw engine unavailable"}
    end
  end

  defp engine_available?(engine) do
    Code.ensure_loaded?(engine) and function_exported?(engine, :available?, 0) and
      engine.available?()
  rescue
    _ -> false
  end

  defp conforms(report) do
    value =
      case report do
        %{conforms: v} -> v
        %{"conforms" => v} -> v
        _ -> :unreadable
      end

    case value do
      true -> :ok
      false -> {:refuse, :shacl_nonconformant, "command graph does not conform to shapes"}
      _ -> {:refuse, :shacl_nonconformant, "SHACL report unreadable"}
    end
  end

  @doc false
  @spec command_turtle(map()) :: String.t()
  def command_turtle(command) do
    id = value(Map.get(command, :command_id))

    """
    <urn:ash_a2a:command:#{id}> a <urn:ash_a2a:Command> ;
      <urn:ash_a2a:capability_id> #{lit(Map.get(command, :capability_id))} ;
      <urn:ash_a2a:principal_id> #{lit(value(Map.get(command, :principal_id)))} .
    """
  end

  defp value(%{value: v}), do: v
  defp value(v), do: v

  defp lit(v) do
    s = v |> to_string() |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    ~s("#{s}")
  end
end
