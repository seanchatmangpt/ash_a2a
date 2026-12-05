# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.ClearingGate do
  @moduledoc """
  Counterparty-receipt clearing gate. Dispatch through
  `AshA2A.Providers.PPlan.dispatch/4` is refused unless the counterparty's
  receipt is present, binding-valid, owned by the expected principal and
  matches the effect this command is about to actuate.

  Order (every refusal happens BEFORE `PPlan.dispatch/4`):

    1. `ReceiptStore.fetch/2` the counterparty receipt (keyed by the
       counterparty's command identity) -- absent: `:counterparty_receipt_missing`.
    2. `AshA2A.Receipt.Binding.check/2` -- any binding refusal:
       `:counterparty_receipt_invalid` (detail carries the binding code).
    3. Field clearing, in order: `:foreign_owner` (receipt `principal_id` vs
       `opts[:owner]`, default the command's principal), `:stage_mismatch`
       (binding head stage vs `opts[:stages]`, default `[:final]`),
       `:idempotency_key_mismatch` (vs `Actuation.identity(command)`),
       `:plan_digest_mismatch` (vs `opts[:plan_digest]`; required, fail
       closed when absent), `:scope_digest_mismatch` (the scope digest of the
       receipt's capability/principal/task vs `lease.scope_digest`).
    4. `claim_actuation/3` for exactly-once: `{:duplicate, receipt}` returns
       `{:ok, :duplicate, receipt}` without dispatching; in-flight/conflict/
       unavailable refuse. A dispatch failure releases the claim.

  Refusals are `{:error, {:refused_clearing, code, detail}}`.

  ## Options

    * `:store` -- receipt store module (default `AshA2A.ReceiptStore.Memory`)
    * `:store_opts` -- keyword passed to every store call (e.g. `name:`)
    * `:owner`, `:stages`, `:plan_digest`, `:binding_key` -- see above
    * `:model`, `:bindings`, `:dispatch_opts` -- passed to `PPlan.dispatch/4`;
      the task id is the command's task id, else its command id.

  `counterparty_receipt_id` is the counterparty command's
  `AshA2A.Identity` (kind `:command`) or its plain value string.
  """

  alias AshA2A.{Actuation, Command, Identity}
  alias AshA2A.Authority.Lease
  alias AshA2A.Providers.PPlan
  alias AshA2A.Receipt.Binding
  alias AshA2A.ReceiptStore

  @type refusal :: {:error, {:refused_clearing, atom(), term()}}

  @codes %{
    counterparty_receipt_missing: :refused_receipt,
    counterparty_receipt_invalid: :refused_receipt,
    foreign_owner: :refused_receipt,
    stage_mismatch: :refused_receipt,
    idempotency_key_mismatch: :refused_receipt,
    plan_digest_mismatch: :refused_receipt,
    scope_digest_mismatch: :refused_receipt,
    actuation_refused: :blocked_resource
  }

  @doc false
  def __sa2a_refusal_codes__, do: @codes

  @spec check(Command.t(), Lease.t(), Identity.t() | String.t(), keyword()) ::
          {:ok, PPlan.state(), PPlan.detail()} | {:ok, :duplicate, term()} | refusal()
  def check(%Command{} = command, %Lease{} = lease, counterparty_receipt_id, opts \\ [])
      when is_list(opts) do
    store = Keyword.get(opts, :store, ReceiptStore.Memory)
    store_opts = Keyword.get(opts, :store_opts, [])
    actuation = Actuation.identity(command)

    with {:ok, receipt} <- fetch(store, counterparty_receipt_id, store_opts),
         {:ok, report} <- bound(receipt, opts),
         :ok <- owner(receipt, command, opts),
         :ok <- stage(report, opts),
         :ok <- idempotency(receipt, actuation),
         :ok <- plan(receipt, opts),
         :ok <- scope(receipt, command, lease) do
      actuate(store, store_opts, actuation, command, opts)
    end
  end

  defp fetch(store, id, store_opts) do
    case identity(id) do
      %Identity{kind: :command} = ident ->
        case store.fetch(ident, store_opts) do
          {:ok, receipt} -> {:ok, receipt}
          _ -> refuse(:counterparty_receipt_missing, Identity.external(ident))
        end

      _ ->
        refuse(:counterparty_receipt_missing, id)
    end
  end

  defp identity(%Identity{} = id), do: id
  defp identity(value) when is_binary(value) and value != "", do: Identity.new(:command, value)
  defp identity(_), do: nil

  defp bound(receipt, opts) do
    bopts = if k = opts[:binding_key], do: [key: k], else: []

    case Binding.check(receipt, bopts) do
      {:ok, report} ->
        {:ok, report}

      {:error, %{code: code, detail: detail}} ->
        refuse(:counterparty_receipt_invalid, {code, detail})
    end
  end

  defp owner(receipt, command, opts) do
    expected = Keyword.get(opts, :owner, command.principal_id)

    if receipt.principal_id == expected,
      do: :ok,
      else:
        refuse(:foreign_owner, %{
          receipt_owner: ext(receipt.principal_id),
          expected: ext(expected)
        })
  end

  defp stage(%{stage: stage}, opts) do
    allowed = Keyword.get(opts, :stages, [:final])
    if stage in allowed, do: :ok, else: refuse(:stage_mismatch, %{stage: stage, allowed: allowed})
  end

  defp idempotency(receipt, actuation) do
    if receipt.idempotency_key == actuation.idempotency_key,
      do: :ok,
      else: refuse(:idempotency_key_mismatch, nil)
  end

  defp plan(receipt, opts) do
    expected = Keyword.get(opts, :plan_digest)

    if is_binary(expected) and receipt.plan_digest == expected,
      do: :ok,
      else: refuse(:plan_digest_mismatch, nil)
  end

  defp scope(receipt, command, lease) do
    from_receipt = %{
      command
      | capability_id: receipt.capability_id,
        principal_id: receipt.principal_id,
        task_id: receipt.task_id
    }

    if Lease.scope_digest_for(from_receipt) == lease.scope_digest,
      do: :ok,
      else: refuse(:scope_digest_mismatch, nil)
  end

  defp actuate(store, store_opts, actuation, command, opts) do
    claim_opts = Keyword.put(store_opts, :command_id, command.command_id)

    case store.claim_actuation(actuation, command, store_opts) do
      :proceed ->
        task_id = Identity.external(command.task_id || command.command_id)
        result = dispatch(task_id, opts)

        case result do
          {:ok, _state, _detail} -> result
          _ -> release(store, actuation, claim_opts, result)
        end

      {:duplicate, receipt} ->
        {:ok, :duplicate, receipt}

      {:error, reason} ->
        refuse(:actuation_refused, reason)
    end
  end

  defp dispatch(task_id, opts) do
    PPlan.dispatch(
      task_id,
      Keyword.get(opts, :model),
      Keyword.get(opts, :bindings, %{}),
      Keyword.get(opts, :dispatch_opts, [])
    )
  end

  defp release(store, actuation, claim_opts, result) do
    _ = store.release_actuation(actuation, claim_opts)
    result
  end

  defp ext(%Identity{} = id), do: Identity.external(id)
  defp ext(other), do: other

  defp refuse(code, detail), do: {:error, {:refused_clearing, code, detail}}
end
