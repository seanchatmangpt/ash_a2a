# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Enterprise.Pipeline do
  @moduledoc """
  The ARD v26.10.4 §2 inbound execution pipeline: one configurable, ordered
  plug composing the landed enterprise gates around any existing ash_a2a
  transport plug (mounted before it, via `:inner`). The pipeline *wires* the
  gates; it never modifies them.

  Fixed order (ARD §2): SVID validation -> AuthZEN DecisionGate (incl.
  monotonic narrowing for delegated tasks) -> DLPFilter inbound ->
  DataResidency -> FinOps budget gate -> dispatch (inner plug) -> DLPFilter
  outbound -> CMEK envelope -> Affidavit receipt -> OcelForwarder.

  Fail-closed: any enabled stage's refusal halts with THAT stage's typed
  wire error; later stages and dispatch never run. No enabled stage is
  silently skipped (a missing budget-gate module refuses 503; an unavailable
  affidavit engine refuses the response 500; a KMS-less CMEK stage refuses
  the response with the KeyManager's typed refusal). The order is
  structural — config toggles stages, never reorders them. Disabled stages
  pass through untouched.

  Each stage key takes `false`/absent (off), `true` (on with defaults), or
  its options; `config :ash_a2a, AshA2A.Enterprise.Pipeline, svid: [...],
  ...` is the fallback (plug opts win).

  Stage options:

    * `:inner` — `{plug, opts}` or module (default `AshA2A.A2ATransport.Plug`
      with remaining opts forwarded).
    * `:svid` — `AshA2A.SPIFFE.SvidValidator` opts (`:trust_domain`,
      `:bundle_source`, `:assign`); the real plug answers its own 401s.
    * `:authzen` — requires `:client` (`AshA2A.AuthZEN.Client`); optional
      `:expected_pdp` (default: the client metadata's policy_decision_point)
      and `:principal` (a `conn -> binary | nil` resolver; default: the
      `:spiffe_identity` assign stamped by the SVID stage).
    * `:dlp` — `AshA2A.Security.DLPFilter` opts; drives both directions.
    * `:residency` — `AshA2A.Security.DataResidency.admit/2` opts.
    * `:budget` — `[store: AshA2A.FinOps.BudgetStore, estimated_tokens: n]`
      (the landed FR-05 gate: `AshA2A.FinOps.BudgetEnforcer.authorize/3`
      over the request view `params ∪ request headers`) or `{module, opts}`
      implementing `check(params, opts) :: :ok | {:error, code, detail}`.
    * `:cmek` — `AshA2A.Security.KeyManager.encrypt/2` opts; requires
      `config :ash_a2a, :cmek_kms_client` — fail-closed when absent.
    * `:affidavit` — no options; refuses the response fail-closed when the
      `AshAffidavit` engine is unavailable.
    * `:ocel` — attaches `AshA2A.Telemetry.OcelForwarder` at init so real
      dispatch telemetry forwards to `config :ash_a2a, :ocel_ingest_url`.

  Wire shape: requests without JSON-RPC params (e.g. GET agent card) pass
  the authzen/residency/budget stages. Outbound stages run in a
  before-send hook on 2xx JSON responses (DLP outbound also on non-2xx
  JSON); a refused outbound stage REPLACES the response with its typed 500.
  The request body is read once, DLP-rewritten, and re-served to the inner
  plug through an adapter shim, so dispatch sees tokenized params.

  Telemetry: `[:ash_a2a, :enterprise, :pipeline, :completed]`
  `%{duration_ns}, %{stages, dlp_findings, cmek, affidavit}` and
  `[:ash_a2a, :enterprise, :pipeline, :refused]` `%{duration_ns},
  %{stage, code}`.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias AshA2A.AuthZEN.{Client, DecisionGate, Monotonic, PolicyEvidence, Types}
  alias AshA2A.C2.PreparedEffect
  alias AshA2A.Evidence.Affidavit
  alias AshA2A.Security.{DataResidency, DLPFilter, KeyManager}
  alias AshA2A.SPIFFE.SvidValidator
  alias AshA2A.Telemetry.OcelForwarder

  @pipeline_keys [:inner, :svid, :authzen, :dlp, :residency, :budget, :cmek, :affidavit, :ocel]
  @assign :ash_a2a_enterprise
  @affidavit_header "x-a2a-affidavit-digest"
  @max_body 64_000_000
  @inbound_order [:svid, :authzen, :dlp, :residency, :budget]
  @message_rpc_methods ["message/send", "message/stream", "SendMessage", "SendStreamingMessage"]

  # -- plug callbacks -----------------------------------------------------------

  @impl Plug
  def init(opts) when is_list(opts) do
    app = Application.get_env(:ash_a2a, __MODULE__, [])

    # The OcelForwarder is wired at init, not per request: real dispatch
    # telemetry fires inside the inner plug, BEFORE any before-send hook of
    # the same request could attach it.
    ocel = kw_cfg(value(:ocel, opts, app))
    if ocel, do: :ok = OcelForwarder.attach!()

    %{
      svid: svid_cfg(value(:svid, opts, app)),
      authzen: authzen_cfg(value(:authzen, opts, app)),
      dlp: kw_cfg(value(:dlp, opts, app)),
      residency: kw_cfg(value(:residency, opts, app)),
      budget: budget_cfg(value(:budget, opts, app)),
      cmek: kw_cfg(value(:cmek, opts, app)),
      affidavit: kw_cfg(value(:affidavit, opts, app)),
      ocel: ocel,
      inner: inner_cfg(opts)
    }
  end

  def init(other) do
    raise ArgumentError,
          "AshA2A.Enterprise.Pipeline.init expects a keyword list, got #{inspect(other)}"
  end

  @impl Plug
  def call(conn, cfg) do
    started = System.monotonic_time()

    case collect_request(conn) do
      {:refuse, status, body} ->
        emit_refused(started, :pipeline, body["error"])
        refuse(conn, status, body)

      {conn, request} ->
        case inbound(conn, request, cfg) do
          {:answered, conn} ->
            conn

          {:refuse, stage, status, body} ->
            emit_refused(started, stage, body["error"])
            refuse(conn, status, body)

          {:cont, conn, ctx} ->
            conn
            |> register_before_send(fn c -> finish(c, ctx, cfg, started) end)
            |> call_inner(cfg.inner)
        end
    end
  end

  defp call_inner(conn, {mod, state}), do: mod.call(conn, state)

  # -- stage configuration --------------------------------------------------------

  defp value(key, opts, app) do
    case Keyword.fetch(opts, key) do
      {:ok, v} -> v
      :error -> Keyword.get(app, key, false)
    end
  end

  defp svid_cfg(false), do: nil
  defp svid_cfg(nil), do: nil
  defp svid_cfg(true), do: svid_cfg([])

  defp svid_cfg(opts) when is_list(opts), do: %{validator: SvidValidator.init(opts)}
  defp svid_cfg(other), do: bad_stage!(:svid, other)

  defp authzen_cfg(false), do: nil
  defp authzen_cfg(nil), do: nil
  defp authzen_cfg(true), do: raise(ArgumentError, "authzen stage requires :client")

  defp authzen_cfg(opts) when is_list(opts) do
    client = Keyword.fetch!(opts, :client)

    unless match?(%Client{}, client) do
      raise ArgumentError,
            "authzen stage :client must be an AshA2A.AuthZEN.Client, got #{inspect(client)}"
    end

    delegation_verifier = Keyword.get(opts, :delegation_verifier)

    unless is_nil(delegation_verifier) or is_function(delegation_verifier, 1) or
             is_function(delegation_verifier, 2) do
      raise ArgumentError,
            "authzen stage :delegation_verifier must be a 1- or 2-arity function, got #{inspect(delegation_verifier)}"
    end

    %{
      client: client,
      expected_pdp: Keyword.get(opts, :expected_pdp, client.metadata.policy_decision_point),
      principal: Keyword.get(opts, :principal),
      delegation_verifier: delegation_verifier
    }
  end

  defp authzen_cfg(other), do: bad_stage!(:authzen, other)

  defp kw_cfg(false), do: nil
  defp kw_cfg(nil), do: nil
  defp kw_cfg(true), do: []

  defp kw_cfg(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      opts
    else
      raise ArgumentError,
            "AshA2A.Enterprise.Pipeline stage expects a boolean or keyword list"
    end
  end

  defp kw_cfg(_other) do
    raise ArgumentError,
          "AshA2A.Enterprise.Pipeline stage expects a boolean or keyword list"
  end

  defp budget_cfg(false), do: nil
  defp budget_cfg(nil), do: nil

  defp budget_cfg(true) do
    raise ArgumentError, "budget stage requires :store or {module, opts}"
  end

  defp budget_cfg(opts) when is_list(opts) do
    unless Keyword.has_key?(opts, :store) do
      raise ArgumentError,
            "budget stage keyword config requires :store (AshA2A.FinOps.BudgetStore)"
    end

    {:finops, opts}
  end

  defp budget_cfg(mod) when is_atom(mod), do: {mod, []}
  defp budget_cfg({mod, opts}) when is_atom(mod) and is_list(opts), do: {mod, opts}
  defp budget_cfg(other), do: bad_stage!(:budget, other)

  # NOTE: the default inner plug is built from the remaining `opts`. Callers
  # must pass `:authorize_task` in `opts` (e.g. `authorize_task: :allow_all`);
  # when omitted the seam resolves to `:deny` and task operations are denied.
  defp inner_cfg(opts) do
    case Keyword.get(opts, :inner) do
      nil ->
        {AshA2A.A2ATransport.Plug,
         AshA2A.A2ATransport.Plug.init(Keyword.drop(opts, @pipeline_keys))}

      {mod, inner_opts} when is_atom(mod) ->
        {mod, mod.init(inner_opts)}

      mod when is_atom(mod) ->
        {mod, mod.init([])}
    end
  end

  defp bad_stage!(stage, other) do
    raise ArgumentError,
          "AshA2A.Enterprise.Pipeline stage #{inspect(stage)}: bad configuration #{inspect(other)}"
  end

  # -- request collection ---------------------------------------------------------

  defp collect_request(conn) do
    cond do
      conn.method != "POST" ->
        {conn, %{envelope: nil, params: nil, method: conn.method}}

      match?(%Plug.Conn.Unfetched{}, conn.body_params) ->
        case read_bounded(conn) do
          {:ok, body, conn} ->
            case safe_json_decode(body) do
              {:ok, list} when is_list(list) ->
                batch_refusal()

              {:ok, %{"_json" => list}} when is_list(list) ->
                batch_refusal()

              {:ok, %{} = envelope} ->
                {serve(conn, body),
                 %{
                   envelope: envelope,
                   params: envelope["params"],
                   body: body,
                   method: conn.method
                 }}

              _ ->
                # Undecodable: re-serve the original bytes; the inner
                # transport answers the canonical -32700 parse error.
                {serve(conn, body),
                 %{envelope: nil, params: nil, body: body, method: conn.method}}
            end

          {:error, :body_too_large} ->
            {:refuse, 413,
             %{
               "error" => "refused_pipeline_body_too_large",
               "stage" => "pipeline",
               "detail" => "request body exceeds #{@max_body} bytes; refusing fail-closed"
             }}

          {:error, {:unreadable, reason}} ->
            {:refuse, 400,
             %{
               "error" => "refused_pipeline_body_unreadable",
               "stage" => "pipeline",
               "detail" => inspect(reason)
             }}
        end

      :else ->
        # An upstream parser already decoded the body.
        case conn.body_params do
          list when is_list(list) ->
            batch_refusal()

          %{"_json" => list} when is_list(list) ->
            batch_refusal()

          %{} = envelope ->
            {conn,
             %{
               envelope: envelope,
               params: Map.get(envelope, "params"),
               body: nil,
               method: conn.method
             }}

          _ ->
            {conn, %{envelope: nil, params: nil, body: nil, method: conn.method}}
        end
    end
  end

  defp batch_refusal do
    {:refuse, 400,
     %{
       "error" => "refused_pipeline_batch_unsupported",
       "stage" => "pipeline",
       "detail" => "JSON-RPC batch arrays are not supported; refusing fail-closed"
     }}
  end

  defp read_bounded(conn, acc \\ "", size \\ 0) do
    case read_body(conn, length: 1_000_000, read_length: 64_000) do
      {:ok, chunk, conn} ->
        if size + byte_size(chunk) <= @max_body do
          {:ok, acc <> chunk, conn}
        else
          {:error, :body_too_large}
        end

      {:more, chunk, conn} ->
        if size + byte_size(chunk) > @max_body do
          {:error, :body_too_large}
        else
          read_bounded(conn, acc <> chunk, size + byte_size(chunk))
        end

      {:error, reason} ->
        # Fail-closed: a body we cannot fully read is a refusal, not a pass.
        {:error, {:unreadable, reason}}
    end
  end

  defp serve(conn, body) do
    %{conn | adapter: __MODULE__.BodyAdapter.init(conn.adapter, body)}
  end

  # -- inbound chain ---------------------------------------------------------------

  defp inbound(conn, request, cfg) do
    ctx = %{request: request, trace: [], findings: [], authzen: nil, residency: nil, budget: nil}

    Enum.reduce_while(@inbound_order, {:cont, conn, ctx}, fn stage, {:cont, conn, ctx} ->
      case run_stage(stage, conn, ctx, cfg) do
        {:cont, conn, ctx} -> {:cont, {:cont, conn, ctx}}
        {:answered, conn} -> {:halt, {:answered, conn}}
        {:refuse, status, body} -> {:halt, {:refuse, stage, status, body}}
      end
    end)
  end

  # SVID is the only stage that receives (and may answer) the conn.
  defp run_stage(:svid, conn, ctx, %{svid: nil}), do: {:cont, conn, ctx}

  defp run_stage(:svid, conn, ctx, %{svid: %{validator: validator}}) do
    case SvidValidator.call(conn, validator) do
      %{halted: true} = answered -> {:answered, answered}
      conn -> {:cont, conn, ctx}
    end
  end

  defp run_stage(:authzen, conn, ctx, %{authzen: nil}), do: {:cont, conn, ctx}

  defp run_stage(:authzen, conn, ctx, %{authzen: authzen_cfg} = cfg) do
    case authorize(conn, ctx.request, Map.put(authzen_cfg, :svid_assign, svid_assign(cfg))) do
      {:cont, info} -> {:cont, conn, %{ctx | authzen: info}}
      {:refuse, status, body} -> {:refuse, status, body}
    end
  end

  defp svid_assign(%{svid: %{validator: %{assign: assign}}})
       when is_atom(assign) and not is_nil(assign),
       do: assign

  defp svid_assign(_), do: nil

  # DLP may rewrite the conn (tokenized body re-served to the inner plug).
  defp run_stage(:dlp, conn, ctx, %{dlp: nil}), do: {:cont, conn, ctx}

  defp run_stage(:dlp, conn, ctx, %{dlp: dlp_opts}) do
    {conn, findings} = dlp_inbound(conn, ctx.request, dlp_opts)
    {:cont, conn, %{ctx | findings: findings}}
  end

  defp run_stage(:residency, conn, ctx, %{residency: nil}), do: {:cont, conn, ctx}

  defp run_stage(:residency, conn, ctx, %{residency: opts}) do
    workload = ctx.request.params || %{}

    case DataResidency.admit(workload, opts) do
      {:ok, _pass} ->
        {:cont, conn, %{ctx | residency: DataResidency.receipt(workload, opts)}}

      {:error, code, detail} ->
        {:refuse, 403, stage_refusal(:residency, code, detail)}
    end
  end

  defp run_stage(:budget, conn, ctx, %{budget: nil}), do: {:cont, conn, ctx}

  defp run_stage(:budget, conn, ctx, %{budget: cfg}) do
    if ctx.request.method != "POST" do
      {:cont, conn, ctx}
    else
      params = if is_map(ctx.request.params), do: ctx.request.params, else: %{}

      case budget_check(cfg, conn, params) do
        {:cont, info} -> {:cont, conn, %{ctx | budget: info}}
        {:refuse, status, body} -> {:refuse, status, body}
      end
    end
  end

  # -- authzen ----------------------------------------------------------------------

  defp authorize(_conn, %{method: method}, _cfg) when method != "POST", do: {:cont, nil}

  defp authorize(conn, request, cfg) do
    case request.params do
      params when (is_map(params) and not is_struct(params)) or is_nil(params) ->
        normalized = params || %{}

        with {:ok, principal} <- principal(conn, cfg),
             {:cont, info} <- evaluate_and_admit(principal, request, normalized, cfg) do
          {:cont, info}
        end

      other ->
        {:refuse, 400,
         authzen_refusal(
           "invalid_params",
           "JSON-RPC params must be a map, got #{inspect(other)}"
         )}
    end
  end

  defp evaluate_and_admit(principal, request, params, cfg) do
    with {:ok, metadata} <- extract_metadata(params),
         {:ok, capability} <- resolve_capability(metadata, params, request),
         {:ok, chain} <- delegation_chain(metadata, principal, cfg) do
      resource_id = resource_id(params)
      effect = PreparedEffect.new(principal, capability, resource_id, params)

      context =
        metadata
        |> Map.drop(["delegation"])
        |> Map.put("method", request.method)

      case evaluate(cfg, principal, capability, resource_id, context) do
        {:ok, decision} ->
          admit(cfg, principal, capability, resource_id, effect, decision, chain)

        {:error, reason} ->
          {:refuse, 403, pdp_refusal(reason)}
      end
    end
  end

  defp extract_metadata(params) do
    case Map.get(params, "metadata") do
      nil ->
        {:ok, %{}}

      meta when is_map(meta) and not is_struct(meta) ->
        {:ok, meta}

      other ->
        {:refuse, 400,
         authzen_refusal("invalid_params", "params.metadata must be a map, got #{inspect(other)}")}
    end
  end

  defp resolve_capability(metadata, params, request) do
    if message_rpc?(request) do
      resolve_message_capability(metadata, params, request)
    else
      {:ok, capability(request)}
    end
  end

  defp resolve_message_capability(metadata, params, request) do
    meta_skill = Map.get(metadata, "skill")
    msg_skill = message_skill(params)

    cond do
      not is_nil(meta_skill) and not is_binary(meta_skill) ->
        {:refuse, 400,
         authzen_refusal(
           "invalid_params",
           "params.metadata.skill must be a string, got #{inspect(meta_skill)}"
         )}

      is_binary(meta_skill) and String.trim(meta_skill) == "" ->
        {:refuse, 400,
         authzen_refusal("invalid_params", "params.metadata.skill must be a non-empty string")}

      is_binary(msg_skill) and String.trim(msg_skill) == "" ->
        {:refuse, 400,
         authzen_refusal(
           "invalid_params",
           "params.message.metadata.skill must be a non-empty string"
         )}

      is_binary(meta_skill) and is_binary(msg_skill) and meta_skill != msg_skill ->
        {:refuse, 400,
         authzen_refusal(
           "invalid_params",
           "params.metadata.skill (#{inspect(meta_skill)}) must match message.metadata.skill (#{inspect(msg_skill)})"
         )}

      true ->
        {:ok, meta_skill || msg_skill || capability(request)}
    end
  end

  defp message_rpc?(%{envelope: %{"method" => method}}) when method in @message_rpc_methods,
    do: true

  defp message_rpc?(_), do: false

  defp evaluate(cfg, principal, capability, resource_id, context) do
    Client.evaluate(
      cfg.client,
      %Types.Entity{type: "workload", id: principal},
      %Types.Action{name: capability},
      %Types.Entity{type: "task", id: resource_id},
      context
    )
  end

  defp admit(cfg, principal, capability, resource_id, effect, decision, chain) do
    evidence = %PolicyEvidence{
      decision: decision.decision,
      policy_decision_point: decision.source,
      principal: principal,
      effect_digest: effect.digest,
      observed_at: decision.observed_at
    }

    gate_result =
      if chain == nil do
        DecisionGate.admit(evidence, effect, cfg.expected_pdp)
      else
        DecisionGate.admit_delegated(evidence, effect, cfg.expected_pdp, chain)
      end

    case gate_result do
      :ok ->
        {:cont,
         %{
           principal: principal,
           capability: capability,
           resource_id: resource_id,
           effect_digest: effect.digest,
           delegated?: chain != nil
         }}

      {:error, reason} ->
        {:refuse, 403, gate_refusal(reason)}
    end
  end

  defp capability(request) do
    case request.envelope do
      %{"method" => m} when is_binary(m) -> m
      _ -> "message/send"
    end
  end

  defp message_skill(%{"message" => %{"metadata" => %{"skill" => skill}}}) when is_binary(skill),
    do: skill

  defp message_skill(_), do: nil

  defp resource_id(%{"id" => id}) when is_binary(id) and byte_size(id) > 0, do: id

  defp resource_id(params) do
    case params["message"] do
      %{"taskId" => id} when is_binary(id) -> id
      %{"id" => id} when is_binary(id) -> id
      _ -> "task"
    end
  end

  # Caller-supplied `metadata.delegation` is untrusted wire input and must
  # never be promoted directly via `Monotonic.root/1`. When present, require
  # a configured `:delegation_verifier` to verify and supply the authoritative
  # `%Monotonic{}` chain (and narrow against any claimed `effective` list).
  defp delegation_chain(metadata, principal, cfg) do
    case Map.fetch(metadata, "delegation") do
      :error ->
        {:ok, nil}

      {:ok, delegation} when not is_map(delegation) or is_struct(delegation) ->
        {:refuse, 403,
         authzen_refusal(
           "invalid_delegation",
           "metadata.delegation must be a map, got #{inspect(delegation)}"
         )}

      {:ok, delegation} ->
        verify_delegation(delegation, principal, cfg)
    end
  end

  defp verify_delegation(_delegation, _principal, %{delegation_verifier: nil}) do
    {:refuse, 403,
     authzen_refusal(
       "invalid_delegation",
       "caller-supplied metadata.delegation requires a configured :delegation_verifier"
     )}
  end

  defp verify_delegation(delegation, principal, %{delegation_verifier: verifier}) do
    result =
      if is_function(verifier, 2),
        do: verifier.(delegation, principal),
        else: verifier.(delegation)

    case result do
      {:ok, %Monotonic{} = chain} ->
        narrow_claimed_effective(chain, delegation)

      {:error, %Monotonic.Refusal{} = refusal} ->
        {:refuse, 403, gate_refusal(refusal)}

      {:error, detail} when is_binary(detail) ->
        {:refuse, 403, authzen_refusal("invalid_delegation", detail)}

      {:error, reason} ->
        {:refuse, 403, authzen_refusal("invalid_delegation", inspect(reason))}

      _other ->
        {:refuse, 403,
         authzen_refusal("invalid_delegation", "delegation verifier returned invalid result")}
    end
  end

  defp narrow_claimed_effective(chain, %{"effective" => caps}) when is_list(caps) do
    case Monotonic.delegate(chain, caps) do
      {:ok, narrowed} -> {:ok, narrowed}
      {:error, %Monotonic.Refusal{} = refusal} -> {:refuse, 403, gate_refusal(refusal)}
      {:error, reason} -> {:refuse, 403, gate_refusal(reason)}
    end
  end

  defp narrow_claimed_effective(_chain, %{"effective" => other}) do
    {:refuse, 403,
     authzen_refusal(
       "invalid_delegation",
       "metadata.delegation.effective must be a list, got #{inspect(other)}"
     )}
  end

  defp narrow_claimed_effective(chain, _delegation), do: {:ok, chain}

  defp principal(conn, %{principal: nil} = cfg) do
    identity =
      case Map.get(cfg, :svid_assign) do
        assign when is_atom(assign) and not is_nil(assign) ->
          SvidValidator.get_spiffe_identity(conn, assign)

        _ ->
          SvidValidator.get_spiffe_identity(conn)
      end

    case identity do
      %{identity: %{uri: uri}} -> {:ok, uri}
      _ -> {:refuse, 401, authzen_refusal("identity_absent", "no verified caller identity")}
    end
  end

  defp principal(conn, %{principal: fun}) when is_function(fun, 1) do
    case fun.(conn) do
      uri when is_binary(uri) and uri != "" ->
        {:ok, uri}

      _ ->
        {:refuse, 401, authzen_refusal("identity_absent", "principal resolver returned none")}
    end
  end

  defp authzen_refusal(reason, detail, extra \\ %{}) do
    Map.merge(
      %{
        "error" => "authzen_refused",
        "stage" => "authzen",
        "reason" => reason,
        "detail" => detail
      },
      extra
    )
  end

  defp pdp_refusal(:pdp_unreachable),
    do: authzen_refusal("pdp_unreachable", "PDP unreachable; refusing fail-closed")

  defp pdp_refusal({:pdp_error, status}),
    do: authzen_refusal("pdp_error", "PDP answered HTTP #{status}", %{"status" => status})

  defp pdp_refusal(:invalid_decision),
    do: authzen_refusal("invalid_decision", "PDP payload undecodable")

  defp pdp_refusal(reason), do: authzen_refusal("invalid_request", inspect(reason))

  defp gate_refusal(%Monotonic.Refusal{} = refusal) do
    authzen_refusal(
      to_string(refusal.code),
      "capability outside the delegated effective set",
      %{"digest" => refusal.digest, "excess" => refusal.excess}
    )
  end

  defp gate_refusal(:denied), do: authzen_refusal("denied", "PDP decision denied the request")

  defp gate_refusal(:pdp_mixup),
    do: authzen_refusal("pdp_mixup", "decision not from the expected PDP")

  defp gate_refusal(:effect_digest_mismatch),
    do: authzen_refusal("effect_digest_mismatch", "evidence does not bind this exact effect")

  defp gate_refusal(:principal_mismatch),
    do: authzen_refusal("principal_mismatch", "evidence names a different principal")

  defp gate_refusal(:invalid_delegation_chain),
    do: authzen_refusal("invalid_delegation_chain", "delegation chain is invalid")

  # -- dlp ----------------------------------------------------------------------------

  defp dlp_inbound(conn, request, dlp_opts) do
    case request do
      %{params: params} when is_map(params) ->
        {redacted, findings} = DLPFilter.redact(params, dlp_opts)
        body = reencode(request, redacted)
        conn = serve(conn, body)

        conn =
          case Jason.decode(body) do
            {:ok, %{} = parsed} -> %{conn | body_params: parsed}
            _ -> conn
          end

        {conn, findings}

      _ ->
        {conn, []}
    end
  end

  defp reencode(%{envelope: %{} = envelope}, redacted_params) when not is_struct(envelope) do
    Jason.encode!(Map.put(envelope, "params", redacted_params))
  end

  defp reencode(_request, redacted_params) do
    Jason.encode!(%{"params" => redacted_params})
  end

  # -- budget --------------------------------------------------------------------------

  defp budget_check({:finops, opts}, conn, params) do
    # The request view is params ∪ request headers (header names are already
    # lowercased by the HTTP layer), so the enforcer's "x-cost-center"
    # header attribution form works on the wire.
    request_view = Map.merge(params, header_map(conn))
    store = Keyword.fetch!(opts, :store)
    enforcer_opts = Keyword.take(opts, [:estimated_tokens])

    case AshA2A.FinOps.BudgetEnforcer.authorize(store, request_view, enforcer_opts) do
      {:ok, tag} ->
        {:cont, %{mode: :finops, tag: tag}}

      {:error, %{code: code}} ->
        {:refuse, budget_status(code),
         stage_refusal(:budget, code, "budget gate refused (#{code})")}
    end
  end

  defp budget_check({mod, opts}, _conn, params) do
    if Code.ensure_loaded?(mod) do
      case apply(mod, :check, [params, opts]) do
        :ok ->
          {:cont, %{mode: :module, module: mod}}

        {:error, code, detail} ->
          {:refuse, 429, stage_refusal(:budget, code, detail)}

        other ->
          {:refuse, 500, stage_refusal(:budget, :refused_budget_gate_invalid, inspect(other))}
      end
    else
      {:refuse, 503,
       stage_refusal(
         :budget,
         :refused_budget_gate_unavailable,
         "budget gate module #{inspect(mod)} is not loaded"
       )}
    end
  end

  # Any refusal code the enforcer returns beyond these maps to 429.
  @budget_statuses %{budget_exceeded: 429, invalid_request: 400, missing_evidence: 403}

  defp budget_status(code), do: Map.get(@budget_statuses, code, 429)

  defp header_map(conn), do: Map.new(conn.req_headers)

  defp stage_refusal(stage, code, detail) do
    %{"error" => to_string(code), "stage" => to_string(stage), "detail" => detail}
  end

  # -- refusal wire format -----------------------------------------------------------

  defp refuse(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  # -- outbound chain (before-send hook) ------------------------------------------------

  # Runs inside the inner plug's send_resp: DLP outbound redaction on every
  # JSON body, then (2xx only) CMEK envelope and affidavit receipt. A
  # refused outbound stage REPLACES the response.
  defp finish(conn, ctx, cfg, started) do
    json? =
      conn
      |> get_resp_header("content-type")
      |> List.first("")
      |> String.downcase()
      |> String.contains?("json")

    dlp_result =
      if json? and not is_nil(conn.resp_body) do
        dlp_outbound(conn, cfg.dlp)
      else
        {:ok, conn}
      end

    case dlp_result do
      {:refuse, rewritten_conn, code} ->
        emit_refused(started, :dlp, to_string(code))
        rewritten_conn

      {:ok, conn} ->
        finish_outbound(conn, ctx, cfg, started, json?)
    end
  end

  defp finish_outbound(conn, ctx, cfg, started, json?) do
    if json? and conn.status in 200..299 do
      case outbound(conn, ctx, cfg) do
        {:ok, conn, extra} ->
          emit_completed(started, ctx, extra)
          conn

        {:refuse, code, detail} ->
          emit_refused(started, :outbound, to_string(code))
          rewrite_response(conn, 500, stage_refusal(:outbound, code, detail))
      end
    else
      body = IO.iodata_to_binary(conn.resp_body || "")

      case settle_budget(conn, ctx, cfg, body) do
        {:refuse, code, detail} ->
          emit_refused(started, :outbound, to_string(code))

          if conn.status in 200..299 do
            rewrite_response(conn, 500, stage_refusal(:outbound, code, detail))
          else
            conn
          end

        _ ->
          emit_completed(started, ctx, %{})
          conn
      end
    end
  end

  defp dlp_outbound(conn, nil), do: {:ok, conn}

  defp dlp_outbound(conn, dlp_opts) do
    body = IO.iodata_to_binary(conn.resp_body || "")

    if body == "" do
      {:ok, conn}
    else
      case safe_json_decode(body) do
        {:ok, decoded} ->
          {redacted, _findings} = DLPFilter.redact(decoded, dlp_opts)
          new_body = Jason.encode!(redacted)

          {:ok,
           conn
           |> put_resp_header("content-length", Integer.to_string(byte_size(new_body)))
           |> Map.put(:resp_body, new_body)}

        {:error, reason} ->
          Logger.warning(
            "AshA2A.Enterprise.Pipeline dlp_outbound refused undecodable JSON response (#{byte_size(body)} bytes, #{decode_error_summary(reason)})"
          )

          rewritten =
            rewrite_response(
              conn,
              500,
              stage_refusal(
                :dlp,
                :refused_dlp_outbound_invalid_json,
                "outbound JSON response could not be decoded; refusing fail-closed"
              )
            )

          {:refuse, rewritten, :refused_dlp_outbound_invalid_json}
      end
    end
  end

  defp safe_json_decode(body) do
    Jason.decode(body)
  rescue
    ArgumentError -> {:error, :invalid_numeric_literal}
  end

  defp decode_error_summary(%{position: pos}) when is_integer(pos), do: "position=#{pos}"
  defp decode_error_summary(reason) when is_atom(reason), do: "reason=#{reason}"
  defp decode_error_summary(_reason), do: "reason=decode_error"

  defp outbound(conn, ctx, cfg) do
    body = IO.iodata_to_binary(conn.resp_body || "")

    with :ok <- settle_budget(conn, ctx, cfg, body),
         {:ok, conn, cmek} <- cmek_stage(conn, body, cfg.cmek),
         {:ok, conn, affidavit} <- affidavit_stage(conn, ctx, body, cfg.affidavit) do
      {:ok, conn, %{cmek: cmek, affidavit: affidavit}}
    end
  end

  defp settle_budget(
         conn,
         %{budget: %{mode: :finops, tag: %AshA2A.FinOps.Chargeback{} = tag}} = ctx,
         cfg,
         body
       ) do
    case resolve_finops_store(ctx.budget, cfg) do
      nil ->
        :ok

      store ->
        actual_tokens = extract_actual_tokens(conn, body, tag)

        case AshA2A.FinOps.BudgetEnforcer.settle(store, tag, actual_tokens) do
          :ok -> :ok
          {:ok, _reservation} -> :ok
          {:error, %{code: code}} ->
            {:refuse, code, "budget settlement refused (#{code})"}
        end
    end
  end

  defp settle_budget(_conn, _ctx, _cfg, _body), do: :ok

  defp resolve_finops_store(%{store: store}, _cfg) when not is_nil(store), do: store

  defp resolve_finops_store(_budget_ctx, %{budget: {:finops, opts}}) when is_list(opts),
    do: Keyword.get(opts, :store)

  defp resolve_finops_store(_budget_ctx, _cfg), do: nil

  defp extract_actual_tokens(conn, body, tag) do
    conn_tokens(conn) ||
      header_tokens(conn) ||
      body_tokens(body) ||
      fallback_tokens(tag)
  end

  defp conn_tokens(conn) do
    candidates = [
      map_in(conn.private, [@assign, :actual_tokens]),
      Map.get(conn.private, :ash_a2a_actual_tokens),
      Map.get(conn.assigns, :actual_tokens),
      Map.get(conn.assigns, :finops_actual_tokens)
    ]

    Enum.find_value(candidates, &non_neg_int/1)
  end

  defp header_tokens(conn) do
    Enum.find_value(["x-actual-tokens", "x-tokens", "x-finops-tokens"], fn header ->
      case get_resp_header(conn, header) do
        [raw | _] -> parse_non_neg_int(raw)
        [] -> nil
      end
    end)
  end

  defp parse_non_neg_int(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_int(_), do: nil

  defp body_tokens(body) when is_binary(body) and body != "" do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> extract_tokens_from_map(decoded)
      _ -> nil
    end
  end

  defp body_tokens(_), do: nil

  defp extract_tokens_from_map(decoded) do
    candidates = [
      map_in(decoded, ["result", "actual_tokens"]),
      map_in(decoded, ["result", "tokens"]),
      usage_tokens(map_in(decoded, ["result", "usage"])),
      map_in(decoded, ["result", "metadata", "actual_tokens"]),
      map_in(decoded, ["result", "metadata", "tokens"]),
      usage_tokens(map_in(decoded, ["result", "metadata", "usage"])),
      map_in(decoded, ["result", "task", "metadata", "actual_tokens"]),
      map_in(decoded, ["result", "task", "metadata", "tokens"]),
      usage_tokens(map_in(decoded, ["result", "task", "metadata", "usage"])),
      Map.get(decoded, "actual_tokens"),
      Map.get(decoded, "tokens"),
      usage_tokens(Map.get(decoded, "usage")),
      map_in(decoded, ["metadata", "actual_tokens"]),
      map_in(decoded, ["metadata", "tokens"]),
      usage_tokens(map_in(decoded, ["metadata", "usage"]))
    ]

    Enum.find_value(candidates, &non_neg_int/1)
  end

  defp usage_tokens(%{} = usage) do
    cond do
      is_integer(usage["total_tokens"]) and usage["total_tokens"] >= 0 ->
        usage["total_tokens"]

      is_integer(usage["tokens"]) and usage["tokens"] >= 0 ->
        usage["tokens"]

      is_integer(usage["input_tokens"]) and usage["input_tokens"] >= 0 and
          is_integer(usage["output_tokens"]) and usage["output_tokens"] >= 0 ->
        usage["input_tokens"] + usage["output_tokens"]

      is_integer(usage["prompt_tokens"]) and usage["prompt_tokens"] >= 0 and
          is_integer(usage["completion_tokens"]) and usage["completion_tokens"] >= 0 ->
        usage["prompt_tokens"] + usage["completion_tokens"]

      true ->
        nil
    end
  end

  defp usage_tokens(_), do: nil

  defp fallback_tokens(%{requested: requested})
       when is_integer(requested) and requested >= 0,
       do: requested

  defp fallback_tokens(_tag), do: 0

  defp map_in(map, [key]) when is_map(map), do: Map.get(map, key)

  defp map_in(map, [key | rest]) when is_map(map) do
    case Map.get(map, key) do
      next when is_map(next) -> map_in(next, rest)
      _ -> nil
    end
  end

  defp map_in(_, _), do: nil

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(_), do: nil

  defp cmek_stage(conn, _body, nil), do: {:ok, conn, nil}

  defp cmek_stage(conn, body, opts) do
    case KeyManager.encrypt(body, opts) do
      {:ok, envelope} ->
        {:ok, store_private(conn, :cmek, envelope), envelope}

      {:error, code, detail} ->
        {:refuse, code, detail}
    end
  end

  defp affidavit_stage(conn, _ctx, _body, nil), do: {:ok, conn, nil}

  defp affidavit_stage(conn, ctx, body, _opts) do
    events = Enum.map(affidavit_events(ctx, body), &event_map/1)

    with {:ok, assembled} <- assemble(events),
         {:ok, digest} <- receipt_digest(assembled["receipt"]) do
      {:ok,
       conn
       |> put_resp_header(@affidavit_header, digest)
       |> store_private(:affidavit, assembled), assembled}
    else
      {:error, _reason} ->
        {:refuse, :refused_affidavit_receipt_failed,
         "affidavit receipt assembly failed; refusing fail-closed"}
    end
  end

  defp event_map(event),
    do: %{
      "event_type" => event.type,
      "objects" => event.objects,
      "payload" => Jason.encode!(event.payload)
    }

  defp assemble(events) do
    Affidavit.assemble_receipt(events)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp receipt_digest(receipt) when is_map(receipt) do
    {:ok, Base.encode16(:crypto.hash(:sha512, Jason.encode!(receipt)), case: :lower)}
  end

  defp receipt_digest(other) do
    {:error, {:invalid_receipt, other}}
  end

  defp affidavit_events(ctx, body) do
    request = ctx.request
    stages = Enum.reverse(ctx.trace) ++ [:dispatch]
    rid = request_id(request)

    base = [
      %{
        type: "enterprise.pipeline.request",
        objects: [rid],
        payload: %{
          "method" => request.method,
          "capability" => ctx.authzen && ctx.authzen.capability,
          "stages" => stages
        }
      },
      %{
        type: "enterprise.pipeline.response",
        objects: [rid],
        payload: %{
          "bytes" => byte_size(body),
          "stages" => stages ++ [:dlp_outbound, :cmek, :affidavit]
        }
      }
    ]

    authzen_event =
      if ctx.authzen do
        [
          %{
            type: "enterprise.pipeline.authzen",
            objects: [ctx.authzen.principal],
            payload: %{
              "capability" => ctx.authzen.capability,
              "effect_digest" => ctx.authzen.effect_digest,
              "delegated" => ctx.authzen.delegated?
            }
          }
        ]
      else
        []
      end

    findings_event =
      if ctx.findings != [] do
        [
          %{
            type: "enterprise.pipeline.dlp",
            objects: [rid],
            payload: %{
              "findings" => length(ctx.findings),
              "types" => Enum.uniq(Enum.map(ctx.findings, & &1.type))
            }
          }
        ]
      else
        []
      end

    residency_event =
      if ctx.residency do
        [
          %{
            type: "enterprise.pipeline.residency",
            objects: [rid],
            payload: %{
              "code" => to_string(ctx.residency.code),
              "decision" => to_string(ctx.residency.decision)
            }
          }
        ]
      else
        []
      end

    base ++ authzen_event ++ findings_event ++ residency_event
  end

  defp request_id(%{envelope: %{"id" => id}}), do: "rpc:" <> to_string(id)
  defp request_id(_), do: "rpc:unknown"

  defp store_private(conn, key, value) do
    stored = Map.get(conn.private, @assign, %{})
    %{conn | private: Map.put(conn.private, @assign, Map.put(stored, key, value))}
  end

  # -- response rewrite on outbound refusal ---------------------------------------------

  defp rewrite_response(conn, status, body) do
    new_body = Jason.encode!(body)

    conn
    |> Map.put(:status, status)
    |> Map.put(:resp_body, new_body)
    |> put_resp_header("content-length", Integer.to_string(byte_size(new_body)))
    |> put_resp_header("content-type", "application/json; charset=utf-8")
  end

  # -- telemetry --------------------------------------------------------------------------

  defp emit_completed(started, ctx, extra) do
    :telemetry.execute(
      [:ash_a2a, :enterprise, :pipeline, :completed],
      %{duration_ns: System.monotonic_time() - started},
      %{
        stages: Enum.reverse(ctx.trace) ++ [:dispatch, :dlp_outbound, :cmek, :affidavit, :ocel],
        dlp_findings: Enum.uniq(Enum.map(ctx.findings, & &1.type)),
        cmek: extra[:cmek],
        affidavit: extra[:affidavit]
      }
    )
  end

  defp emit_refused(started, stage, code) do
    :telemetry.execute(
      [:ash_a2a, :enterprise, :pipeline, :refused],
      %{duration_ns: System.monotonic_time() - started},
      %{stage: stage, code: code}
    )
  end

  # -- body adapter shim -----------------------------------------------------------------

  defmodule BodyAdapter do
    @moduledoc false
    # `Plug.Conn.Adapter` shim re-serving a (possibly DLP-rewritten) buffered
    # request body to the inner transport plug — the same technique as
    # `AshA2A.Security.DLPFilter.Plug.Adapter`.

    @behaviour Plug.Conn.Adapter

    @doc false
    # The adapter must stay a {module, payload} 2-tuple: Plug.Conn's
    # send_resp funnel matches that shape and answers a misleading
    # AlreadySentError for anything else.
    def init({mod, state}, body), do: {__MODULE__, {mod, state, body, false}}

    @doc false
    def read_req_body({mod, state, body, sent} = payload, opts) do
      max_length = Keyword.get(opts, :length, 8_000_000)

      cond do
        sent ->
          {:ok, "", payload}

        body == "" ->
          {:ok, "", {mod, state, "", true}}

        byte_size(body) <= max_length ->
          {:ok, body, {mod, state, "", true}}

        true ->
          part = binary_part(body, 0, max_length)
          rest = binary_part(body, max_length, byte_size(body) - max_length)
          {:more, part, {mod, state, rest, false}}
      end
    end

    @doc false
    def send_resp({mod, state, _, _}, status, headers, body),
      do: mod.send_resp(state, status, headers, body)

    @doc false
    def send_file({mod, state, _, _}, status, headers, path, offset, length),
      do: mod.send_file(state, status, headers, path, offset, length)

    @doc false
    def send_chunked({mod, state, _, _}, status, headers),
      do: mod.send_chunked(state, status, headers)

    @doc false
    def chunk({mod, state, _, _}, body), do: mod.chunk(state, body)

    @doc false
    def inform({mod, state, _, _}, status, headers), do: mod.inform(state, status, headers)

    @doc false
    def upgrade({mod, state, _, _}, protocol, opts), do: mod.upgrade(state, protocol, opts)

    @doc false
    def push({mod, state, _, _}, path, headers), do: mod.push(state, path, headers)

    @doc false
    def get_peer_data({mod, state, _, _}), do: mod.get_peer_data(state)

    @doc false
    def get_sock_data({mod, state, _, _}), do: mod.get_sock_data(state)

    @doc false
    def get_ssl_data({mod, state, _, _}), do: mod.get_ssl_data(state)

    @doc false
    def get_http_protocol({mod, state, _, _}), do: mod.get_http_protocol(state)
  end
end
