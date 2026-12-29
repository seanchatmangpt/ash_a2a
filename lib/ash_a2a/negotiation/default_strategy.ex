defmodule AshA2A.Negotiation.DefaultStrategy do
  @moduledoc """
  Default `AshA2A.Negotiation.Strategy`: accept-if-at-or-below-baseline,
  counter-at-baseline-if-above (with leverage in `:thin` zone), escrow-after-rounds.

  When `:cost_baseline` is `nil` or absent, accepts the lowest valid vendor offer.
  Leverage terms cite factual compliance status and portfolio volume only —
  never threats (see `AshA2A.Negotiation.Strategy` moduledoc).
  """

  @behaviour AshA2A.Negotiation.Strategy

  @impl true
  def evaluate_offers(_claim, context) do
    case validate_context(context) do
      {:error, reason} ->
        {:escrow, {:rejected, reason}}

      {:ok, %{round: round, max_rounds: max_rounds}} when round > max_rounds ->
        {:escrow, {:stalled, round, max_rounds}}

      {:ok, %{cost_baseline: nil, lowest_offer_price: price, round: round}} ->
        {:accept, offer_at(round, price)}

      {:ok,
       %{
         liquidity_zone: :thin,
         lowest_offer_price: price,
         cost_baseline: baseline,
         round: round
       }}
      when is_integer(baseline) and price > baseline ->
        {:counter, offer_at(round, baseline), leverage: leverage_terms(context)}

      {:ok,
       %{
         liquidity_zone: :liquid,
         lowest_offer_price: price,
         cost_baseline: baseline,
         round: round
       }}
      when is_integer(baseline) and price > baseline ->
        {:counter, offer_at(round, baseline), leverage: []}

      {:ok, %{lowest_offer_price: price, cost_baseline: baseline, round: round}}
      when is_integer(baseline) and price <= baseline ->
        {:accept, offer_at(round, price)}
    end
  end

  defp validate_context(context) when not is_map(context), do: {:error, :invalid_context}

  defp validate_context(context) do
    with {:ok, round} <- fetch_integer_at_least(context, :round, 1),
         {:ok, max_rounds} <- fetch_integer_at_least(context, :max_rounds, 1),
         {:ok, lowest_offer_price} <- fetch_lowest_offer_price(context),
         {:ok, baseline} <- fetch_cost_baseline(context),
         {:ok, zone} <- fetch_liquidity_zone(context) do
      {:ok,
       %{
         round: round,
         max_rounds: max_rounds,
         lowest_offer_price: lowest_offer_price,
         cost_baseline: baseline,
         liquidity_zone: zone
       }}
    end
  end

  defp fetch_integer_at_least(context, key, min) do
    case Map.fetch(context, key) do
      {:ok, value} when is_integer(value) and value >= min -> {:ok, value}
      _ -> {:error, invalid_key_reason(key)}
    end
  end

  defp fetch_cost_baseline(context) do
    case Map.fetch(context, :cost_baseline) do
      :error -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:ok, value} when is_integer(value) and value >= 1 -> {:ok, value}
      {:ok, _} -> {:error, :invalid_cost_baseline}
    end
  end

  defp fetch_lowest_offer_price(context) do
    case Map.fetch(context, :offers) do
      {:ok, offers} when is_list(offers) ->
        offers
        |> Enum.flat_map(fn offer ->
          case extract_offer_price(offer) do
            {:ok, price} -> [price]
            :error -> []
          end
        end)
        |> case do
          [] -> {:error, :invalid_offers}
          prices -> {:ok, Enum.min(prices)}
        end

      _ ->
        {:error, :invalid_offers}
    end
  end

  defp extract_offer_price(offer) when is_map(offer) do
    case {Map.fetch(offer, :price), Map.fetch(offer, "price")} do
      {{:ok, price}, :error} -> validate_positive_integer(price)
      {:error, {:ok, price}} -> validate_positive_integer(price)
      {{:ok, price}, {:ok, price}} -> validate_positive_integer(price)
      _ -> :error
    end
  end

  defp extract_offer_price(offer) when is_list(offer) do
    if Keyword.keyword?(offer) do
      case Keyword.fetch(offer, :price) do
        {:ok, price} -> validate_positive_integer(price)
        :error -> :error
      end
    else
      :error
    end
  end

  defp extract_offer_price(_), do: :error

  defp validate_positive_integer(value) when is_integer(value) and value >= 1, do: {:ok, value}
  defp validate_positive_integer(_), do: :error

  defp fetch_liquidity_zone(context) do
    case Map.fetch(context, :liquidity_zone) do
      {:ok, zone} when zone in [:thin, :liquid] -> {:ok, zone}
      _ -> {:error, :invalid_liquidity_zone}
    end
  end

  defp invalid_key_reason(:round), do: :invalid_round
  defp invalid_key_reason(:max_rounds), do: :invalid_max_rounds

  defp offer_at(round, price), do: %{"price" => price, "round" => round}

  defp leverage_terms(context) do
    [
      {:portfolio_volume, Map.get(context, :portfolio_leverage)},
      {:compliance_status, Map.get(context, :compliance_exposure)}
    ]
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
  end
end
