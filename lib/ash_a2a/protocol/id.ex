defmodule AshA2A.Protocol.Id.Generator do
  @moduledoc """
  Behaviour for pluggable protocol id generation.

  Configure with `config :ash_a2a, :id_generator, MyGenerator`. `kind` is the
  prefix string used by call sites (`"tsk"`, `"msg"`, `"art"`, ...); `ctx` is a
  map of caller context (empty when the call site supplies none).
  """

  @callback generate(kind :: String.t(), ctx :: map()) :: String.t()
end

defmodule AshA2A.Protocol.Id.Generator.Default do
  @moduledoc """
  Default generator: `"<kind>-<12 random alphanumerics>"`.
  """

  @behaviour AshA2A.Protocol.Id.Generator

  @alphabet Enum.concat([?0..?9, ?a..?z, ?A..?Z])
  @length 12

  @impl true
  def generate(kind, _ctx) do
    # 32 CSPRNG bits per character: modulo bias over 62 symbols is ~2^-27.
    size = length(@alphabet)

    suffix =
      for <<n::32 <- :crypto.strong_rand_bytes(@length * 4)>>, into: "" do
        <<Enum.at(@alphabet, rem(n, size))>>
      end

    "#{kind}-#{suffix}"
  end
end

defmodule AshA2A.Protocol.ID do
  @moduledoc """
  Prefixed protocol id generation (`"tsk-..."`, `"msg-..."`, `"art-..."`).

  Delegates to the module configured by `config :ash_a2a, :id_generator`, which
  must be an atom module exporting `generate/2`. An invalid setting falls back to
  `AshA2A.Protocol.Id.Generator.Default` and logs a warning once per VM.

      iex> id = AshA2A.Protocol.ID.generate("tsk")
      iex> String.starts_with?(id, "tsk-") and byte_size(id) == 16
      true
  """

  require Logger

  @default AshA2A.Protocol.Id.Generator.Default

  @doc """
  Generates a prefixed random ID (e.g., `"tsk-a1B2c3D4e5F6"`) through the
  configured `AshA2A.Protocol.Id.Generator` (`config :ash_a2a, :id_generator`).
  """
  @spec generate(String.t()) :: String.t()
  def generate(prefix), do: generate(prefix, %{})

  @doc """
  Like `generate/1`, passing `ctx` (caller context map) to the generator.

      iex> "msg-" <> suffix = AshA2A.Protocol.ID.generate("msg", %{})
      iex> byte_size(suffix)
      12
  """
  @spec generate(String.t(), map()) :: String.t()
  def generate(prefix, ctx) do
    case generator().generate(prefix, ctx) do
      id when is_binary(id) ->
        id

      other ->
        warn_once({:bad_return, other})
        @default.generate(prefix, ctx)
    end
  end

  @doc """
  The module that generates protocol ids: `config :ash_a2a, :id_generator`,
  or `AshA2A.Protocol.Id.Generator.Default` when unset or invalid.
  """
  @spec generator() :: module()
  def generator do
    case Application.get_env(:ash_a2a, :id_generator) do
      nil ->
        @default

      mod when is_atom(mod) ->
        if Code.ensure_loaded?(mod) and function_exported?(mod, :generate, 2) do
          mod
        else
          warn_once(mod)
          @default
        end

      other ->
        warn_once(other)
        @default
    end
  end

  defp warn_once(bad) do
    key = {__MODULE__, :invalid_generator_warned}

    if :persistent_term.get(key, false) == false do
      :persistent_term.put(key, true)

      Logger.warning(
        "ash_a2a :id_generator #{inspect(bad)} is not a module exporting generate/2; using default"
      )
    end

    :ok
  end
end
