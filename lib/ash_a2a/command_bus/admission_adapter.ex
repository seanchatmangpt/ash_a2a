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
  @iriref_forbidden [?<, ?>, ?", ?{, ?}, ?|, ?^, ?`, ?\\, ?%]

  @impl true
  def admit(command, _skill, %{opts: opts}) when is_list(opts) do
    case Keyword.get(opts, :shapes) do
      nil ->
        :ok

      shapes when is_binary(shapes) ->
        if String.valid?(shapes) and String.trim(shapes) != "" do
          validate(command, shapes, opts)
        else
          {:refuse, :graphlaw_unavailable, "shapes must be a non-empty valid UTF-8 binary"}
        end

      _ ->
        {:refuse, :graphlaw_unavailable, "shapes must be a binary"}
    end
  end

  defp validate(command, shapes, opts) do
    engine = Keyword.get(opts, :graphlaw_engine, @default_engine)

    if engine_available?(engine) do
      data_fun = Keyword.get(opts, :shacl_data_fun, &command_turtle/1)

      if is_function(data_fun, 1) do
        case engine.validate_shacl(data_fun.(command), shapes) do
          {:ok, report} ->
            conforms(report)

          {:error, reason} ->
            {:refuse, :graphlaw_unavailable, "SHACL engine error: #{inspect(reason)}"}

          other ->
            {:refuse, :graphlaw_unavailable, "unexpected SHACL engine response: #{inspect(other)}"}
        end
      else
        {:refuse, :graphlaw_unavailable, "shacl_data_fun must be a 1-arity function"}
      end
    else
      {:refuse, :graphlaw_unavailable, "shapes configured but graphlaw engine unavailable"}
    end
  end

  defp engine_available?(engine) when is_atom(engine) do
    try do
      Code.ensure_loaded?(engine) and
        function_exported?(engine, :available?, 0) and
        function_exported?(engine, :validate_shacl, 2) and
        engine.available?() === true
    rescue
      _ -> false
    catch
      :exit, _ -> false
    end
  end

  defp engine_available?(_engine), do: false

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
  def command_turtle(command) when is_map(command) do
    id = command |> Map.get(:command_id) |> value() |> require_non_empty_utf8!(:command_id)
    cap_id = command |> Map.get(:capability_id) |> require_non_empty_utf8!(:capability_id)

    principal_id =
      command |> Map.get(:principal_id) |> value() |> require_non_empty_utf8!(:principal_id)

    """
    <urn:ash_a2a:command:#{escape_iriref(id)}> a <urn:ash_a2a:Command> ;
      <urn:ash_a2a:capability_id> #{lit(cap_id)} ;
      <urn:ash_a2a:principal_id> #{lit(principal_id)} .
    """
  end

  def command_turtle(command) do
    raise ArgumentError, "command must be a map, got: #{inspect(command)}"
  end

  defp value(%{value: v}), do: v
  defp value(v), do: v

  defp require_non_empty_utf8!(val, field) when is_binary(val) and byte_size(val) > 0 do
    if String.valid?(val) do
      val
    else
      raise ArgumentError, "#{field} must be valid UTF-8"
    end
  end

  defp require_non_empty_utf8!(val, field) do
    raise ArgumentError, "#{field} must be a non-empty UTF-8 binary, got: #{inspect(val)}"
  end

  defp escape_iriref(id) do
    URI.encode(id, fn byte ->
      byte > 0x20 and byte < 0x7F and byte not in @iriref_forbidden
    end)
  end

  defp lit(v) when is_binary(v) do
    if not String.valid?(v) do
      raise ArgumentError, "literal value must be valid UTF-8"
    end

    escaped =
      for <<cp::utf8 <- v>>, into: "" do
        case cp do
          ?\\ -> "\\\\"
          ?" -> "\\\""
          ?\n -> "\\n"
          ?\r -> "\\r"
          ?\t -> "\\t"
          c when c >= 0x00 and c <= 0x1F -> "\\u" <> hex4(c)
          c -> <<c::utf8>>
        end
      end

    ~s("#{escaped}")
  end

  defp hex4(c) do
    c |> Integer.to_string(16) |> String.pad_leading(4, "0")
  end
end
