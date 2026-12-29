# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.ProcessIntervention do
  @moduledoc """
  GALL-029 finding admission and GALL-030 bounded intervention.

  Findings remain evidence, never authority. Admission fails closed unless
  exact producer (repository-pinned when a `%{repo => sha}` map is supplied),
  evidence, semantic subject, horizon, capability, and public vocabulary
  policy is supplied. SHAs and digests must be lowercase hex. The capability
  is derived only from an explicit `:admission_rules` map keyed
  `{vocabulary, finding_type, candidate_class}`; a finding-supplied
  `requested_capability_id` is never authority and is refused with
  `:capability_mismatch` when it disagrees with the rule.

  An admitted candidate carries `evidence_ceiling: "ADMIT_ONLY"`. Crossing DO
  additionally requires an admitting `AshA2A.Authority`, and a one-DO policy
  budget: a non-empty `:scope` whose `input_digest` equals the canonical
  digest of the command input, `max_consequences: 1`, a non-empty
  `idempotency_key` in command metadata, and a non-empty
  `:expected_postcondition` equal to the declared `AshA2A.Postcondition`
  expectation. Only AshA2A.CommandBus.run/4 crosses DO. Independent
  confirmation reuses AshA2A.Postcondition rather than trusting the actuator
  or a self-asserted callback; a verified result carries
  `evidence_ceiling: "AUTHORIZED_DO"` and `postcondition_standing: "VERIFIED"`.
  """

  alias AshA2A.Gall.Fields
  alias AshA2A.{Authority, Command, CommandBus, Postcondition, Receipt}

  @sha ~r/\A[0-9a-f]{40}\z/
  @repository ~r/\A[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\z/

  @finding_classes ~w(conformance prediction attribution postcondition)
  @horizons ~w(FAST MEDIUM SLOW)
  @secret_keys ~w(token password secret credential authorization bearer api_key private_key)

  @gall_opts [:scope, :max_consequences, :expected_postcondition]

  @spec admit(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def admit(finding, opts \\ []) when is_map(finding) do
    producer_repository = Fields.get(finding, :producer_repository)
    producer_sha = Fields.get(finding, :producer_sha)
    evidence_digest = Fields.get(finding, :evidence_digest)
    semantic_subject_digest = Fields.get(finding, :semantic_subject_digest)
    finding_class = Fields.get(finding, :finding_class)
    finding_type = Fields.get(finding, :finding_type)
    candidate_class = Fields.get(finding, :candidate_class)
    horizon = Fields.get(finding, :horizon)
    vocabulary = Fields.get(finding, :vocabulary)

    with :ok <- no_secrets(finding),
         :ok <- repository(producer_repository),
         :ok <- sha(producer_sha, :producer_sha, 40),
         :ok <- digest(evidence_digest, :evidence_digest),
         :ok <- digest(semantic_subject_digest, :semantic_subject_digest),
         :ok <- member(finding_class, @finding_classes, :finding_class),
         :ok <- member(horizon, @horizons, :horizon),
         :ok <-
           producer_allowed(
             producer_repository,
             producer_sha,
             Keyword.get(opts, :allowed_producers)
           ),
         :ok <-
           allowed(
             evidence_digest,
             Keyword.get(opts, :allowed_evidence_digests),
             :evidence_allowlist_required,
             :stale_or_unadmitted_evidence
           ),
         :ok <-
           allowed(
             semantic_subject_digest,
             Keyword.get(opts, :allowed_semantic_subjects),
             :semantic_subject_allowlist_required,
             :stale_or_mismatched_semantic_subject
           ),
         :ok <-
           allowed(
             horizon,
             Keyword.get(opts, :allowed_horizons),
             :horizon_allowlist_required,
             :unadmitted_horizon
           ),
         :ok <-
           allowed(
             vocabulary,
             Keyword.get(opts, :public_vocabulary),
             :public_vocabulary_required,
             :private_or_unknown_vocabulary
           ),
         {:ok, capability_id} <- capability(finding, Keyword.get(opts, :admission_rules)),
         :ok <-
           allowed(
             capability_id,
             Keyword.get(opts, :allowed_capabilities),
             :capability_allowlist_required,
             :unadmitted_capability
           ) do
      base = %{
        schema: "ash_a2a.gall.process-candidate/v26.9.18",
        finding_digest: canonical_digest(finding),
        producer_repository: producer_repository,
        producer_sha: producer_sha,
        evidence_digest: evidence_digest,
        semantic_subject_digest: semantic_subject_digest,
        finding_class: finding_class,
        finding_type: finding_type,
        candidate_class: candidate_class,
        horizon: horizon,
        vocabulary: vocabulary,
        capability_id: capability_id,
        evidence_ceiling: "ADMIT_ONLY",
        authority: :none
      }

      {:ok, Map.put(base, :candidate_digest, canonical_digest(base))}
    end
  end

  @spec intervene(map(), Command.t(), AshA2A.Protocol.Message.t(), module(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def intervene(
        candidate,
        %Command{} = command,
        %AshA2A.Protocol.Message{} = message,
        resource_or_domain,
        opts \\ []
      ) do
    postcondition = Keyword.get(opts, :postcondition)
    bus_opts = Keyword.drop(opts, @gall_opts)

    with :ok <- admitted_candidate(candidate),
         :ok <- command_binding(candidate, command),
         :ok <- authority_binding(command),
         {:ok, expected_postcondition_digest} <- intervention_constraints(command, opts),
         :ok <- require_independent_observer(postcondition),
         :ok <- postcondition_binding(postcondition, expected_postcondition_digest),
         {:ok, %Receipt{} = receipt} <-
           CommandBus.run(command, message, resource_or_domain, bus_opts),
         :ok <- receipt_binding(command, receipt),
         {:ok, observer_receipt} <- independent_confirmation(receipt),
         :ok <- observation_binding(postcondition, observer_receipt) do
      {:ok,
       %{
         command_receipt: receipt,
         observer_receipt: observer_receipt,
         evidence_ceiling: "AUTHORIZED_DO",
         postcondition_standing: "VERIFIED",
         expected_postcondition_digest: expected_postcondition_digest
       }}
    end
  end

  defp require_independent_observer(%Postcondition{}), do: :ok
  defp require_independent_observer(_), do: {:error, :independent_observer_required}

  # The scoped expected postcondition must be exactly what the independent
  # observer is declared to verify; otherwise the observer could confirm a
  # different subject than the one the budget authorized.
  defp postcondition_binding(%Postcondition{expect: expect}, expected_postcondition_digest) do
    if canonical_digest(expect) == expected_postcondition_digest,
      do: :ok,
      else: {:error, :observer_postcondition_subject_mismatch}
  end

  defp observation_binding(%Postcondition{id: id}, observation) do
    case observation[:postcondition_id] || observation["postcondition_id"] do
      ^id when not is_nil(id) and id != "" -> :ok
      _ -> {:error, :observer_postcondition_subject_mismatch}
    end
  end

  defp admitted_candidate(
         %{
           schema: "ash_a2a.gall.process-candidate/v26.9.18",
           authority: :none,
           evidence_ceiling: "ADMIT_ONLY"
         } = candidate
       ) do
    expected = candidate |> Map.delete(:candidate_digest) |> canonical_digest()

    if candidate.candidate_digest == expected,
      do: :ok,
      else: {:error, :candidate_digest_mismatch}
  end

  defp admitted_candidate(_), do: {:error, :gall_029_admission_required}

  defp command_binding(candidate, command) do
    bound = Command.candidate_digest(command)

    cond do
      command.capability_id != candidate.capability_id -> {:error, :capability_mismatch}
      bound != candidate.candidate_digest -> {:error, :candidate_binding_mismatch}
      true -> :ok
    end
  end

  defp authority_binding(%Command{authority: %Authority{} = authority} = command) do
    if Authority.admits?(authority, command),
      do: :ok,
      else: {:error, :authority_mismatch}
  end

  defp authority_binding(%Command{authority: nil}), do: {:error, :authority_required}

  # (the old `defp authority_binding(_)` catch-all was dead: dialyzer proves
  # `command.authority` is always nil at the only call site, so the clause
  # above covers the full `%Command{}` success type)

  defp intervention_constraints(command, opts) do
    scope = Keyword.get(opts, :scope)
    max_consequences = Keyword.get(opts, :max_consequences)
    expected = Keyword.get(opts, :expected_postcondition)
    # Command.metadata is typed `map()` (never nil), so the old `|| %{}` fallback was dead.
    idempotency_key = Fields.get(command.metadata, :idempotency_key)

    cond do
      not is_map(scope) or map_size(scope) == 0 ->
        {:error, :intervention_scope_required}

      max_consequences != 1 ->
        {:error, :intervention_budget_must_be_one}

      Fields.get(scope, :input_digest) != canonical_digest(command.input) ->
        {:error, :intervention_scope_input_mismatch}

      not is_binary(idempotency_key) or idempotency_key == "" ->
        {:error, :intervention_idempotency_required}

      not is_map(expected) or map_size(expected) == 0 ->
        {:error, :expected_postcondition_required}

      true ->
        {:ok, canonical_digest(expected)}
    end
  end

  defp receipt_binding(command, %Receipt{} = receipt) do
    cond do
      receipt.command_id != command.command_id -> {:error, :receipt_command_mismatch}
      receipt.capability_id != command.capability_id -> {:error, :receipt_capability_mismatch}
      receipt.fingerprint != command.fingerprint -> {:error, :receipt_candidate_binding_mismatch}
      true -> :ok
    end
  end

  defp independent_confirmation(%Receipt{
         metadata: %{
           postcondition: %{status: :verified, independent: true} = observation
         }
       }),
       do: {:ok, observation}

  defp independent_confirmation(%Receipt{
         metadata: %{postcondition: %{status: :unverified, reason: reason}}
       }),
       do: {:error, {:independent_observer_unverified, reason}}

  defp independent_confirmation(_), do: {:error, :independent_observer_not_verified}

  # Capability is derived from an explicit semantic admission rule, never
  # taken from the finding. A finding-supplied requested_capability_id that
  # disagrees with the rule is refused rather than silently ignored.
  defp capability(finding, rules) when is_map(rules) do
    key =
      {Fields.get(finding, :vocabulary), Fields.get(finding, :finding_type),
       Fields.get(finding, :candidate_class)}

    requested = Fields.get(finding, :requested_capability_id)

    case Map.get(rules, key) do
      value when is_binary(value) and value != "" ->
        if is_nil(requested) or requested == value,
          do: {:ok, value},
          else: {:error, :capability_mismatch}

      nil ->
        {:error, :unsupported_process_finding_rule}

      _ ->
        {:error, :invalid_process_finding_rule}
    end
  end

  defp capability(_finding, _rules), do: {:error, :invalid_process_finding_rules}

  # List form: bare SHA membership. Map form: the SHA is pinned to its
  # producer repository.
  defp producer_allowed(repository, producer_sha, allowed)
       when is_map(allowed) and map_size(allowed) > 0 do
    if Map.get(allowed, repository) == producer_sha,
      do: :ok,
      else: {:error, :stale_or_unadmitted_producer}
  end

  defp producer_allowed(_repository, producer_sha, allowed) when is_list(allowed),
    do:
      allowed(
        producer_sha,
        allowed,
        :producer_allowlist_required,
        :stale_or_unadmitted_producer
      )

  defp producer_allowed(_repository, _producer_sha, _allowed),
    do: {:error, :producer_allowlist_required}

  defp allowed(_value, nil, required, _mismatch), do: {:error, required}
  defp allowed(_value, [], required, _mismatch), do: {:error, required}

  defp allowed(value, allowed, _required, mismatch) when is_list(allowed) do
    if value in allowed, do: :ok, else: {:error, mismatch}
  end

  defp allowed(_value, _allowed, required, _mismatch), do: {:error, required}

  defp no_secrets(value) when is_struct(value),
    do: value |> Map.from_struct() |> no_secrets()

  defp no_secrets(value) when is_map(value) do
    case Enum.find(value, fn {key, nested} ->
           secret_key?(key) or secret_value?(nested)
         end) do
      nil ->
        Enum.reduce_while(value, :ok, fn {key, nested}, :ok ->
          with :ok <- no_secrets(key),
               :ok <- no_secrets(nested) do
            {:cont, :ok}
          else
            error -> {:halt, error}
          end
        end)

      _ ->
        {:error, :secret_bearing_finding}
    end
  end

  defp no_secrets(value) when is_list(value) do
    Enum.reduce_while(value, :ok, fn nested, :ok ->
      case no_secrets(nested) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp no_secrets(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> no_secrets()

  defp no_secrets(_), do: :ok

  defp secret_key?(key) when is_atom(key),
    do: (key |> Atom.to_string() |> String.downcase()) in @secret_keys

  defp secret_key?(key) when is_binary(key),
    do: String.downcase(key) in @secret_keys

  defp secret_key?(_), do: false

  defp secret_value?(value) when is_binary(value),
    do: String.starts_with?(String.downcase(value), "bearer ")

  defp secret_value?(_), do: false

  defp member(value, allowed, field),
    do: if(value in allowed, do: :ok, else: {:error, field})

  defp repository(value) when is_binary(value),
    do: if(Regex.match?(@repository, value), do: :ok, else: {:error, :producer_repository})

  defp repository(_), do: {:error, :producer_repository}

  defp digest(value, field),
    do: if(Fields.sha512_digest?(value), do: :ok, else: {:error, field})

  defp sha(value, field, 40) when is_binary(value),
    do: if(Regex.match?(@sha, value), do: :ok, else: {:error, field})

  defp sha(_, field, _size), do: {:error, field}

  @doc false
  @spec canonical_digest(term()) :: String.t()
  defdelegate canonical_digest(value), to: AshA2A.Gall.Closure.Determinism, as: :digest

  @doc false
  # S42 refusal totality: every typed refusal this module returns is classified
  # (merged into AshA2A.Semantic.Refusal.mapping/0 via AshA2A.Chicago.refusal_codes/0).
  def __sa2a_refusal_codes__ do
    %{
      expected_postcondition_required: :refused_meta_rigor,
      intervention_budget_must_be_one: :refused_bounds,
      intervention_idempotency_required: :refused_structure,
      intervention_scope_input_mismatch: :refused_identity,
      intervention_scope_required: :refused_bounds,
      invalid_process_finding_rule: :refused_rule,
      invalid_process_finding_rules: :refused_rule,
      observer_postcondition_subject_mismatch: :refused_meta_rigor,
      producer_allowlist_required: :refused_provenance,
      producer_repository: :refused_provenance,
      stale_or_unadmitted_producer: :refused_provenance,
      unsupported_process_finding_rule: :refused_rule
    }
  end
end
