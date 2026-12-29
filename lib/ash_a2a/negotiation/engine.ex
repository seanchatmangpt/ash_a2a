defmodule AshA2A.Negotiation.Engine do
  @moduledoc """
  Pure bilateral-negotiation engine (skeleton, desolate-market playbook).

  `run/4` takes a claim, a list of vendor offers, and a strategy module. It
  builds the market context (thin-market detection from `vendor_count`),
  enforces the stall rule, and delegates the decision to the strategy.

  Cost baselines are optionally loaded from a reticle pack. When no pack is
  loadable, the baseline comes from the claim (`claim["cost_baseline"]` or
  `claim[:cost_baseline]`) or an explicit `:cost_baseline` opt. When neither
  exists, no above-baseline escalation is possible and the strategy is
  consulted on a baseline-less context.

  ## Escrow mapping (documented; no durable call from this pure module)

  `{:escrow, {:parked, reason}}` maps to the engine's `Steps.Await` vocabulary:
  a stalled negotiation parks like an `Await` step with `:waiting` status — the
  same shape AshA2A.Providers.PPlan reports as `{:parked, :waiting}`
  (`lib/ash_a2a/providers/pplan.ex:159`). The durable resume (signal the parked
  waiter with a fresh quote) belongs to the durable engine, never this pure
  module; it only emits the vocabulary-mapped value.

  ## Strategy contract violations are typed

  A strategy returning anything outside the behaviour's three lawful results
  comes back as `{:escrow, {:parked, {:strategy_contract_violation, value}}}`.
  """

  @default_max_rounds 3

  @doc """
  Runs one negotiation round.

  ## Options

    * `:max_rounds` — stall threshold (default #{@default_max_rounds}).
    * `:round` — current round number (default 1).
    * `:cost_baseline` — explicit baseline override; otherwise from the claim.
  """
  @spec run(map(), [map()], module(), keyword()) ::
          {:counter, map(), leverage: [term()]}
          | {:accept, map()}
          | {:escrow, {:parked, term()}}
          | {:error,
             {:invalid_claim, term()}
             | {:invalid_cost_baseline, term()}
             | {:invalid_max_rounds, term()}
             | {:invalid_offers, term()}
             | {:invalid_opts, term()}
             | {:invalid_round, term()}
             | {:invalid_strategy, term()}}
  def run(claim, offers, strategy, opts \\ []) do
    with {:ok, price} <- validate_claim(claim),
         :ok <- validate_offers(offers),
         :ok <- validate_strategy(strategy),
         :ok <- validate_opts(opts),
         {:ok, max_rounds} <- validate_max_rounds(opts),
         {:ok, round} <- validate_round(opts),
         {:ok, baseline} <- validate_cost_baseline(claim, opts),
         {:ok, portfolio_leverage} <- fetch_optional_claim_key(claim, :portfolio_leverage),
         {:ok, compliance_exposure} <- fetch_optional_claim_key(claim, :compliance_exposure) do
      if round > max_rounds do
        {:escrow, {:parked, {:stalled, round, max_rounds}}}
      else
        vendor_count = length(offers)

        context = %{
          offers: offers,
          liquidity_zone: liquidity_zone(vendor_count),
          portfolio_leverage: portfolio_leverage,
          compliance_exposure: compliance_exposure,
          vendor_count: vendor_count,
          round: round,
          max_rounds: max_rounds,
          cost_baseline: baseline,
          price: price
        }

        case strategy.evaluate_offers(claim, context) do
          {:counter, offer, leverage: terms} = result when is_map(offer) and is_list(terms) ->
            enforce_offer_price(result, context)

          {:accept, offer} = result when is_map(offer) ->
            enforce_offer_price(result, context)

          {:escrow, {:parked, _} = parked} ->
            {:escrow, parked}

          {:escrow, reason} ->
            {:escrow, {:parked, reason}}

          other ->
            {:escrow, {:parked, {:strategy_contract_violation, other}}}
        end
      end
    end
  end

  @doc """
  Thin-market detection: `:thin` when `vendor_count <= 1` (monopoly quote, no
  alternative supply), `:liquid` otherwise.
  """
  @spec liquidity_zone(non_neg_integer()) :: :thin | :liquid
  def liquidity_zone(vendor_count) when is_integer(vendor_count) and vendor_count >= 0 do
    if vendor_count <= 1, do: :thin, else: :liquid
  end

  defp validate_claim(claim) when is_map(claim) do
    case fetch_key(claim, :price) do
      {:ok, price} when is_integer(price) and price > 0 -> {:ok, price}
      _ -> {:error, {:invalid_claim, claim}}
    end
  end

  defp validate_claim(claim), do: {:error, {:invalid_claim, claim}}

  defp validate_strategy(strategy) when is_atom(strategy) do
    if Code.ensure_loaded?(strategy) and function_exported?(strategy, :evaluate_offers, 2) do
      :ok
    else
      {:error, {:invalid_strategy, strategy}}
    end
  end

  defp validate_strategy(strategy), do: {:error, {:invalid_strategy, strategy}}

  defp validate_offers(offers) when is_list(offers) and offers != [] do
    if Enum.all?(offers, &valid_offer?/1) do
      :ok
    else
      {:error, {:invalid_offers, offers}}
    end
  end

  defp validate_offers(offers), do: {:error, {:invalid_offers, offers}}

  defp valid_offer?(offer), do: offer_price(offer) != :error

  defp offer_price(offer) when is_map(offer) do
    case fetch_key(offer, :price) do
      {:ok, price} when is_integer(price) and price > 0 -> {:ok, price}
      _ -> :error
    end
  end

  defp offer_price(_), do: :error

  defp validate_opts(opts) do
    if Keyword.keyword?(opts), do: :ok, else: {:error, {:invalid_opts, opts}}
  end

  defp validate_max_rounds(opts) do
    case Keyword.get(opts, :max_rounds, @default_max_rounds) do
      max_rounds when is_integer(max_rounds) and max_rounds > 0 ->
        {:ok, max_rounds}

      invalid ->
        {:error, {:invalid_max_rounds, invalid}}
    end
  end

  defp validate_round(opts) do
    case Keyword.get(opts, :round, 1) do
      round when is_integer(round) and round >= 1 ->
        {:ok, round}

      invalid ->
        {:error, {:invalid_round, invalid}}
    end
  end

  defp validate_cost_baseline(claim, opts) do
    case Keyword.fetch(opts, :cost_baseline) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, baseline} when is_integer(baseline) and baseline > 0 ->
        {:ok, baseline}

      {:ok, invalid} ->
        {:error, {:invalid_cost_baseline, invalid}}

      :error ->
        case fetch_key(claim, :cost_baseline) do
          :error -> {:ok, nil}
          {:ok, nil} -> {:ok, nil}
          {:ok, baseline} when is_integer(baseline) and baseline > 0 -> {:ok, baseline}
          {:ok, invalid} -> {:error, {:invalid_cost_baseline, invalid}}
          {:error, invalid} -> {:error, {:invalid_cost_baseline, invalid}}
        end
    end
  end

  defp enforce_offer_price({:accept, offer} = result, %{offers: offers}) do
    with {:ok, price} <- offer_price(offer),
         true <- offers == [] or Enum.any?(offers, &(offer_price(&1) == {:ok, price})) do
      result
    else
      :error -> {:escrow, {:parked, {:strategy_contract_violation, result}}}
      false -> {:escrow, {:parked, {:strategy_contract_violation, result}}}
    end
  end

  defp enforce_offer_price({:counter, offer, _leverage} = result, %{cost_baseline: baseline}) do
    with {:ok, price} <- offer_price(offer),
         true <- is_nil(baseline) or price <= baseline do
      result
    else
      :error -> {:escrow, {:parked, {:strategy_contract_violation, result}}}
      false -> {:escrow, {:parked, {:strategy_contract_violation, result}}}
    end
  end

  defp fetch_optional_claim_key(claim, key) do
    case fetch_key(claim, key) do
      {:ok, val} -> {:ok, val}
      :error -> {:ok, nil}
      {:error, {:ambiguous, _}} -> {:error, {:invalid_claim, claim}}
    end
  end

  defp fetch_key(map, key) when is_map(map) and is_atom(key) do
    str_key = to_string(key)

    case {Map.fetch(map, key), Map.fetch(map, str_key)} do
      {{:ok, val}, :error} -> {:ok, val}
      {:error, {:ok, val}} -> {:ok, val}
      {{:ok, val}, {:ok, val}} -> {:ok, val}
      {{:ok, _atom_val}, {:ok, str_val}} -> {:error, {:ambiguous, str_val}}
      {:error, :error} -> :error
    end
  end
end
