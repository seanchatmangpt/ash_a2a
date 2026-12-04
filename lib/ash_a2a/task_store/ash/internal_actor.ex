defmodule AshA2A.TaskStore.Ash.InternalActor do
  @moduledoc """
  Store-internal Ash actor. Policies on `TaskRow` and `PushRow` match this
  struct only; a plain map (`%{a2a_task_store: :internal}`) is forbidden, so a
  forged map cannot gain row access.
  """
  defstruct scope: :internal

  @type t :: %__MODULE__{scope: :internal}

  @doc "The internal actor."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  defmodule Check do
    @moduledoc "Policy check: the actor is exactly an `InternalActor` struct."
    use Ash.Policy.SimpleCheck

    @impl true
    def describe(_opts), do: "actor is the AshA2A.TaskStore.Ash.InternalActor struct"

    @impl true
    def match?(%AshA2A.TaskStore.Ash.InternalActor{scope: :internal}, _context, _opts), do: true
    def match?(_actor, _context, _opts), do: false
  end
end
