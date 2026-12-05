defmodule AshA2A.TaskStore.Ash.Domain do
  @moduledoc "Ash domain holding the resources behind `AshA2A.TaskStore.Ash`."
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshA2A.TaskStore.Ash.TaskRow do
      define(:get_task_row,
        action: :read,
        get_by: [:namespace, :task_id],
        not_found_error?: false
      )

      define(:list_task_rows, action: :read)
      define(:create_task_row, action: :create)
      define(:destroy_task_row, action: :destroy)
    end

    resource AshA2A.TaskStore.Ash.PushRow do
      define(:get_push_row,
        action: :read,
        get_by: [:namespace, :task_id, :config_id],
        not_found_error?: false
      )

      define(:list_push_rows, action: :read)
      define(:create_push_row, action: :create)
      define(:destroy_push_row, action: :destroy)
    end
  end
end
