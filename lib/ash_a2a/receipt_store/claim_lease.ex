# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ReceiptStore.ClaimLease do
  @moduledoc false

  alias AshA2A.{Identity, ReceiptOutbox}

  @default_lease_ms 300_000

  @doc """
  The configured claim lease in milliseconds:
  `config :ash_a2a, :claim_lease_ms`, default #{@default_lease_ms}.
  `duration_ms/1` layers the per-call `opts[:claim_lease_ms]` override on
  top of this value.
  """
  @spec lease_ms() :: non_neg_integer()
  def lease_ms, do: Application.get_env(:ash_a2a, :claim_lease_ms, @default_lease_ms)

  @doc """
  The claim lease duration in milliseconds: `opts[:claim_lease_ms]` when
  given, else `lease_ms/0` (`config :ash_a2a, :claim_lease_ms`, else
  #{300_000}).
  """
  @spec duration_ms(keyword()) :: non_neg_integer()
  def duration_ms(opts \\ []) do
    Keyword.get(opts, :claim_lease_ms) || lease_ms()
  end

  @doc "Wall-clock reading to stamp a fresh (or reclaimed) claim's `claimed_at` with."
  @spec now() :: DateTime.t()
  def now, do: DateTime.utc_now()

  @doc """
  True when an in-flight claim for `command_id` claimed at `claimed_at` is
  abandoned: the lease has elapsed and no outbox anchor exists for this
  command id. A `nil` `claimed_at` (an entry claimed before this field
  existed, e.g. written by a pre-upgrade node) is treated as already
  lease-expired -- it predates lease tracking and so cannot itself be
  evidence of a live executor; the anchor check still applies.
  """
  @spec abandoned?(DateTime.t() | nil, Identity.t(), keyword()) :: boolean()
  def abandoned?(claimed_at, %Identity{kind: :command} = command_id, opts \\ []) do
    lease_elapsed?(claimed_at, opts) and not ReceiptOutbox.anchored_command?(command_id)
  end

  defp lease_elapsed?(nil, _opts), do: true

  defp lease_elapsed?(%DateTime{} = claimed_at, opts) do
    DateTime.diff(now(), claimed_at, :millisecond) >= duration_ms(opts)
  end
end
