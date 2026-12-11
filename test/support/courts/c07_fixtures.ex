# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C07 do
  @moduledoc false
  # Court C07 support: real implementations of the `AshA2A.Authority.Source`
  # and `AshA2A.Authority.GraphPin.Store` behaviours that misbehave in the
  # exact ways the PEP / GraphPin must refuse typed, never raise.
end

defmodule AshA2A.Courts.Fixtures.C07.RaisingSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: raise("c07 source boom")
end

defmodule AshA2A.Courts.Fixtures.C07.ThrowingSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: throw(:c07_nope)
end

defmodule AshA2A.Courts.Fixtures.C07.ExitingSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: exit(:c07_gone)
end

defmodule AshA2A.Courts.Fixtures.C07.ExtraSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: {:ok, %{extra: 1}}
end

defmodule AshA2A.Courts.Fixtures.C07.DenyingSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: {:deny, :why}
end

defmodule AshA2A.Courts.Fixtures.C07.BareDenySource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: :deny
end

defmodule AshA2A.Courts.Fixtures.C07.GarbageSource do
  @moduledoc false
  @behaviour AshA2A.Authority.Source

  @impl true
  def check(_actor, _action, _context, _opts), do: String.duplicate("secret", 100)
end

defmodule AshA2A.Courts.Fixtures.C07.NotASource do
  @moduledoc false

  # Exports check/4 but does not declare the Source behaviour.
  def check(_actor, _action, _context, _opts), do: :ok
end

defmodule AshA2A.Courts.Fixtures.C07.NoRenewBroker do
  @moduledoc false

  # A broker module that implements no optional renew/4 callback.
  def granted?(_subject, _capability_id, _opts), do: false
end

defmodule AshA2A.Courts.Fixtures.C07.RaisingPinStore do
  @moduledoc false
  @behaviour AshA2A.Authority.GraphPin.Store

  @impl true
  def get(_order_id), do: raise("c07 pin store get boom")

  @impl true
  def put(_order_id, _digest), do: raise("c07 pin store put boom")
end

defmodule AshA2A.Courts.Fixtures.C07.BadReturnPinStore do
  @moduledoc false

  def get(_order_id), do: nil
  def put(_order_id, _digest), do: :weird
end

defmodule AshA2A.Courts.Fixtures.C07.ErrorPinStore do
  @moduledoc false
  @behaviour AshA2A.Authority.GraphPin.Store

  @impl true
  def get(_order_id), do: nil

  @impl true
  def put(_order_id, _digest), do: {:error, :disk_full}
end
