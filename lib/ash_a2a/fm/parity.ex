# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.FM.Parity do
  @moduledoc """
  FM RevOps Engine shadow-parity conservation kernel (PRD capability 4,
  CTQ-04 `14` consecutive days with `0` unexplained integer-cent drift)
  (`ARDPRD_FM_REVOPS_ENGINE.md`).

  Read-only shadow-mode parity: an exact integer-cent conservation diff
  between the legacy-observed ledger and the projected ledger, and the
  14-consecutive-zero-days proof law that gates the CRM cutover.

  Hex-band collision: the ARD refusal codes `0xE541`-`0xE545` are COLLIDED
  with the registered avec band and `B-9`, so this module never emits those
  hex codes; it uses the interim symbolic atom `:custody_breach` (for the
  collided `0xE545` conservation/custody law) plus the registered
  `:bcr_e012` precision code (RFC-BCR-0001, the
  `REFUSE_CONSERVATION_OR_PRECISION_VIOLATION` class). Pure exact-integer
  arithmetic everywhere: zero floats, zero clocks, zero I/O, zero process
  state. Every ill-formed input is a typed refusal, never an exception and
  never a silent pass.
  """

  @moduledoc since: "26.12.15"

  alias AshA2A.Sovereign.ReceiptSeal

  @parity_window 14

  @typedoc "One integer-cent ledger: line key -> exact signed integer cents."
  @type ledger :: %{optional(atom() | String.t()) => integer()}

  @typedoc """
  Typed refusal: the interim symbolic `:custody_breach` (collided `0xE545`
  conservation/custody law) or the registered `:bcr_e012` precision code.
  """
  @type refusal ::
          {:error, :custody_breach, %{key: term(), side: :legacy_only | :projected_only}}
          | {:error, :bcr_e012, %{detail: atom()}}

  @typedoc "14-day conservation verdict for one shadow-parity log."
  @type verdict :: %{status: :proven | :unproven, first_bad_day: non_neg_integer() | nil}

  @doc """
  Exact integer-cent conservation diff between the legacy-observed ledger
  and the projected ledger (`0xE545` interim `:custody_breach` law +
  `BCR-E012` precision law).

  The two maps must carry EXACTLY aligned keys: a key present only in
  `legacy_observed` refuses `{:error, :custody_breach, %{key: k, side:
  :legacy_only}}`; a key present only in `projected` refuses
  `{:error, :custody_breach, %{key: k, side: :projected_only}}` — cents
  appearing in or vanishing from one ledger without the other is a custody
  break, never a drift measurement. On aligned keys the drift is the exact
  sum of absolute per-key differences, `drift_cents = Σ |legacy − projected|`,
  returned as `{:ok, %{drift_cents: n}}` (`n = 0` is perfect parity).

  Refusal precedence: (1) a float anywhere in either ledger (or a float
  key) refuses `{:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}`;
  (2) a non-integer cent value (binary, nil, ...) refuses the same
  registered precision code; (3) key misalignment refuses
  `:custody_breach`. Non-map ledgers refuse
  `{:error, :bcr_e012, %{detail: :ledgers_not_maps}}`.

      iex> AshA2A.FM.Parity.check(%{pricing: 500, metering: 250}, %{pricing: 500, metering: 250})
      {:ok, %{drift_cents: 0}}

      iex> AshA2A.FM.Parity.check(%{pricing: 500, metering: 250}, %{pricing: 480, metering: 250})
      {:ok, %{drift_cents: 20}}

      iex> AshA2A.FM.Parity.check(%{pricing: 500}, %{})
      {:error, :custody_breach, %{key: :pricing, side: :legacy_only}}

      iex> AshA2A.FM.Parity.check(%{}, %{pricing: 480})
      {:error, :custody_breach, %{key: :pricing, side: :projected_only}}

      iex> AshA2A.FM.Parity.check(%{pricing: 500.5}, %{pricing: 500})
      {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}
  """
  @doc since: "26.12.15"
  @spec check(term(), term()) ::
          {:ok, %{drift_cents: non_neg_integer()}} | refusal()
  def check(legacy_observed, projected)

  def check(legacy_observed, projected) when is_map(legacy_observed) and is_map(projected) do
    if ReceiptSeal.contains_float?(legacy_observed) or ReceiptSeal.contains_float?(projected) do
      {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}
    else
      aligned_diff(legacy_observed, projected)
    end
  end

  def check(_legacy_observed, _projected) do
    {:error, :bcr_e012, %{detail: :ledgers_not_maps}}
  end

  @doc """
  Rolls a per-day shadow-parity drift log into the 14-consecutive-zero-days
  law (PRD-CTQ-04): proven cutover parity requires at least 14 all-zero
  days, and ANY nonzero day anywhere disqualifies the log —
  `{:ok, %{status: :unproven, first_bad_day: i}}` where `i` is the
  0-based index of the first nonzero day (`nil` when the log is all-zero
  but shorter than the 14-day window, so no offending day exists).

  Every entry must be an exact non-negative integer (a per-day
  `drift_cents` total is a sum of absolute values). A float, a negative,
  or any other non-integer entry refuses the registered precision code
  with `{:error, :bcr_e012, %{detail: :parity_days_not_exact_non_negative_integers}}`;
  a non-list refuses `{:error, :bcr_e012, %{detail: :parity_days_not_a_list}}`.

      iex> AshA2A.FM.Parity.parity_days(List.duplicate(0, 14))
      {:ok, %{status: :proven, first_bad_day: nil}}

      iex> AshA2A.FM.Parity.parity_days(List.duplicate(0, 15))
      {:ok, %{status: :proven, first_bad_day: nil}}

      iex> AshA2A.FM.Parity.parity_days(List.duplicate(0, 13))
      {:ok, %{status: :unproven, first_bad_day: nil}}

      iex> AshA2A.FM.Parity.parity_days([0, 0, 7, 0, 0])
      {:ok, %{status: :unproven, first_bad_day: 2}}
  """
  @doc since: "26.12.15"
  @spec parity_days(term()) :: {:ok, verdict()} | {:error, :bcr_e012, %{detail: atom()}}
  def parity_days(days)

  def parity_days(days) when is_list(days) do
    if Enum.all?(days, &exact_non_negative_integer?/1) do
      case Enum.find_index(days, fn day -> day != 0 end) do
        nil when length(days) >= @parity_window ->
          {:ok, %{status: :proven, first_bad_day: nil}}

        nil ->
          {:ok, %{status: :unproven, first_bad_day: nil}}

        first_bad_day ->
          {:ok, %{status: :unproven, first_bad_day: first_bad_day}}
      end
    else
      {:error, :bcr_e012, %{detail: :parity_days_not_exact_non_negative_integers}}
    end
  end

  def parity_days(_other) do
    {:error, :bcr_e012, %{detail: :parity_days_not_a_list}}
  end

  # ---- internal helpers ------------------------------------------------------

  # Precision law first (floats were already refused; strings, nil, ... refuse
  # here BEFORE any arithmetic that would raise), then the key alignment scan
  # in map iteration order (the FIRST offending key is named). Signed integer
  # cents integrate by absolute difference.
  defp aligned_diff(legacy_observed, projected) do
    with :ok <- exact_integer_cents(legacy_observed),
         :ok <- exact_integer_cents(projected),
         :ok <- misaligned_key(legacy_observed, projected, :legacy_only),
         :ok <- misaligned_key(projected, legacy_observed, :projected_only) do
      drift_cents =
        Enum.reduce(legacy_observed, 0, fn {key, legacy_cents}, acc ->
          projected_cents = Map.fetch!(projected, key)
          acc + abs(legacy_cents - projected_cents)
        end)

      {:ok, %{drift_cents: drift_cents}}
    end
  end

  defp exact_integer_cents(ledger) do
    if Enum.all?(Map.values(ledger), &is_integer/1),
      do: :ok,
      else: {:error, :bcr_e012, %{detail: :ledger_cents_not_exact_integers}}
  end

  defp misaligned_key(ledger, other, side) do
    case Enum.find(Map.keys(ledger), fn key -> not Map.has_key?(other, key) end) do
      nil -> :ok
      key -> {:error, :custody_breach, %{key: key, side: side}}
    end
  end

  defp exact_non_negative_integer?(value), do: is_integer(value) and value >= 0

  # ---- X07 ratified FM-RevOps hex binding (0xE565) ----------------------------

  @fm_hex_binding %{
    custody_breach: {:"0xE565", :custody_breach}
  }

  @doc "X07 ratified FM-RevOps hex-band binding for shadow-parity custody breaks (`0xE565`)."
  @spec hex_binding() :: %{atom() => {atom(), atom()}}
  def hex_binding, do: @fm_hex_binding

  @doc "Resolves `:custody_breach` to `{:ok, {:\"0xE565\", :custody_breach}}`."
  @spec ratified_hex(atom()) :: {:ok, {atom(), atom()}} | :error
  def ratified_hex(code) when is_atom(code), do: Map.fetch(@fm_hex_binding, code)
  def ratified_hex(_), do: :error

  @doc """
  Checks shadow parity via `check/2` and enriches `:custody_breach` refusals
  with ratified X07 `:hex_code` (`:"0xE565"`) and `:ratified_symbol`.
  """
  @spec check_ratified(term(), term()) ::
          {:ok, %{drift_cents: non_neg_integer()}} | {:error, atom(), map()}
  def check_ratified(legacy_observed, projected) do
    case check(legacy_observed, projected) do
      {:error, :custody_breach, detail} ->
        {:error, :custody_breach,
         Map.merge(detail, %{hex_code: :"0xE565", ratified_symbol: :custody_breach})}

      other ->
        other
    end
  end
end
