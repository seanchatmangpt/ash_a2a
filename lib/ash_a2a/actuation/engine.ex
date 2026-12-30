# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Actuation.Engine do
  @moduledoc """
  Sovereign Actuation Engine — integrity, attestation, authority, settlement.

  Pipeline per `submit/3`:

    0. options — `:adapter`, `:attestation_opts`, `:authorizer`, `:ledger`
       validated; invalid → `{:refused, {:invalid_option, key}}`.
    1. ledger — a ticket id already settled is refused as
       `{:refused, :already_settled}` BEFORE any adapter dispatch, so the
       external effect never runs twice.
    2. integrity — recompute the ticket digest via
       `AshA2A.Actuation.Ticket.Mint.digest/1`; mismatch →
       `{:refused, :tampered_ticket}` before any adapter call.
    3. attestation — `AshA2A.Attestation.Gate.verify_enclave/2` over
       `actor_context.attestation = {device_token, nonce}`, then
       `Gate.verify_freshness/2` on the claims. The nonce is bound to the
       ticket id at settlement; a nonce already bound to a settled ticket in
       the ledger is refused as `{:refused, :replayed_nonce}`.
    4. authority — a pluggable `authorizer` fun gates dispatch; default
       **DenyAll** (`deny_all/2`). `pep_authorizer/1` adapts
       `AshA2A.Authority.PEP.assert_standing/4` (actor = `ticket.issued_by`,
       scope = `ticket.action_iri`). Non-`{:ok, grant}` returns (or
       raise/throw/exit) are logged and refused with the failure reason
       preserved rather than swallowed into bare `:unauthorized`.
    5. dispatch — `AshA2A.Actuation.Adapter.execute`; raise/throw/exit or a
       non-conforming return → `{:refused, {:adapter_error, _}}`.
    6. settlement — receipt recorded in the ledger. A settlement refusal after
       dispatch is `{:refused, {:settlement_failed, reason, :effect_ran}}`.

  `settle/3` re-verifies ticket integrity and is pure: returns a NEW ledger.
  Because `ledger` is a pure in-memory map, concurrent `submit/3` calls given the
  same `ledger` snapshot are non-atomic and can double-actuate unless callers
  serialize access and thread the returned `ledger'`. `settle/3` keeps its
  3-arity signature for caller compatibility and therefore records `nonce: nil`.

  ## Examples

      iex> AshA2A.Actuation.Engine.deny_all(nil, %{})
      {:refused, :unauthorized}

      iex> ticket =
      ...>   AshA2A.Actuation.Ticket.Mint.ticket(
      ...>     %{action_iri: "urn:x", payload: 1, issued_by: "a",
      ...>       correlation: %{run_id: 1, step_ref: 2}},
      ...>     issued_at: 1)
      iex> AshA2A.Actuation.Engine.settlement(%{}, ticket)
      {:error, :not_found}
  """

  alias AshA2A.Actuation.Ticket
  alias AshA2A.Attestation.Gate
  alias AshA2A.Authority.PEP
  alias AshA2A.V27Membrane

  require Logger

  defmodule Settlement do
    @moduledoc """
    Typed settlement record stored in the actuation engine's ledger.
    """

    @enforce_keys [:ticket_id, :nonce, :receipt, :receipt_digest, :settled_at]
    defstruct [:ticket_id, :nonce, :receipt, :receipt_digest, :settled_at]

    @type t :: %__MODULE__{
            ticket_id: String.t(),
            nonce: String.t() | nil,
            receipt: map(),
            receipt_digest: String.t(),
            settled_at: integer()
          }
  end

  @typedoc """
  In-memory settlement ledger: ticket id -> `%Settlement{}` record.
  """
  @type ledger :: %{optional(String.t()) => Settlement.t()}

  @type refusal ::
          {:refused,
           :tampered_ticket
           | :unattested
           | :unauthorized
           | {:unauthorized, term()}
           | :already_settled
           | :replayed_nonce
           | :invalid_receipt_digest
           | :stale
           | :clock_skew
           | :malformed_token
           | {:invalid_option, atom()}
           | {:v27_membrane, map()}
           | {:adapter_error, term()}
           | {:settlement_failed, term(), :effect_ran}
           | term()}

  @doc """
  Default authorizer (DenyAll): every actuation refused without an explicit
  grant. Replaced via `opts[:authorizer]`.
  """
  @spec deny_all(Ticket.t(), map()) :: {:ok, map()} | {:refused, :unauthorized}
  def deny_all(_ticket, _actor_context), do: {:refused, :unauthorized}

  @doc """
  Build an authorizer backed by `AshA2A.Authority.PEP.assert_standing/4`.
  `pep_opts` (e.g. `source: MySource`) go to the PEP; the PEP default source
  refuses everything.
  """
  @spec pep_authorizer(keyword()) ::
          (Ticket.t(), map() -> {:ok, map()} | {:refused, {:unauthorized, term()}})
  def pep_authorizer(pep_opts \\ []) do
    fn %Ticket{} = ticket, ctx ->
      case PEP.assert_standing(ticket.issued_by, ticket.action_iri, ctx, pep_opts) do
        :ok ->
          {:ok, %{role: :pep, actor: ticket.issued_by, scope: ticket.action_iri}}

        {:refused, :insufficient_authority, detail} ->
          Logger.warning(
            "Actuation.Engine PEP refused actor=#{inspect(ticket.issued_by, limit: 5, printable_limit: 64)} action=#{inspect(ticket.action_iri, limit: 5, printable_limit: 64)} detail=#{inspect(detail, limit: 5, printable_limit: 64)}"
          )

          {:refused, {:unauthorized, {:insufficient_authority, detail}}}

        other ->
          Logger.warning(
            "Actuation.Engine PEP unexpected return actor=#{inspect(ticket.issued_by, limit: 5, printable_limit: 64)} action=#{inspect(ticket.action_iri, limit: 5, printable_limit: 64)} return=#{inspect(other, limit: 5, printable_limit: 64)}"
          )

          {:refused, {:unauthorized, {:unexpected_pep_return, other}}}
      end
    end
  end

  @doc """
  Submit an obligation ticket for actuation.

  Required opts:

    * `:adapter` — module implementing `AshA2A.Actuation.Adapter`, or a
      `(ticket, ctx) -> {:ok, receipt} | {:error, reason}` fun
    * `:attestation_opts` — keyword forwarded to `Attestation.Gate`
      (must carry the verification `:key`; `:max_staleness_sec`/`:now` are
      used for freshness)

  Optional opts:

    * `:authorizer` — `(ticket, actor_context) -> {:ok, grant}`; default
      `&deny_all/2`. `actor_context` carries `:attestation_claims`.
    * `:ledger` — settlement ledger map (default `%{}`)
    * `:v27_envelope` — optional `AshA2A.V27Membrane` envelope map. When
      present, `V27Membrane.admit_v27_envelope/2` runs fail-closed before
      authorization and dispatch, attaching `:v27_receipt` and `:v27_state`
      to the adapter `ctx`.
    * `:v27_state` — optional membrane state map threaded into
      `V27Membrane.admit_v27_envelope/2` when `:v27_envelope` is provided
      (default `%{}`).

  The adapter ctx is `%{actor_context:, grant:, attestation_claims:, ticket_id:}`
  (plus `:v27_receipt` and `:v27_state` when `:v27_envelope` is admitted).
  Returns `{:ok, receipt, ledger'}` or a typed `{:refused, reason}`.
  Failed submissions never touch the ledger.
  """
  @spec submit(Ticket.t(), map(), Keyword.t()) ::
          {:ok, map(), ledger()} | refusal()
  def submit(%Ticket{} = ticket, actor_context, opts)
      when is_map(actor_context) and is_list(opts) do
    with {:ok, adapter} <- fetch_adapter(opts),
         {:ok, attestation_opts} <- fetch_attestation_opts(opts),
         {:ok, authorizer} <- fetch_authorizer(opts),
         {:ok, ledger} <- fetch_ledger(opts),
         :ok <- not_settled(ledger, ticket),
         :ok <- integrity(ticket),
         {:ok, claims, nonce} <- attestation(actor_context, attestation_opts),
         :ok <- fresh_nonce(ledger, nonce),
         {:ok, v27_ctx} <- check_v27_membrane(opts),
         auth_ctx = Map.put(actor_context, :attestation_claims, claims),
         {:ok, grant} <- authorize(authorizer, ticket, auth_ctx) do
      ctx =
        %{
          actor_context: actor_context,
          grant: grant,
          attestation_claims: claims,
          ticket_id: ticket.id
        }
        |> Map.merge(v27_ctx)

      dispatch_and_settle(adapter, ticket, ctx, ledger, nonce)
    end
  end

  @doc """
  Record an adapter receipt against a ticket in the (pure, in-memory)
  ledger. Re-verifies ticket integrity; double settlement for the same
  ticket id is refused.

  Because `ledger` is a pure map, `settle/3` does not synchronize concurrent
  updates across shared snapshots. It preserves its 3-arity signature for
  caller compatibility and records `nonce: nil` (no nonce-replay binding).
  """
  @spec settle(ledger(), Ticket.t(), map()) ::
          {:ok, ledger()}
          | {:refused, :already_settled | :tampered_ticket | :invalid_receipt_digest}
  def settle(ledger, %Ticket{} = ticket, receipt) when is_map(ledger) and is_map(receipt) do
    with :ok <- integrity(ticket), do: do_settle(ledger, ticket, receipt, nil)
  end

  @doc "Fetch a settlement record from the ledger."
  @spec settlement(ledger(), Ticket.t()) :: {:ok, Settlement.t()} | {:error, :not_found}
  def settlement(ledger, %Ticket{} = ticket) do
    case Map.fetch(ledger, ticket.id) do
      {:ok, record} -> {:ok, record}
      :error -> {:error, :not_found}
    end
  end

  @sha512_digest_regex ~r/\Asha512:[0-9a-f]{128}\z/

  @doc """
  Returns `true` when `digest` is a 135-character ABI v2 `"sha512:"` digest
  (7-char prefix plus 128 lowercase hex characters).
  """
  @spec valid_receipt_digest?(term()) :: boolean()
  def valid_receipt_digest?(digest) when is_binary(digest) do
    byte_size(digest) == 135 and Regex.match?(@sha512_digest_regex, digest)
  end

  def valid_receipt_digest?(_), do: false

  @doc """
  Verifies fail-closed that a receipt digest, receipt map (if carrying an
  embedded `:receipt_digest` or `"receipt_digest"`), or `%Settlement{}` uses a
  valid 135-char ABI v2 `"sha512:"` digest matching the canonical receipt.
  """
  @spec verify_receipt_digest(Settlement.t() | map() | term()) ::
          :ok | {:refused, :invalid_receipt_digest}
  def verify_receipt_digest(%Settlement{receipt: receipt, receipt_digest: digest}) do
    expected = receipt_digest(receipt)

    if valid_receipt_digest?(digest) and
         :crypto.hash_equals(expected, digest) and
         verify_embedded_receipt_digest(receipt) == :ok do
      :ok
    else
      {:refused, :invalid_receipt_digest}
    end
  end

  def verify_receipt_digest(receipt) when is_map(receipt) do
    verify_embedded_receipt_digest(receipt)
  end

  def verify_receipt_digest(digest) when is_binary(digest) do
    if valid_receipt_digest?(digest), do: :ok, else: {:refused, :invalid_receipt_digest}
  end

  def verify_receipt_digest(_), do: {:refused, :invalid_receipt_digest}

  # -- internals ---------------------------------------------------------

  defp dispatch_and_settle(adapter, ticket, ctx, ledger, nonce) do
    with {:ok, receipt} <- dispatch(adapter, ticket, ctx) do
      case do_settle(ledger, ticket, receipt, nonce) do
        {:ok, ledger2} -> {:ok, receipt, ledger2}
        {:refused, reason} -> {:refused, {:settlement_failed, reason, :effect_ran}}
      end
    end
  end

  defp do_settle(ledger, ticket, receipt, nonce) do
    with :ok <- verify_embedded_receipt_digest(receipt) do
      if Map.has_key?(ledger, ticket.id) do
        {:refused, :already_settled}
      else
        record = %Settlement{
          ticket_id: ticket.id,
          nonce: nonce,
          receipt: receipt,
          receipt_digest: receipt_digest(receipt),
          settled_at: System.system_time(:second)
        }

        {:ok, Map.put(ledger, ticket.id, record)}
      end
    end
  end

  defp verify_embedded_receipt_digest(receipt) when is_map(receipt) do
    with :ok <- check_optional_digest_key(receipt, :receipt_digest),
         :ok <- check_optional_digest_key(receipt, "receipt_digest") do
      :ok
    end
  end

  defp check_optional_digest_key(receipt, key) do
    case Map.fetch(receipt, key) do
      :error ->
        :ok

      {:ok, digest} ->
        if valid_receipt_digest?(digest), do: :ok, else: {:refused, :invalid_receipt_digest}
    end
  end

  defp receipt_digest(receipt) do
    payload = :erlang.term_to_binary(receipt, [:deterministic])
    "sha512:" <> Base.encode16(:crypto.hash(:sha512, payload), case: :lower)
  end

  defp fetch_adapter(opts) do
    case Keyword.get(opts, :adapter) do
      f when is_function(f, 2) ->
        {:ok, f}

      m when is_atom(m) and not is_nil(m) ->
        if Code.ensure_loaded?(m) and function_exported?(m, :execute, 2),
          do: {:ok, &m.execute/2},
          else: {:refused, {:invalid_option, :adapter}}

      _ ->
        {:refused, {:invalid_option, :adapter}}
    end
  end

  defp fetch_attestation_opts(opts) do
    case Keyword.get(opts, :attestation_opts) do
      o when is_list(o) ->
        if Keyword.keyword?(o) and Keyword.get(o, :key) != nil,
          do: {:ok, o},
          else: {:refused, {:invalid_option, :attestation_opts}}

      _ ->
        {:refused, {:invalid_option, :attestation_opts}}
    end
  end

  defp fetch_authorizer(opts) do
    case Keyword.get(opts, :authorizer, &deny_all/2) do
      f when is_function(f, 2) -> {:ok, f}
      _ -> {:refused, {:invalid_option, :authorizer}}
    end
  end

  defp fetch_ledger(opts) do
    case Keyword.get(opts, :ledger, %{}) do
      l when is_map(l) -> {:ok, l}
      _ -> {:refused, {:invalid_option, :ledger}}
    end
  end

  defp not_settled(ledger, ticket) do
    if Map.has_key?(ledger, ticket.id), do: {:refused, :already_settled}, else: :ok
  end

  defp integrity(ticket) do
    expected = Ticket.Mint.digest(ticket)
    actual = ticket.id

    if is_binary(expected) and is_binary(actual) and byte_size(expected) == byte_size(actual) and
         :crypto.hash_equals(expected, actual),
       do: :ok,
       else: {:refused, :tampered_ticket}
  end

  defp attestation(actor_context, opts) do
    case Map.get(actor_context, :attestation) do
      {device_token, nonce}
      when is_binary(device_token) and device_token != "" and is_binary(nonce) and nonce != "" ->
        with {:ok, claims} <- Gate.verify_enclave({device_token, nonce}, opts),
             :ok <- Gate.verify_freshness(claims, Keyword.take(opts, [:max_staleness_sec, :now])) do
          {:ok, claims, nonce}
        else
          {:refused, _} = refused -> refused
        end

      _ ->
        {:refused, :unattested}
    end
  end

  defp fresh_nonce(ledger, nonce) do
    if Enum.any?(ledger, fn {_id, rec} -> is_map(rec) and Map.get(rec, :nonce) == nonce end),
      do: {:refused, :replayed_nonce},
      else: :ok
  end

  defp check_v27_membrane(opts) do
    case Keyword.fetch(opts, :v27_envelope) do
      :error ->
        {:ok, %{}}

      {:ok, envelope} ->
        v27_state = Keyword.get(opts, :v27_state, %{})

        case V27Membrane.admit_v27_envelope(envelope, v27_state) do
          {:ok, receipt, next_state} ->
            {:ok, %{v27_receipt: receipt, v27_state: next_state}}

          {:error, refusal} ->
            Logger.warning(
              "Actuation.Engine V27Membrane refused code=#{inspect(Map.get(refusal, :code))} stage=#{inspect(Map.get(refusal, :stage))}"
            )

            {:refused, {:v27_membrane, refusal}}
        end
    end
  end

  defp authorize(authorizer, ticket, ctx) do
    case authorizer.(ticket, ctx) do
      {:ok, grant} ->
        {:ok, grant}

      {:refused, reason} = refused ->
        Logger.warning(
          "Actuation.Engine authorization refused ticket_id=#{inspect(ticket.id)} reason=#{inspect(reason, limit: 5, printable_limit: 64)}"
        )

        refused

      {:refused, reason, detail} ->
        Logger.warning(
          "Actuation.Engine authorization refused ticket_id=#{inspect(ticket.id)} reason=#{inspect(reason, limit: 5, printable_limit: 64)} detail=#{inspect(detail, limit: 5, printable_limit: 64)}"
        )

        {:refused, {:unauthorized, {reason, detail}}}

      {:error, reason} ->
        Logger.warning(
          "Actuation.Engine authorizer error ticket_id=#{inspect(ticket.id)} reason=#{inspect(reason, limit: 5, printable_limit: 64)}"
        )

        {:refused, {:unauthorized, reason}}

      other ->
        Logger.warning(
          "Actuation.Engine authorizer unexpected return ticket_id=#{inspect(ticket.id)} return=#{inspect(other, limit: 5, printable_limit: 64)}"
        )

        {:refused, {:unauthorized, {:invalid_return, other}}}
    end
  rescue
    e ->
      Logger.warning(
        "Actuation.Engine authorizer raised ticket_id=#{inspect(ticket.id)} error=#{inspect(e.__struct__)} message=#{inspect(Exception.message(e), limit: 5, printable_limit: 128)}"
      )

      {:refused, {:unauthorized, {:raised, e}}}
  catch
    kind, reason ->
      Logger.warning(
        "Actuation.Engine authorizer caught ticket_id=#{inspect(ticket.id)} kind=#{inspect(kind)} reason=#{inspect(reason, limit: 5, printable_limit: 64)}"
      )

      {:refused, {:unauthorized, {kind, reason}}}
  end

  defp dispatch(adapter, ticket, ctx) do
    case adapter.(ticket, ctx) do
      {:ok, receipt} when is_map(receipt) -> {:ok, receipt}
      {:error, reason} -> {:refused, {:adapter_error, reason}}
      other -> {:refused, {:adapter_error, {:invalid_return, other}}}
    end
  rescue
    e -> {:refused, {:adapter_error, {:raised, e}}}
  catch
    kind, reason -> {:refused, {:adapter_error, {kind, reason}}}
  end
end
