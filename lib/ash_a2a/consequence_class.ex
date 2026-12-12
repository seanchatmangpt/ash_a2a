defmodule AshA2A.ConsequenceClass do
  @moduledoc """
  Consequence classes, unified with `AshA2A.Skill`'s set:
  `:observe | :change | :external_do | :unknown`.

  `:external` is a deprecated alias of `:external_do`, normalised by `normalize/1`.
  """

  @classes [:observe, :change, :external_do, :unknown]

  @type hints :: %{
          read_only: boolean(),
          idempotent: boolean(),
          consequential: boolean(),
          untrusted: boolean()
        }

  def classify(:read), do: {:ok, :observe}
  def classify(x) when x in [:create, :update, :destroy], do: {:ok, :change}
  def classify(x) when x in [:webhook, :network, :file, :process], do: {:ok, :external_do}
  def classify(_), do: {:ok, :unknown}

  @doc "Maps the deprecated `:external` alias onto `:external_do`."
  def normalize(:external), do: :external_do
  def normalize(x), do: x

  def admitted?(x), do: normalize(x) in @classes and normalize(x) != :unknown

  @doc """
  Total MCP-style hints for a skill (or a bare consequence atom).

      iex> AshA2A.ConsequenceClass.hints(:observe).read_only
      true
      iex> AshA2A.ConsequenceClass.hints(:bogus).consequential
      true
  """
  @spec hints(AshA2A.Skill.t() | atom() | term()) :: hints()
  def hints(%AshA2A.Skill{} = skill) do
    class = normalize(skill.consequence)

    untrusted =
      case skill.untrusted_content? do
        nil -> default_untrusted(class)
        value -> value == true
      end

    class |> base_hints() |> Map.merge(%{idempotent: skill.idempotent? == true, untrusted: untrusted})
  end

  def hints(class) do
    class = normalize(class)
    class |> base_hints() |> Map.merge(%{idempotent: false, untrusted: default_untrusted(class)})
  end

  @doc "Derived default for `untrusted_content?`."
  def default_untrusted(:observe), do: true
  def default_untrusted(:external_do), do: true
  def default_untrusted(_), do: false

  defp base_hints(:observe), do: %{read_only: true, consequential: false}
  defp base_hints(:change), do: %{read_only: false, consequential: false}
  defp base_hints(_), do: %{read_only: false, consequential: true}
end
