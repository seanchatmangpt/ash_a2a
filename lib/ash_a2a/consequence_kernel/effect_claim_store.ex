# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.EffectClaimStore do
  @moduledoc """
  Behaviour for effect-claim stores: idempotency evidence for claimed effects.

  ## Handle type

  The first argument of every callback is the store *handle*, typed here as
  `t:handle/0` (`GenServer.server()`): a pid, registered name, or `{:via, _, _}`
  tuple of the process backing the store. Both shipped implementations
  (`AshA2A.ConsequenceKernel.EffectClaimStore.Memory`, an Agent, and
  `AshA2A.ConsequenceKernel.EffectClaimStore.File`, a GenServer) take a process
  handle. Note that `AshA2A.ConsequenceKernel.PreparedEffectStore` is looser: its
  handle is an opaque `term()` (pid, module, or `{module, handle}`).
  """

  @typedoc "Process handle of the store (pid, registered name, or via tuple)."
  @type handle :: GenServer.server()

  @typedoc """
  Error result. `{:error, :claims_corrupt}` is returned by file-backed stores whose
  backing file failed to load; other reasons are store-specific terms.
  """
  @type error :: {:error, :claims_corrupt} | {:error, term()}

  @doc "Insert a claim. Refuses duplicate claim ids and already-claimed effects."
  @callback put(handle(), struct()) :: :ok | error()

  @doc "Fetch a claim by claim id."
  @callback fetch(handle(), binary()) :: {:ok, struct()} | :not_found | error()

  @doc "Fetch the claim that owns the given effect id."
  @callback fetch_effect(handle(), binary()) ::
              {:ok, struct()} | :not_found | error()

  @doc "Move claim `id` from the first state to the second if the transition is admitted."
  @callback transition(handle(), binary(), atom(), atom()) :: :ok | error()

  @doc "Append a receipt map to the claim's receipt list."
  @callback append_receipt(handle(), binary(), map()) :: :ok | error()

  @doc "List the receipts recorded for a claim."
  @callback receipts(handle(), binary()) ::
              {:ok, [map()]} | :not_found | error()
end
