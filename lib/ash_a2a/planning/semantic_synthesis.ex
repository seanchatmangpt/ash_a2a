# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Planning.SemanticSynthesis do
  @moduledoc """
  Semantic plan synthesis for UNKNOWN boundaries.

  A configured LLM role may propose HDDL/FOND artifacts and canonical A2A
  capability ids, but the result is only a `AshA2A.Planning.Candidate`.
  The model cannot grant authority or execute anything: every capability is
  re-resolved through `AshA2A.Info`, and any later consequence-bearing action
  must still be constructed as a command and enter through `AshA2A.CommandBus`.
  """

  @compile {:no_warn_undefined, ReqLLM}

  alias AshA2A.{Info, LLMProfiles, Planning}

  @default_role :surface_planner
  @default_llm_timeout_ms 60_000
  @max_artifact_bytes 1_000_000

  @type result :: {:ok, Planning.Candidate.t()} | {:error, map() | term()}

  @doc """
  Synthesizes a candidate HDDL/FOND plan from a semantic goal and observation.

  `:surface_planner` is the default LLM role. Provider identity remains runtime
  configuration owned by `AshA2A.LLMProfiles`; callers never name Z.AI (or any
  other provider) in the domain model.

  `:generate_object` is an injectable four-arity function used only as a test
  seam around `ReqLLM.generate_object/4`. It does not bypass candidate
  admission or the authority fence. Tests inject a real anonymous function
  with fixed output because a live network LLM call isn't viable in CI;
  capability admission (via `AshA2A.Planning.from_envelope`) and the authority
  fence still run for real against whatever the injected function returns.
  """
  @spec synthesize(module(), String.t(), map(), keyword()) :: result()
  def synthesize(resource_or_domain, goal, observation, opts \\ [])
      when is_binary(goal) and is_map(observation) do
    role = Keyword.get(opts, :role, @default_role)

    resource_or_domain
    |> do_synthesize(goal, observation, role, opts)
    |> emit_planner_invoke(resource_or_domain, role)
  end

  defp do_synthesize(resource_or_domain, goal, observation, role, opts) do
    capability_ids = capability_ids(resource_or_domain)

    if capability_ids == [] do
      {:error, refusal(:no_canonical_capabilities)}
    else
      # Exploratory model inference is allocated from here on (RFC-SA2A-002
      # §43); emitted before role resolution so a raising call still counts.
      :telemetry.execute([:ash_a2a, :llm, :invoke], %{count: 1}, %{
        site: :semantic_synthesis,
        role: role,
        resource_or_domain: resource_or_domain
      })

      generate_object = Keyword.get(opts, :generate_object, &default_generate_object/4)
      schema = output_schema(capability_ids)

      with {:ok, model_spec, llm_opts} <- resolve_profile(role, opts),
           {:ok, observation_json} <- encode_observation(observation),
           prompt =
             build_prompt(
               goal,
               observation_json,
               capability_ids,
               Keyword.get(opts, :persona_context)
             ),
           {:ok, proposed} <-
             bounded_generate(generate_object, model_spec, prompt, schema, llm_opts, opts),
           {:ok, envelope} <- normalize_proposal(proposed, role, capability_ids),
           {:ok, candidate} <-
             Planning.from_envelope(resource_or_domain, envelope,
               planner: :semantic_synthesis,
               formalism: :hddl_fond
             ) do
        {:ok, candidate}
      else
        {:error, %{code: _} = refusal} -> {:error, refusal}
        {:error, reason} -> {:error, refusal(:semantic_synthesis_failed, reason)}
      end
    end
  end

  defp resolve_profile(role, opts) do
    model_spec = LLMProfiles.model_spec!(role)

    llm_opts =
      role
      |> LLMProfiles.req_llm_opts!()
      |> Keyword.merge(Keyword.get(opts, :req_llm_opts, []))

    {:ok, model_spec, llm_opts}
  rescue
    error -> {:error, refusal(:llm_profile_unavailable, Exception.message(error))}
  end

  defp encode_observation(observation) do
    case Jason.encode(observation) do
      {:ok, json} -> {:ok, json}
      {:error, reason} -> {:error, refusal(:observation_not_encodable, reason)}
    end
  rescue
    error -> {:error, refusal(:observation_not_encodable, Exception.message(error))}
  end

  # Wall-clock deadline on the model call; a raise/throw/exit inside it becomes
  # a typed refusal instead of crashing the caller.
  defp bounded_generate(generate_object, model_spec, prompt, schema, llm_opts, opts) do
    timeout = positive(Keyword.get(opts, :llm_timeout_ms), @default_llm_timeout_ms)

    task =
      Task.async(fn ->
        try do
          generate_object.(model_spec, prompt, schema, llm_opts)
        catch
          kind, reason -> {:error, refusal(:llm_raised, {kind, reason})}
        end
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, refusal(:llm_raised, {:exit, reason})}
      nil -> {:error, refusal(:llm_timeout, timeout)}
    end
  end

  defp positive(n, _default) when is_integer(n) and n > 0, do: n
  defp positive(_other, default), do: default

  # Optional dep guard: :req_llm may be absent in a consumer build. Return a
  # typed error instead of raising UndefinedFunctionError.
  @doc false
  def default_generate_object(model_spec, prompt, schema, opts) do
    if Code.ensure_loaded?(ReqLLM) and function_exported?(ReqLLM, :generate_object, 4) do
      apply(ReqLLM, :generate_object, [model_spec, prompt, schema, opts])
    else
      {:error, {:unsupported, :req_llm}}
    end
  end

  # `[:ash_a2a, :planner, :invoke]`: the planner decision this function just
  # made (candidate or typed refusal), with the standing the result carries.
  # Observational only; the result passes through unchanged.
  defp emit_planner_invoke(result, resource_or_domain, role) do
    {outcome, refusal_code, candidate} =
      case result do
        {:ok, %Planning.Candidate{} = candidate} -> {:candidate, nil, candidate}
        # (every `{:error, _}` this can receive is a map carrying `:code`, so
        # the old bare `{:error, _other}` clause below was dead)
        {:error, %{code: code}} -> {:refused, code, nil}
      end

    :telemetry.execute([:ash_a2a, :planner, :invoke], %{count: 1}, %{
      planner: :semantic_synthesis,
      role: role,
      resource_or_domain: resource_or_domain,
      outcome: outcome,
      code: refusal_code,
      standing: candidate && candidate.standing,
      authority: candidate && candidate.authority,
      fingerprint: candidate && candidate.fingerprint
    })

    result
  end

  @doc "Returns the canonical capability ids eligible for semantic synthesis."
  @spec capability_ids(module()) :: [String.t()]
  def capability_ids(resource_or_domain) do
    resource_or_domain
    |> Info.capability_index()
    |> List.wrap()
    |> Enum.map(& &1.id)
    |> Enum.map(&to_string/1)
    |> Enum.sort()
  end

  defp normalize_proposal(proposed, role, allowed) when is_map(proposed) do
    authority = field(proposed, "authority")

    if authority == "none" do
      capability_ids = field(proposed, "capability_ids")
      request_id = field(proposed, "request_id")

      cond do
        oversized?(field(proposed, "hddl")) or oversized?(field(proposed, "fond")) or
          oversized?(field(proposed, "rationale")) or
            (is_list(capability_ids) and length(capability_ids) > 4 * length(allowed)) ->
          {:error, refusal(:semantic_plan_too_large, @max_artifact_bytes)}

        true ->
          shape_checked(capability_ids, request_id, proposed, role)
      end
    else
      {:error, refusal(:planner_authority_ceiling_violated, authority)}
    end
  end

  defp normalize_proposal(other, _role, _allowed),
    do: {:error, refusal(:invalid_semantic_plan_shape, other)}

  defp oversized?(text) when is_binary(text), do: byte_size(text) > @max_artifact_bytes
  defp oversized?(_), do: false

  defp shape_checked(capability_ids, request_id, proposed, role) do
    if is_list(capability_ids) and capability_ids != [] and
         Enum.all?(capability_ids, &is_binary/1) and is_binary(request_id) do
      {:ok,
       %{
         "request_id" => request_id,
         "capability_ids" => capability_ids,
         "authority" => "none",
         "synthesis" => %{
           "role" => to_string(role),
           "hddl" => field(proposed, "hddl"),
           "fond" => field(proposed, "fond"),
           "rationale" => field(proposed, "rationale")
         }
       }}
    else
      {:error, refusal(:invalid_semantic_plan_shape)}
    end
  end

  # `persona_context`, when present, is a caller-supplied decision-making lens
  # (real, cited governance framing -- see AshA2A.BoardPersona.*) that shapes
  # WHICH of the closed, already-admitted `capability_ids` the synthesis
  # favors. It never widens `capability_ids` itself -- that set is computed
  # once, above, from the real compiled capability index
  # (`capability_ids/1`) before this prompt is even built, and the output
  # schema's `"enum" => capability_ids` (see `output_schema/1`) still
  # structurally rejects anything outside it regardless of persona framing.
  defp build_prompt(goal, observation, capability_ids, persona_context) do
    """
    Manufacture a candidate web-surface plan from admitted semantic state.
    #{persona_context_block(persona_context)}
    Goal:
    #{goal}

    Observation JSON:
    #{observation}

    Canonical capability ids (choose only from this closed set):
    #{Enum.join(capability_ids, "\n")}

    Return a structured candidate only. `authority` MUST be `none`.
    Produce an HDDL task-network candidate and a FOND policy candidate that
    describe how the goal could be achieved under nondeterministic surface
    observations. Do not execute, actuate, click, submit, mutate, or claim that
    any step ran. The returned capability ids are proposals and will be
    independently admitted against the canonical AshA2A capability index.
    """
  end

  defp output_schema(capability_ids) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "request_id" => %{"type" => "string"},
        "authority" => %{"type" => "string", "enum" => ["none"]},
        "capability_ids" => %{
          "type" => "array",
          "items" => %{"type" => "string", "enum" => capability_ids},
          "uniqueItems" => true
        },
        "hddl" => %{"type" => "string"},
        "fond" => %{"type" => "string"},
        "rationale" => %{"type" => "string"}
      },
      "required" => ["request_id", "authority", "capability_ids", "hddl", "fond"]
    }
  end

  defp persona_context_block(nil), do: ""
  defp persona_context_block(other) when not is_binary(other), do: ""

  defp persona_context_block(persona_context) when is_binary(persona_context) do
    """

    DECISION-MAKING PERSPECTIVE (a lens for choosing among the real, already-
    admitted capability ids below -- never a reason to propose one outside
    the closed set):
    #{persona_context}
    """
  end

  @field_atoms %{
    "authority" => :authority,
    "capability_ids" => :capability_ids,
    "request_id" => :request_id,
    "hddl" => :hddl,
    "fond" => :fond,
    "rationale" => :rationale
  }

  # Closed key set: no atom is ever minted from input.
  @spec field(map(), String.t()) :: term()
  defp field(map, key) do
    Map.get(map, key) || Map.get(map, Map.fetch!(@field_atoms, key))
  end

  defp refusal(code, detail \\ nil), do: %{code: code, detail: detail}
end
