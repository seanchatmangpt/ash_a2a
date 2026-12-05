# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.PreparedEffectStore do
  @moduledoc """
  Durable journal contract for the C1 PreparedEffect boundary.

  Implementations own authenticated prepared records plus request/effect claims.
  The public helpers normalize pid-backed stores and module-backed durable stores
  behind one production-facing contract.

  ## Handle type

  Callbacks receive an opaque `t:handle/0` (`term()`) as first argument. The
  public helpers accept a `t:store/0`: a pid (routed to
  `AshA2A.ConsequenceKernel.PreparedEffectStore.Memory`), a module (called with
  no handle), or `{module, handle}` (the handle is passed as first argument).
  This differs from `AshA2A.ConsequenceKernel.EffectClaimStore`, whose handle is
  always a `GenServer.server()`.
  """

  alias AshA2A.ConsequenceKernel.PreparedEffectStore.AuthenticatedRecord

  @typedoc "Opaque implementation handle passed as the first callback argument."
  @type handle :: term()

  @typedoc "A store reference accepted by the public helpers."
  @type store :: pid() | module() | {module(), handle()}

  @doc "Insert a sealed record; `{:error, :prepared_duplicate}` if its digest exists."
  @callback put(handle(), map()) :: :ok | {:error, term()}

  @doc "Fetch a record by digest."
  @callback fetch(handle(), binary()) :: {:ok, map()} | :not_found | {:error, term()}

  @doc "Move the record from the first state to the second if admitted."
  @callback transition(handle(), binary(), atom(), atom()) :: :ok | {:error, term()}

  @doc "Claim a request id for an owner; idempotent for the same owner."
  @callback claim_request(handle(), binary(), term()) :: :ok | {:error, term()}

  @doc "Claim an effect id for an owner; idempotent for the same owner."
  @callback claim_effect(handle(), binary(), term()) :: :ok | {:error, term()}

  @doc "Record the outcome of a completed record."
  @callback complete(handle(), binary(), term()) :: :ok | {:error, term()}

  @doc "Seal `prepared` with the `:key_provider` option and store it (idempotent on equal digest)."
  @spec prepare(store(), map(), keyword()) :: :ok | {:error, term()}
  def prepare(store, prepared, opts) do
    provider = Keyword.fetch!(opts, :key_provider)
    key_opts = Keyword.get(opts, :key_opts, [])

    with {:ok, record} <- AuthenticatedRecord.seal(prepared, provider, key_opts) do
      case call(store, :put, [record]) do
        :ok ->
          :ok

        {:error, :prepared_duplicate} ->
          verify_existing(store, prepared.prepared_digest, provider, key_opts)

        other ->
          other
      end
    end
  end

  @doc "Claim a request id for `owner`."
  @spec claim_request(store(), binary(), term()) :: :ok | {:error, term()}
  def claim_request(store, id, owner), do: call(store, :claim_request, [id, owner])

  @doc "Claim an effect id for `owner`."
  @spec claim_effect(store(), binary(), term()) :: :ok | {:error, term()}
  def claim_effect(store, id, owner), do: call(store, :claim_effect, [id, owner])

  @doc "Transition the record at `digest` from one state to another."
  @spec transition(store(), binary(), atom(), atom()) :: :ok | {:error, term()}
  def transition(store, digest, from, to), do: call(store, :transition, [digest, from, to])

  @doc "Record `outcome` for the record at `digest` (`opts` is currently unused)."
  @spec complete(store(), binary(), term(), keyword()) :: :ok | {:error, term()}
  def complete(store, digest, outcome, _opts), do: call(store, :complete, [digest, outcome])

  defp verify_existing(store, digest, provider, key_opts) do
    with {:ok, record} <- call(store, :fetch, [digest]),
         :ok <- AuthenticatedRecord.verify(record, provider, key_opts),
         true <- record.digest == digest do
      :ok
    else
      false -> {:error, :prepared_digest_mismatch}
      :not_found -> {:error, :prepared_record_missing}
      {:error, _} = error -> error
    end
  end

  defp call({module, handle}, fun, args) when is_atom(module),
    do: apply(module, fun, [handle | args])

  defp call(module, fun, args) when is_atom(module),
    do: apply(module, fun, args)

  defp call(pid, fun, args) when is_pid(pid),
    do: apply(AshA2A.ConsequenceKernel.PreparedEffectStore.Memory, fun, [pid | args])
end
