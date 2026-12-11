defmodule AshA2A.Courts.Fixtures.SparkNotes do
  @moduledoc false
  use Ash.Resource,
    domain: AshA2A.Courts.Fixtures.SparkNotesDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  attributes do
    uuid_primary_key(:id)
    attribute(:body, :string, public?: true)
  end

  actions do
    defaults([:read])

    create :create do
      primary?(true)
      accept([:body])
    end
  end

  a2a do
    skill(:list_notes, :read)
    skill(:add_note, :create)
  end
end

defmodule AshA2A.Courts.Fixtures.SparkNotesDomain do
  @moduledoc false
  use Ash.Domain, extensions: [AshA2A]

  resources do
    resource(AshA2A.Courts.Fixtures.SparkNotes)
  end
end
