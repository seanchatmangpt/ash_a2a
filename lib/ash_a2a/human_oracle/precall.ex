# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.HumanOracle.PreCall do
  @moduledoc """
  RFC-HOR-0001 Wave 1 -- Pre-Call LLM Firewall (`AshA2A.HumanOracle.PreCall`).

  Admits or refuses a quarantined LLM oracle request BEFORE any human is paged
  (HOR-E001 semantics): schema completeness (every required field present),
  exact-integer conservation, and the direct-firm budget cap
  (default 500_000 minor units, override with `:budget_cap_minor_units`) are
  all enforced at zero human cost. Every refusal carries `pages_sent: 0` and
  `oracle_spend_minor_units: 0` and names the missing or invalid field.

  Exact integers only: any floating-point input anywhere in a checked numeric
  field is a typed refusal (BCR-E012 / HOR-E class), never rounded, never
  coerced. Time and budget enter as injected exact integers; this module holds
  no clock and dispatches no oracle.

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  @default_budget_cap_minor_units 500_000
  @required_fields [:entity_lei, :statute_oid, :amount_minor_units, :direct_firm_fee_cents]
  @string_fields [:entity_lei, :statute_oid]
  @integer_fields [:amount_minor_units, :direct_firm_fee_cents]

  @typedoc "A quarantined LLM oracle request under the Wave-1 firewall."
  @type request :: map()

  @typedoc "Typed HOR-E001 refusal: names the offending field, zero human cost."
  @type refusal :: %{
          required(:code) => :hor_e001,
          required(:field) => atom() | nil,
          required(:reason) => atom(),
          required(:pages_sent) => 0,
          required(:oracle_spend_minor_units) => 0
        }

  @doc """
  Fires the Wave-1 firewall over one quarantined LLM oracle request.

  Refusal precedence (each refusal names its field): opts budget-cap shape,
  schema completeness, field types (exact integers only), integer conservation
  (`amount > 0`, `fee >= 0`, `fee <= amount`), then the direct-firm budget cap.
  The admitted intent is returned with zero pages sent and zero oracle spend.

      iex> {:ok, intent} = AshA2A.HumanOracle.PreCall.firewall(%{
      ...>   entity_lei: "5493001KJTIIGC8Y1R12",
      ...>   statute_oid: "urn:oid:2.999.stat.PL119_21_170f8",
      ...>   amount_minor_units: 25_000_000,
      ...>   direct_firm_fee_cents: 150_000
      ...> })
      iex> {intent.wave, intent.pages_sent, intent.oracle_spend_minor_units}
      {1, 0, 0}
      iex> intent.budget_cap_minor_units == 500_000
      true

  Floats refuse as BCR-E012/HOR-E-class before any dispatch:

      iex> {:error, refusal} = AshA2A.HumanOracle.PreCall.firewall(%{
      ...>   entity_lei: "L",
      ...>   statute_oid: "S",
      ...>   amount_minor_units: 100.5,
      ...>   direct_firm_fee_cents: 50
      ...> })
      iex> {refusal.code, refusal.field, refusal.reason}
      {:hor_e001, :amount_minor_units, :float_forbidden}

  """
  @doc since: "26.12.15"
  @spec firewall(term(), keyword()) :: {:ok, map()} | {:error, refusal()}
  def firewall(request, opts \\ [])

  def firewall(request, opts) when is_map(request) and is_list(opts) do
    with :ok <- validate_budget_cap(opts),
         :ok <- require_fields(request),
         :ok <- validate_field_types(request),
         :ok <- validate_conservation(request),
         cap = Keyword.get(opts, :budget_cap_minor_units, @default_budget_cap_minor_units),
         :ok <- validate_budget(request, cap) do
      {:ok,
       %{
         wave: 1,
         admitted_intent: request,
         budget_cap_minor_units: cap,
         pages_sent: 0,
         oracle_spend_minor_units: 0
       }}
    else
      {:error, refusal} -> {:error, refusal}
    end
  end

  def firewall(_request, _opts) do
    {:error, refuse(nil, :request_not_a_map)}
  end

  defp validate_budget_cap(opts) do
    case Keyword.fetch(opts, :budget_cap_minor_units) do
      {:ok, cap} when is_integer(cap) and cap > 0 ->
        :ok

      {:ok, cap} when is_float(cap) ->
        {:error, refuse(:budget_cap_minor_units, :float_forbidden)}

      {:ok, _cap} ->
        {:error, refuse(:budget_cap_minor_units, :not_exact_integer)}

      :error ->
        :ok
    end
  end

  defp require_fields(request) do
    @required_fields
    |> Enum.find(fn field -> not has_field?(request, field) end)
    |> case do
      nil -> :ok
      field -> {:error, refuse(field, :missing_required_field)}
    end
  end

  defp validate_field_types(request) do
    (@string_fields ++ @integer_fields)
    |> Enum.find(fn field ->
      value = fetch_field(request, field)

      cond do
        field in @string_fields -> not (is_binary(value) and byte_size(value) > 0)
        is_float(value) -> true
        not is_integer(value) -> true
        true -> false
      end
    end)
    |> case do
      nil ->
        :ok

      field ->
        value = fetch_field(request, field)

        if field in @string_fields do
          {:error, refuse(field, :not_a_nonempty_binary)}
        else
          {:error, refuse(field, if(is_float(value), do: :float_forbidden, else: :not_exact_integer))}
        end
    end
  end

  defp validate_conservation(request) do
    amount = fetch_field(request, :amount_minor_units)
    fee = fetch_field(request, :direct_firm_fee_cents)

    cond do
      amount <= 0 -> {:error, refuse(:amount_minor_units, :amount_not_positive)}
      fee < 0 -> {:error, refuse(:direct_firm_fee_cents, :negative_fee)}
      fee > amount -> {:error, refuse(:direct_firm_fee_cents, :fee_exceeds_amount)}
      true -> :ok
    end
  end

  defp validate_budget(request, cap) do
    fee = fetch_field(request, :direct_firm_fee_cents)

    if fee > cap,
      do: {:error, refuse(:direct_firm_fee_cents, :direct_firm_budget_exceeded)},
      else: :ok
  end

  defp has_field?(request, field) do
    Map.has_key?(request, field) or Map.has_key?(request, Atom.to_string(field))
  end

  defp fetch_field(request, field) do
    cond do
      Map.has_key?(request, field) -> Map.fetch!(request, field)
      Map.has_key?(request, Atom.to_string(field)) -> Map.fetch!(request, Atom.to_string(field))
      true -> nil
    end
  end

  defp refuse(field, reason) do
    %{
      code: :hor_e001,
      field: field,
      reason: reason,
      pages_sent: 0,
      oracle_spend_minor_units: 0
    }
  end
end
