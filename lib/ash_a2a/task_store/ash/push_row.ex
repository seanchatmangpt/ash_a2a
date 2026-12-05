defmodule AshA2A.TaskStore.Ash.PushRow do
  @moduledoc "One persisted push notification config, keyed by namespace/task_id/config_id."
  use Ash.Resource,
    domain: AshA2A.TaskStore.Ash.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  # Only the `AshA2A.TaskStore.Ash.InternalActor` struct may touch rows.
  policies do
    policy always() do
      authorize_if(AshA2A.TaskStore.Ash.InternalActor.Check)
      authorize_if(AshA2A.TaskStore.Ash.OwnerCheck)
    end
  end

  attributes do
    attribute(:namespace, :string, primary_key?: true, allow_nil?: false, public?: true)
    attribute(:task_id, :string, primary_key?: true, allow_nil?: false, public?: true)
    attribute(:config_id, :string, primary_key?: true, allow_nil?: false, public?: true)
    attribute(:payload, :term, public?: true)
    # Owner key of the parent task (same encoding as `TaskRow.owner`); nil = anonymous.
    attribute(:owner, :string, public?: true)
    # Optimistic-concurrency version: action-owned, never accepted from callers.
    attribute(:version, :integer,
      allow_nil?: false,
      default: 1,
      public?: true,
      constraints: [min: 1]
    )
  end

  actions do
    defaults([:destroy])

    read :read do
      primary?(true)
      pagination(keyset?: true, required?: false, max_page_size: 100)
    end

    create :create do
      primary?(true)
      accept([:namespace, :task_id, :config_id, :payload, :owner])
      change(set_attribute(:version, 1))
      change(AshA2A.TaskStore.Ash.OwnerGuard)
    end

    update :update do
      primary?(true)
      require_atomic?(true)
      accept([:payload])
      # Bumped atomically; the caller adds a `version == current` filter.
      change(AshA2A.TaskStore.Ash.OwnerGuard)
      change(atomic_update(:version, expr(version + 1)))
    end
  end
end
