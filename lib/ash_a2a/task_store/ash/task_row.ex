defmodule AshA2A.TaskStore.Ash.TaskRow do
  @moduledoc """
  One persisted task. Columns mirror a2a-python's `DatabaseTaskStore` table:
  `task_id`, `owner`, `context_id`, `status_state`, `last_updated`,
  `protocol_version`, `version` (optimistic concurrency) and `payload` (the
  encoded task). `namespace` carries the store `ref` so several logical stores
  can share one table.

  Data layer: `Ash.DataLayer.Ets` (mix.exs lists neither ash_postgres nor
  ash_sqlite). Swapping the data layer keeps the same resource shape.
  """
  use Ash.Resource,
    domain: AshA2A.TaskStore.Ash.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  # Only the `AshA2A.TaskStore.Ash.InternalActor` struct (stamped by
  # `AshA2A.TaskStore.Ash`) may touch rows. Any other actor, or none, is
  # forbidden on every action type; reads of a forbidden actor fail closed.
  policies do
    policy always() do
      authorize_if(AshA2A.TaskStore.Ash.InternalActor.Check)
      authorize_if(AshA2A.TaskStore.Ash.OwnerCheck)
    end
  end

  attributes do
    attribute(:namespace, :string, primary_key?: true, allow_nil?: false, public?: true)

    attribute(:task_id, :string,
      primary_key?: true,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: 1024]
    )

    attribute(:owner, :string, public?: true)
    attribute(:context_id, :string, public?: true)
    attribute(:status_state, :string, public?: true)
    attribute(:last_updated, :utc_datetime_usec, public?: true)
    attribute(:protocol_version, :string, public?: true)

    attribute(:version, :integer,
      allow_nil?: false,
      default: 1,
      public?: true,
      constraints: [min: 1]
    )

    attribute(:payload, :term, public?: true)
  end

  actions do
    defaults([:destroy])

    read :read do
      primary?(true)
      # Keyset pagination, opt-in per call (required? false keeps plain reads).
      pagination(keyset?: true, required?: false, max_page_size: 100)
    end

    create :create do
      primary?(true)

      accept([
        :namespace,
        :task_id,
        :owner,
        :context_id,
        :status_state,
        :last_updated,
        :protocol_version,
        :payload
      ])

      # Version is action-owned: always starts at 1, never caller-seeded.
      change(set_attribute(:version, 1))
      change(AshA2A.TaskStore.Ash.OwnerGuard)
    end

    update :update do
      primary?(true)

      # Atomic update: `Ash.DataLayer.Ets` answers `can?(_, {:atomic, :update})`
      # true (ash 3.38.1), so `version` is bumped in the data layer with
      # `atomic_update` rather than accepted from the caller. The caller adds a
      # `version == current` changeset filter (compare-and-set).
      require_atomic?(true)

      accept([
        :owner,
        :context_id,
        :status_state,
        :last_updated,
        :protocol_version,
        :payload
      ])

      change(AshA2A.TaskStore.Ash.OwnerGuard)
      change(atomic_update(:version, expr(version + 1)))
    end
  end
end
