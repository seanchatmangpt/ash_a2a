defmodule AshA2A.Courts.Fixtures.C03.Converse do
  @moduledoc false

  use Ash.Resource,
    domain: AshA2A.Courts.Fixtures.C03.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshA2A]

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end

  actions do
    defaults([:read])

    action :converse, :map do
      argument(:say, :string, allow_nil?: false)

      run(fn input, _context ->
        {:ok, %{say: input.arguments.say}}
      end)
    end
  end

  a2a do
    skill(:converse, :converse, consequence: :observe)
  end
end

defmodule AshA2A.Courts.Fixtures.C03.Domain do
  @moduledoc false

  use Ash.Domain, extensions: [AshA2A], validate_config_inclusion?: false

  resources do
    resource(AshA2A.Courts.Fixtures.C03.Converse)
  end
end

defmodule AshA2A.Courts.Fixtures.C03.Agent do
  @moduledoc false

  use AshA2A.Agent,
    resource_or_domain: AshA2A.Courts.Fixtures.C03.Converse,
    name: "langsec_wire_quarantine_agent",
    execution: [mode: :inline]
end
