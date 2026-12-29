defmodule AshA2A.Attention.Broker do
  @moduledoc """
  Article-14 attention broker (human oversight) — skeleton.

  Pure decision core over an in-memory ledger. Time is always injected
  (`now`), never sampled — no `Process.sleep` anywhere; courts advance the
  clock to exercise window expiry.

  Autonomy levels (Article-14 semantics):

    * `:autonomous` — may execute on silence after the window expires.
    * `:consent_by_silence` — may execute on silence after the window expires.
    * `:supervised` — NEVER auto-executes; silence yields
      `{:awaiting, :supervisor}` regardless of elapsed window.

  Decision cards are pre-validated option sets. GPM-floor cards (gross
  margin below the declared floor — the monkey-math family from
  `AshA2A.Twin.CEO`) ALWAYS carry `requires_signature: true`; this is
  asserted as an invariant, not a convention.
  """

  require Logger

  @typedoc "Autonomy level of a proposal."
  @type level :: :autonomous | :consent_by_silence | :supervised

  @typedoc "A pre-validated option on a decision card."
  @type option :: %{
          required(:option_id) => term(),
          required(:summary) => String.t(),
          required(:consequence) => String.t(),
          required(:requires_signature) => true
        }

  @typedoc "Decision card: pre-validated options presented for oversight."
  @type decision_card :: %{
          required(:options) => [option()],
          optional(:source) => :ceo_challenge | :coo_triage | :gpm_floor | term(),
          optional(:gpm_floor_breach) => boolean()
        }

  @typedoc "A proposal open for attention."
  @type proposal :: %{
          required(:id) => reference(),
          required(:coordinator_id) => term(),
          required(:card) => any(),
          required(:level) => level(),
          required(:at_least_one_signed) => boolean(),
          required(:proposed_at) => integer()
        }

  @typedoc "Recorded human decision."
  @type override_decision :: :approve | :reject

  @typedoc "In-memory ledger: proposal id => override entries."
  @type ledger :: %{optional(reference()) => [map()]}

  @typedoc "Window outcomes."
  @type window_outcome ::
          {:executed, :silence_consent}
          | {:awaiting, :window_open}
          | {:awaiting, :supervisor}
          | {:refused,
             :already_decided
             | :signature_required
             | :invalid_window
             | {:invalid_level, term()}}

  @typedoc "Escalation outcome."
  @type escalation :: {:page, :founder} | :no_escalation

  @doc "Levels that may auto-execute on silence after window expiry."
  @spec silence_eligible_levels() :: [level()]
  def silence_eligible_levels, do: [:autonomous, :consent_by_silence]

  @doc """
  Opens a proposal for attention: `propose/3` with
  `{coordinator_id, decision_card, opts}`. Opts: `:level` (default
  `:supervised`; any other value returns
  `{:error, {:invalid_level, level}}`), `:now` (default
  `System.system_time(:millisecond)`; non-integer values return
  `{:error, :invalid_now}`). The returned proposal has
  `at_least_one_signed: false` (a fresh proposal has no signed decision;
  the ledger is the record of decisions). `propose/3` is pure and writes
  no ledger; use `register/2` to make a proposal visible to
  `escalation_path/2`.

  Cards built by `build_card/3` carry the GPM-floor invariant; raw cards
  are re-checked here via `enforce_gpm_floor_invariant/1` so neither
  constructor path can produce a GPM-floor card without a signature
  option.
  """
  @spec propose(term(), decision_card(), keyword()) ::
          {:ok, proposal()} | {:error, {:invalid_level, term()} | :invalid_now}
  def propose(coordinator_id, card, opts \\ []) when is_map(card) do
    level = Keyword.get(opts, :level, :supervised)
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:millisecond) end)

    cond do
      level not in [:autonomous, :consent_by_silence, :supervised] ->
        {:error, {:invalid_level, level}}

      not is_integer(now) ->
        {:error, :invalid_now}

      true ->
        {:ok,
         %{
           id: make_ref(),
           coordinator_id: coordinator_id,
           card: enforce_gpm_floor_invariant(card),
           level: level,
           at_least_one_signed: false,
           proposed_at: now
         }}
    end
  end

  @doc """
  Sliding-window consent by silence. `{proposal, window_ms, now, ledger}`.

  Returns:

    * `{:refused, :already_decided}` — a human override exists in the
      ledger (checked first); silence never displaces a recorded human
      decision, at any level.
    * `{:refused, :signature_required}` — proposal requires a signature or
      carries a GPM-floor breach; silence can never substitute for a
      signature.
    * `{:refused, :invalid_window}` — `now`, `proposal.proposed_at`, or
      `window_ms` is not an integer, or `window_ms < 0`.
    * `{:awaiting, :supervisor}` — level `:supervised` (never auto-executes).
    * `{:refused, {:invalid_level, level}}` — unknown `proposal.level`.
    * `{:executed, :silence_consent}` — window expired and level allows.
    * `{:awaiting, :window_open}` — window not yet expired.
  """
  @spec consent_by_silence(proposal(), non_neg_integer(), integer(), ledger()) ::
          window_outcome()
  def consent_by_silence(proposal, window_ms, now, ledger \\ %{}) do
    proposed_at = Map.get(proposal, :proposed_at)
    level = Map.get(proposal, :level)
    card = Map.get(proposal, :card)

    cond do
      decided?(ledger, proposal.id) ->
        {:refused, :already_decided}

      requires_signature?(proposal) or gpm_floor_card?(card) ->
        {:refused, :signature_required}

      not (is_integer(now) and is_integer(proposed_at) and is_integer(window_ms) and
               window_ms >= 0) ->
        {:refused, :invalid_window}

      level == :supervised ->
        {:awaiting, :supervisor}

      level not in silence_eligible_levels() ->
        {:refused, {:invalid_level, level}}

      now - proposed_at >= window_ms ->
        {:executed, :silence_consent}

      true ->
        {:awaiting, :window_open}
    end
  end

  @doc """
  Records a human decision against the proposal id in the in-memory
  ledger: `override/4` with `{proposal, actor_signature, decision,
  ledger}`. `decision` is `:approve` | `:reject`. Once recorded, silence
  is short-circuited for that proposal (`consent_by_silence/4` refuses).
  A second decision on the same proposal returns
  `{:refused, :already_decided}`; a card with any `requires_signature`
  option refuses a nil/empty signature with `{:refused, :signature_required}`.
  Opts: `:now` (recorded_at; defaults to `System.monotonic_time/0`).
  """
  @spec override(proposal(), term(), override_decision(), ledger()) ::
          {:ok, ledger(), map()} | {:refused, :already_decided | :signature_required}
  def override(proposal, actor_signature, decision, ledger \\ %{}, opts \\ [])
      when decision in [:approve, :reject] do
    cond do
      decided?(ledger, proposal.id) ->
        {:refused, :already_decided}

      requires_signature?(proposal) and not signed?(actor_signature) ->
        {:refused, :signature_required}

      true ->
        entry = %{
          proposal_id: proposal.id,
          actor_signature: actor_signature,
          decision: decision,
          recorded_at: Keyword.get_lazy(opts, :now, &System.monotonic_time/0)
        }

        prior =
          case Map.fetch(ledger, proposal.id) do
            {:ok, decisions} -> decisions
            :error -> []
          end

        {:ok, Map.put(ledger, proposal.id, [entry | prior]), entry}
    end
  end

  @doc """
  Registers an open (undecided) proposal in the ledger (`id => []`) so
  `escalation_path/2` counts it as unresolved. `propose/3` is pure and does
  not touch any ledger; callers that want escalation to see a proposal call
  this. A registered, undecided proposal is NOT treated as decided by
  `consent_by_silence/4`.
  """
  @spec register(ledger(), proposal()) :: ledger()
  def register(ledger, proposal), do: Map.put_new(ledger, proposal.id, [])

  defp decided?(ledger, id),
    do: ledger |> Map.get(id, []) |> Enum.any?(&(Map.get(&1, :decision) != nil))

  defp requires_signature?(%{card: card}) when is_map(card) do
    options = Map.get(card, :options) || Map.get(card, "options") || []

    gpm_floor_card?(card) or
      (is_list(options) and
         Enum.any?(options, fn opt ->
           is_map(opt) and
             (Map.get(opt, :requires_signature) == true or
                Map.get(opt, "requires_signature") == true)
         end))
  end

  defp requires_signature?(_), do: false

  defp signed?(sig), do: is_binary(sig) and String.trim(sig) != ""

  @doc """
  Escalation path: when the ledger shows `N` or more proposals with no
  human decision (`opts[:unresolved_threshold]`, default 3; non-integer or
  `< 1` values fall back to 3), pages the founder. Typed, with a log
  line. `{ledger, opts}`.
  """
  @spec escalation_path(ledger(), keyword()) :: escalation()
  def escalation_path(ledger, opts \\ []) do
    threshold =
      case Keyword.get(opts, :unresolved_threshold, 3) do
        n when is_integer(n) and n >= 1 -> n
        _ -> 3
      end

    unresolved =
      ledger
      |> Enum.reject(fn {_id, entries} ->
        Enum.any?(entries, &(Map.get(&1, :decision) != nil))
      end)
      |> Map.new()

    if map_size(unresolved) >= threshold do
      Logger.warning(
        "attention_broker: escalation — #{map_size(unresolved)} unresolved proposals; paging founder"
      )

      {:page, :founder}
    else
      :no_escalation
    end
  end

  @doc """
  Pure card constructor integrating the landed stack:
  `build_card/3` with `{ceo_challenge_or_nil, coo_triage_or_nil,
  opts}`. Builds options from the challenge state (demanded evidence /
  retry token) and triage output (routine vs escalation edges).

  GPM-floor law: a card sourced from a GPM-floor breach, or a COO
  triage escalation edge, ALWAYS sets `requires_signature: true` on
  every option — asserted by `enforce_gpm_floor_invariant/1` and by the
  court.
  """
  @spec build_card(term() | nil, term() | nil, keyword()) :: decision_card()
  def build_card(challenge, triage, opts \\ []) do
    gpm_breach? =
      Keyword.get(opts, :gpm_floor_breach, false) == true or gpm_floor_challenge?(challenge) or
        triage_escalation?(triage)

    options =
      build_options(
        [
          {:accept, "accept the challenged claim as evidenced"},
          {:reject, "refuse the claim and re-scope the trade"},
          {:escalate, "route to a human supervisor"}
        ],
        "attention required: ceo challenge and/or coo triage escalation edge",
        requires_signature: gpm_breach?
      )

    %{
      options: options,
      source: source(challenge, triage),
      gpm_floor_breach: gpm_breach?
    }
  end

  @doc """
  Invariant enforcement: if a card is flagged `gpm_floor_breach`, every
  option must (and will be forced to) carry `requires_signature: true`.
  Returns the corrected card. A court asserts the flag-then-force path.
  """
  @spec enforce_gpm_floor_invariant(decision_card()) :: decision_card()
  def enforce_gpm_floor_invariant(card) when is_map(card) do
    if gpm_floor_card?(card) do
      options =
        case Map.get(card, :options) || Map.get(card, "options") do
          list when is_list(list) ->
            Enum.map(list, fn
              opt when is_map(opt) -> Map.put(opt, :requires_signature, true)
              opt -> opt
            end)

          _ ->
            []
        end

      card
      |> Map.put(:gpm_floor_breach, true)
      |> Map.put(:options, options)
    else
      card
    end
  end

  def enforce_gpm_floor_invariant(card), do: card

  # -- Internals ------------------------------------------------------------

  defp gpm_floor_card?(%{gpm_floor_breach: true}), do: true
  defp gpm_floor_card?(%{"gpm_floor_breach" => true}), do: true
  defp gpm_floor_card?(%{source: :gpm_floor}), do: true
  defp gpm_floor_card?(_), do: false

  defp gpm_floor_challenge?(%{code: code}) when code in [:gpm_floor, :gpm_breach, :monkey_math],
    do: true

  defp gpm_floor_challenge?(_), do: false

  defp triage_escalation?(nil), do: false
  defp triage_escalation?({[], []}), do: false
  defp triage_escalation?({_routine, [_ | _] = _edges}), do: true
  defp triage_escalation?(_), do: false

  defp build_options(summaries, consequence, opts)
       when is_list(summaries) and is_binary(consequence) do
    Enum.map(summaries, fn {id, summary} ->
      %{
        option_id: id,
        summary: summary,
        consequence: consequence,
        requires_signature: Keyword.get(opts, :requires_signature, false)
      }
    end)
  end

  defp source(nil, triage), do: if(triage, do: :coo_triage, else: :manual)
  defp source(challenge, _triage), do: if(challenge, do: :ceo_challenge, else: :manual)
end
