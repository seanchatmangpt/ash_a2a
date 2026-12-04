defmodule AshA2A.TaskStore.Ash.OwnerActor do
  @moduledoc """
  Tenant-scoped actor for `TaskRow` / `PushRow`. Rows are visible and mutable
  only when their stored owner equals the encoded `owner` of this actor and,
  when `namespace` is set, the row's namespace equals it.

  Owner rule (`AshA2A.TaskStore.Ash.OwnerCheck.normalize_owner/1`):

    * `nil` and `:anonymous` match rows with no owner (`owner IS NULL`),
      the same rule as `AshA2A.TaskStore.Ash` (the runtime never stamps an
      owner for the anonymous principal);
    * every other term matches its injective encoding.

  `namespace: nil` (default) means ANY namespace; set it to confine the actor
  to a single store `ref`. The internal actor keeps unscoped access.
  """
  defstruct owner: nil, namespace: nil

  @type t :: %__MODULE__{owner: term(), namespace: String.t() | nil}

  @doc "Build an owner-scoped actor (optionally namespace-scoped)."
  @spec new(term(), String.t() | nil) :: t()
  def new(owner, namespace \\ nil), do: %__MODULE__{owner: owner, namespace: namespace}
end

defmodule AshA2A.TaskStore.Ash.OwnerCheck do
  @moduledoc """
  Policy filter check: a `AshA2A.TaskStore.Ash.OwnerActor` sees only rows whose
  stored `owner` equals its encoded owner (and, if the actor carries a
  namespace, whose `namespace` equals it). Any other actor (maps, nil,
  foreign structs) matches no rows. Put it after the internal-actor check.

  `encode_owner/1` is the single source of the owner encoding;
  `AshA2A.TaskStore.Ash` calls it.
  """
  use Ash.Policy.FilterCheck
  require Ash.Expr

  alias AshA2A.TaskStore.Ash.OwnerActor

  @impl true
  def describe(_opts), do: "actor is an OwnerActor and row owner equals the actor's owner"

  @impl true
  def filter(%OwnerActor{owner: actor_owner, namespace: ns}, _context, _opts) do
    owner_expr =
      case normalize_owner(actor_owner) do
        nil -> Ash.Expr.expr(is_nil(owner))
        encoded -> Ash.Expr.expr(owner == ^encoded)
      end

    case ns do
      nil -> owner_expr
      ns -> Ash.Expr.expr(^owner_expr and namespace == ^ns)
    end
  end

  def filter(_actor, _context, _opts), do: false

  @doc """
  Stored-owner value an actor owner maps to: `nil` and `:anonymous` are
  ownerless (`nil`), all else is encoded. This matches the runtime, which
  never stamps an owner for the `:anonymous` principal, and
  `AshA2A.TaskStore.Ash` scoping/stamping.
  """
  @spec normalize_owner(term()) :: binary() | nil
  def normalize_owner(nil), do: nil
  def normalize_owner(:anonymous), do: nil
  def normalize_owner(o), do: encode_owner(o)

  @doc """
  The single injective owner encoding (used by `AshA2A.TaskStore.Ash`).
  Short binaries are stored unchanged; NUL-leading binaries get `"\\0bin:"`;
  other terms are `"\\0term:" <> inspect(term)` with unlimited
  `limit`/`printable_limit`, so long terms cannot collide through truncation.
  """
  @spec encode_owner(term()) :: binary()
  def encode_owner(<<0, _::binary>> = b), do: <<0, "bin:", b::binary>>
  def encode_owner(b) when is_binary(b), do: b

  def encode_owner(other),
    do: <<0, "term:", inspect(other, limit: :infinity, printable_limit: :infinity)::binary>>
end

defmodule AshA2A.TaskStore.Ash.OwnerGuard do
  @moduledoc """
  Create/update change: a non-internal `OwnerActor` may not write an `:owner`
  other than its own encoded owner, nor (on create) a `:namespace` other than
  its own when namespace-scoped. The internal actor and any non-OwnerActor
  (already gated by policy) are unrestricted here.
  """
  use Ash.Resource.Change

  alias AshA2A.TaskStore.Ash.{OwnerActor, OwnerCheck}

  @impl true
  def change(changeset, _opts, context) do
    case context.actor do
      %OwnerActor{owner: owner, namespace: ns} ->
        changeset
        |> guard(:owner, OwnerCheck.normalize_owner(owner), true)
        |> guard(:namespace, ns, ns != nil)

      _ ->
        changeset
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case context.actor do
      %OwnerActor{owner: owner, namespace: ns} ->
        allowed = %{owner: OwnerCheck.normalize_owner(owner), namespace: ns}
        # namespace is part of the primary key: an unscoped OwnerActor must not
        # re-key a row into another namespace atomically either (allowed = nil
        # refuses every literal binary).
        guarded = [:owner, :namespace]

        offending =
          Enum.find(guarded, fn key ->
            case Keyword.fetch(changeset.atomics, key) do
              :error -> false
              {:ok, expr} -> not literal_equal?(expr, Map.fetch!(allowed, key))
            end
          end)

        case offending do
          nil ->
            {:ok, change(changeset, opts, context)}

          attr ->
            {:error,
             Ash.Error.Changes.InvalidAttribute.exception(
               field: attr,
               message: "owner-scoped actor may not atomically set #{attr}"
             )}
        end

      _ ->
        {:ok, change(changeset, opts, context)}
    end
  end

  # An atomic entry is allowed only when statically provable to be the literal
  # allowed value (raw value, possibly wrapped in type casts). Any other
  # expression (refs, calls) is refused.
  defp literal_equal?(%Ash.Query.Function.Type{arguments: [inner | _]}, allowed),
    do: literal_equal?(inner, allowed)

  defp literal_equal?(%Ash.Query.Function.Type{}, _allowed), do: false
  defp literal_equal?(%{__struct__: _}, _allowed), do: false
  defp literal_equal?(value, allowed) when is_binary(value) or is_nil(value), do: value == allowed
  defp literal_equal?(_value, _allowed), do: false

  defp guard(changeset, _attr, _allowed, false), do: changeset

  defp guard(changeset, attr, allowed, true) do
    if Ash.Changeset.changing_attribute?(changeset, attr) or
         (changeset.action_type == :create and attr == :owner) do
      value = Ash.Changeset.get_attribute(changeset, attr)

      if value == allowed do
        changeset
      else
        Ash.Changeset.add_error(changeset,
          field: attr,
          message: "owner-scoped actor may not set #{attr} to another tenant's value"
        )
      end
    else
      changeset
    end
  end
end
