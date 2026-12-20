# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.ProcessFinding do
  @moduledoc """
  GALL-029 process-finding admission.

  This module admits an evidence-bound process finding with disposition
  `CANDIDATE` and canonical standing `UNKNOWN` (no consequence observed).
  It does not manufacture authority, mutate normative process law, or perform
  a consequence. The producer repository/SHA, producer receipt, evidence,
  semantic subject and process subject remain distinct identities.
  """

  @schema "gall.process-finding/v26.9.18"
  @receipt_schema "ash_a2a.gall.finding-admission/v26.9.18"
  @sha ~r/\A[0-9a-f]{40}\z/
  @digest ~r/\Asha256:[0-9a-f]{64}\z/

  @finding_types ~w(process_deviation conformance_delta semantic_attribution_delta multi_clock_violation prediction_error)
  @candidate_classes ~w(construct_command observe request_authority)
  @evidence_classes ~w(process-conformance object-centric-observation process-attribution multi-clock-conformance)

  @type admission :: %{finding: map(), admission_receipt: map()}

  # RFC-SA2A-001 S42: every code carried in `{:refused_process_finding, code,
  # detail}` is classified, contributed to `AshA2A.Semantic.Refusal.mapping/0`
  # through the `__sa2a_refusal_codes__/0` provider hook.
  @refusal_codes %{
    invalid_envelope: :refused_structure,
    identity_mismatch: :refused_identity,
    private_ontology: :refused_namespace,
    invalid_producer_repository: :refused_provenance,
    invalid_producer_sha: :refused_provenance,
    invalid_digest: :refused_structure,
    invalid_field: :refused_structure,
    unsupported_value: :refused_namespace,
    stale_or_mismatched_subject: :refused_identity
  }

  @doc false
  def __sa2a_refusal_codes__, do: @refusal_codes

  @spec admit(map(), keyword()) :: {:ok, admission()} | {:error, term()}
  def admit(finding, opts \\ [])

  def admit(finding, opts) when is_map(finding) and is_list(opts) do
    finding = json_value(finding)

    producer =
      case Map.get(finding, "producer", %{}) do
        %{} = map -> map
        _ -> %{}
      end

    with :ok <- equal(:schema, finding["schema"], @schema),
         :ok <- equal(:authority, finding["authority"], "NONE"),
         :ok <- public_ontology(finding),
         :ok <- repository(producer["repository"]),
         :ok <- producer_sha(producer["sha"]),
         :ok <- digest(:producer_receipt_digest, producer["receipt_digest"]),
         :ok <- digest(:evidence_digest, finding["evidence_digest"]),
         :ok <- nonempty(:semantic_subject, finding["semantic_subject"]),
         :ok <- nonempty(:process_subject, finding["process_subject"]),
         :ok <- member(:finding_type, finding["finding_type"], @finding_types),
         :ok <- nonempty(:horizon, finding["horizon"]),
         :ok <-
           member(
             :requested_candidate_class,
             finding["requested_candidate_class"],
             @candidate_classes
           ),
         {:ok, allowed_evidence} <- evidence_classes(opts),
         :ok <- member(:evidence_class, finding["evidence_class"], allowed_evidence),
         :ok <- expected(:repository, producer["repository"], opts[:expected_repository]),
         :ok <- expected(:producer_sha, producer["sha"], opts[:expected_producer_sha]),
         :ok <-
           expected(
             :producer_receipt_digest,
             producer["receipt_digest"],
             opts[:expected_producer_receipt_digest]
           ),
         :ok <-
           expected(
             :semantic_subject,
             finding["semantic_subject"],
             opts[:expected_semantic_subject]
           ),
         :ok <-
           expected(:process_subject, finding["process_subject"], opts[:expected_process_subject]) do
      finding_digest = canonical_digest(finding)

      receipt = %{
        "schema" => @receipt_schema,
        "finding_digest" => finding_digest,
        "producer" => producer,
        "evidence_digest" => finding["evidence_digest"],
        "evidence_class" => finding["evidence_class"],
        "semantic_subject" => finding["semantic_subject"],
        "process_subject" => finding["process_subject"],
        "disposition" => "CANDIDATE",
        "standing" => "UNKNOWN",
        "authority" => "NONE"
      }

      {:ok, %{finding: finding, admission_receipt: receipt}}
    end
  end

  def admit(_finding, _opts),
    do: refuse(:invalid_envelope, "finding must be a map")

  @doc "Canonical SHA-256 identity used for the admitted finding envelope."
  @spec canonical_digest(term()) :: String.t()
  def canonical_digest(value) do
    "sha256:" <>
      (:crypto.hash(:sha256, canonical_json(json_value(value)))
       |> Base.encode16(case: :lower))
  end

  defp evidence_classes(opts) do
    case Keyword.get(opts, :allowed_evidence_classes) do
      nil ->
        {:ok, @evidence_classes}

      classes when is_list(classes) ->
        if Enum.all?(classes, &(is_binary(&1) or is_atom(&1))) do
          {:ok, Enum.map(classes, &to_string/1)}
        else
          refuse(:invalid_field, %{field: :allowed_evidence_classes, value: classes})
        end

      other ->
        refuse(:invalid_field, %{field: :allowed_evidence_classes, value: other})
    end
  end

  defp public_ontology(%{"ontology_scope" => "public"}), do: :ok

  defp public_ontology(%{"ontology_scope" => scope}),
    do:
      refuse(
        :private_ontology,
        "ontology_scope must be explicitly \"public\" (got #{inspect(scope)})"
      )

  defp public_ontology(_),
    do:
      refuse(
        :private_ontology,
        "explicit ontology_scope \"public\" is required at the public finding boundary"
      )

  defp repository(value) when is_binary(value) do
    case String.split(value, "/", parts: 3) do
      [owner, name] when owner != "" and name != "" -> :ok
      _ -> refuse(:invalid_producer_repository, value)
    end
  end

  defp repository(value), do: refuse(:invalid_producer_repository, value)

  defp producer_sha(value) when is_binary(value) do
    if Regex.match?(@sha, value),
      do: :ok,
      else: refuse(:invalid_producer_sha, value)
  end

  defp producer_sha(value), do: refuse(:invalid_producer_sha, value)

  defp digest(field, value) when is_binary(value) do
    if Regex.match?(@digest, value),
      do: :ok,
      else: refuse(:invalid_digest, %{field: field, value: value})
  end

  defp digest(field, value), do: refuse(:invalid_digest, %{field: field, value: value})

  defp nonempty(_field, value) when is_binary(value) and value != "", do: :ok
  defp nonempty(field, value), do: refuse(:invalid_field, %{field: field, value: value})

  defp member(field, value, allowed) do
    if value in allowed,
      do: :ok,
      else: refuse(:unsupported_value, %{field: field, value: value, allowed: allowed})
  end

  defp equal(_field, value, value), do: :ok

  defp equal(field, actual, expected),
    do: refuse(:identity_mismatch, %{field: field, expected: expected, actual: actual})

  defp expected(field, _actual, nil),
    do: refuse(:stale_or_mismatched_subject, %{field: field, expected: :required, actual: nil})

  defp expected(_field, expected, expected) when is_binary(expected) and expected != "", do: :ok

  defp expected(field, actual, expected),
    do: refuse(:stale_or_mismatched_subject, %{field: field, expected: expected, actual: actual})

  defp refuse(code, detail), do: {:error, {:refused_process_finding, code, detail}}

  defp json_value(value) when is_map(value) do
    value
    |> Enum.map(fn {key, item} -> {json_key(key), json_value(item)} end)
    |> Map.new()
  end

  defp json_value(value) when is_list(value), do: Enum.map(value, &json_value/1)
  defp json_value(value) when is_tuple(value), do: value |> Tuple.to_list() |> json_value()
  defp json_value(true), do: true
  defp json_value(false), do: false
  defp json_value(nil), do: nil
  defp json_value(value) when is_atom(value), do: Atom.to_string(value)
  defp json_value(value) when is_number(value), do: value

  defp json_value(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: "base64:" <> Base.encode64(value))

  # pids, refs, ports, funs: total, deterministic-per-term, never raising.
  defp json_value(value), do: inspect(value)

  defp json_key(key) when is_binary(key), do: json_value(key)
  defp json_key(key) when is_atom(key) or is_number(key), do: to_string(key)
  defp json_key(key), do: inspect(key)

  defp canonical_json(value) when is_map(value) do
    entries =
      value
      |> Enum.map(fn {key, item} -> {to_string(key), item} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {key, item} ->
        JSON.encode!(key) <> ":" <> canonical_json(item)
      end)

    "{" <> entries <> "}"
  end

  defp canonical_json(value) when is_list(value),
    do: "[" <> Enum.map_join(value, ",", &canonical_json/1) <> "]"

  defp canonical_json(true), do: "true"
  defp canonical_json(false), do: "false"
  defp canonical_json(nil), do: "null"
  defp canonical_json(value), do: JSON.encode!(value)
end

defmodule AshA2A.Gall.ProcessFinding.Intervention do
  @moduledoc """
  GALL-030 bounded process intervention over an admitted `AshA2A.Gall.ProcessFinding`.

  Preserved alternative to the canonical `AshA2A.Gall.ProcessIntervention`
  (lib/ash_a2a/gall/process_intervention.ex, `admit/2` + `intervene/5`). It was
  developed on `gall/process-autonomics-v26.9.19` under the same module name;
  it is renamed here so the two GALL-029/030 designs coexist until a court
  selects one. This variant binds `target`, `plan_digest` and an
  `intended_effect` of `{gall_finding_digest, target, scope, budget}` into the
  prepared receipt and requires exact `target`/`scope`/`budget` authority
  constraints.

  The finding can CONSTRUCT a command candidate but grants no DO authority.
  Actual consequence routes exactly once through AshA2A.CommandBus after an
  independently supplied Authority matches capability, target, scope and
  budget. A verified independent postcondition is mandatory for
  `postcondition_standing: "VERIFIED"` / `standing: "PARTIAL_ALIVE"` (never
  `"ALIVE"` without observed green exact-head CI); otherwise the observed
  consequence is returned with `disposition: "ROLLBACK_CANDIDATE"` and
  canonical `standing: "BLOCKED"` rather than promoted.
  """

  alias AshA2A.{Authority, Command, CommandBus, Postcondition, Receipt}

  @schema "ash_a2a.gall.process-intervention/v26.9.18"

  # RFC-SA2A-001 S42: every reason carried in `{:refused_process_intervention,
  # reason}` / `%{code: :process_intervention_refused, detail: reason}` is
  # classified, contributed to `AshA2A.Semantic.Refusal.mapping/0` through the
  # `__sa2a_refusal_codes__/0` provider hook. The authority/observer classes
  # match the canonical GALL-029/030 path (`independent_observer_required`,
  # `authority_mismatch` -> `:refused_authority`).
  @refusal_codes %{
    process_intervention_refused: :refused_authority,
    invalid_admission: :refused_structure,
    invalid_intervention_request: :refused_structure,
    finding_not_candidate: :refused_meta_rigor,
    finding_has_authority: :refused_authority,
    candidate_class_mismatch: :refused_plan,
    candidate_not_admitted: :refused_meta_rigor,
    postcondition_required: :refused_authority,
    independent_postcondition_unverified: :refused_authority,
    target_mismatch: :refused_identity,
    authority_identity_mismatch: :refused_authority,
    authority_constraint_mismatch: :refused_authority,
    missing_field: :refused_structure,
    invalid_field: :refused_structure
  }

  @doc false
  def __sa2a_refusal_codes__, do: @refusal_codes

  @spec construct(AshA2A.Gall.ProcessFinding.admission(), keyword() | map()) ::
          {:ok, map()} | {:error, term()}
  def construct(%{finding: finding, admission_receipt: admission}, attrs)
      when is_map(attrs) or is_list(attrs) do
    with {:ok, attrs} <- normalize_attrs(attrs),
         :ok <- ensure_equal(admission["disposition"], "CANDIDATE", :finding_not_candidate),
         :ok <- ensure_equal(admission["standing"], "UNKNOWN", :finding_not_candidate),
         :ok <- ensure_equal(admission["authority"], "NONE", :finding_has_authority),
         :ok <-
           ensure_equal(
             finding["requested_candidate_class"],
             "construct_command",
             :candidate_class_mismatch
           ),
         {:ok, capability_id} <- derive_capability(finding, attrs),
         {:ok, target} <- required_string(attrs, :target),
         {:ok, principal_id} <- required(attrs, :principal_id),
         {:ok, agent_id} <- required(attrs, :agent_id),
         {:ok, command_id} <- required(attrs, :command_id),
         {:ok, scope} <- required(attrs, :scope),
         {:ok, budget} <- required(attrs, :budget),
         {:ok, base_metadata} <- normalize_metadata(attrs) do
      metadata =
        base_metadata
        |> Map.put(:candidate_digest, admission["finding_digest"])
        |> Map.put(:gall_finding_digest, admission["finding_digest"])
        |> Map.put(:idempotency_key, "gall:" <> admission["finding_digest"])

      command =
        Command.new(capability_id,
          command_id: command_id,
          agent_id: agent_id,
          principal_id: principal_id,
          task_id: Map.get(attrs, :task_id, Map.get(attrs, "task_id")),
          input: Map.get(attrs, :input, Map.get(attrs, "input", %{})),
          metadata: metadata
        )

      {:ok,
       %{
         schema: @schema,
         finding_digest: admission["finding_digest"],
         command: command,
         target: target,
         scope: scope,
         budget: budget,
         authority: "NONE",
         disposition: "CANDIDATE",
         standing: "UNKNOWN"
       }}
    else
      {:error, reason} -> refusal(reason)
    end
  end

  def construct(_admission, _attrs), do: refusal(:invalid_admission)

  @spec execute(map(), AshA2A.Protocol.Message.t(), module(), Authority.t(), keyword()) ::
          {:ok, map()} | {:error, map()}
  def execute(candidate, message, resource_or_domain, authority, opts \\ [])

  def execute(
        candidate,
        %AshA2A.Protocol.Message{} = message,
        resource_or_domain,
        %Authority{} = authority,
        opts
      ) do
    with :ok <- candidate_ready(candidate),
         :ok <- target_matches(candidate.target, resource_or_domain),
         :ok <- authority_matches(candidate, authority),
         {:ok, postcondition} <- require_postcondition(opts) do
      command = authorize(candidate.command, authority)

      bus_opts =
        opts
        |> Keyword.put(:postcondition, postcondition)
        |> Keyword.put(:target, candidate.target)
        |> Keyword.put(:plan_digest, candidate.finding_digest)
        |> Keyword.put(
          :intended_effect,
          %{
            gall_finding_digest: candidate.finding_digest,
            target: candidate.target,
            scope: candidate.scope,
            budget: candidate.budget
          }
        )
        |> Keyword.put_new(:idempotency_key, "gall:" <> candidate.finding_digest)

      case CommandBus.run(command, message, resource_or_domain, bus_opts) do
        {:ok, %Receipt{} = receipt} ->
          case get_in(receipt.metadata, [:postcondition]) do
            %{status: :verified, independent: true} ->
              {:ok,
               %{
                 standing: "PARTIAL_ALIVE",
                 postcondition_standing: "VERIFIED",
                 finding_digest: candidate.finding_digest,
                 receipt: receipt
               }}

            status ->
              {:error,
               %{
                 code: :independent_postcondition_unverified,
                 disposition: "ROLLBACK_CANDIDATE",
                 standing: "BLOCKED",
                 finding_digest: candidate.finding_digest,
                 postcondition_status: status,
                 receipt: receipt
               }}
          end

        {:error, %{receipt: %Receipt{} = receipt} = error} ->
          {:error,
           error
           |> Map.put(:disposition, "ROLLBACK_CANDIDATE")
           |> Map.put(:standing, "BLOCKED")
           |> Map.put(:finding_digest, candidate.finding_digest)
           |> Map.put(:receipt, receipt)}

        {:error, error} when is_map(error) ->
          {:error,
           error
           |> Map.put_new(:standing, "REFUSED")
           |> Map.put(:finding_digest, candidate.finding_digest)}

        other ->
          {:error,
           %{
             code: :unexpected_command_bus_result,
             standing: "REFUSED",
             finding_digest: candidate.finding_digest,
             detail: inspect(other)
           }}
      end
    else
      {:error, reason} -> refusal_map(reason)
    end
  end

  def execute(_candidate, _message, _resource_or_domain, _authority, _opts),
    do: refusal_map(:invalid_intervention_request)

  defp candidate_ready(%{
         schema: @schema,
         authority: "NONE",
         disposition: "CANDIDATE",
         standing: "UNKNOWN",
         command: %Command{}
       }),
       do: :ok

  defp candidate_ready(_), do: {:error, :candidate_not_admitted}

  defp normalize_attrs(%{} = attrs), do: {:ok, attrs}

  defp normalize_attrs(attrs) when is_list(attrs) do
    if Enum.all?(attrs, &match?({_, _}, &1)),
      do: {:ok, Map.new(attrs)},
      else: {:error, :invalid_intervention_request}
  end

  defp normalize_metadata(attrs) do
    raw =
      case Map.fetch(attrs, :metadata) do
        {:ok, value} -> value
        :error -> Map.get(attrs, "metadata", %{})
      end

    case raw do
      %{} = m ->
        {:ok, m}

      list when is_list(list) ->
        if Keyword.keyword?(list),
          do: {:ok, Map.new(list)},
          else: {:error, {:invalid_field, :metadata}}

      _ ->
        {:error, {:invalid_field, :metadata}}
    end
  end

  defp ensure_equal(actual, expected, _reason) when actual == expected, do: :ok
  defp ensure_equal(_actual, _expected, reason), do: {:error, reason}

  defp require_postcondition(opts) when is_list(opts) do
    case Keyword.get(opts, :postcondition) do
      %Postcondition{} = postcondition -> {:ok, postcondition}
      _ -> {:error, :postcondition_required}
    end
  end

  defp require_postcondition(_), do: {:error, :postcondition_required}

  defp derive_capability(finding, attrs) do
    rules = Map.get(attrs, :admission_rules, Map.get(attrs, "admission_rules"))
    requested = Map.get(attrs, :capability_id, Map.get(attrs, "capability_id"))

    key =
      case finding["vocabulary"] do
        nil -> {finding["finding_type"], finding["requested_candidate_class"]}
        vocab -> {vocab, finding["finding_type"], finding["requested_candidate_class"]}
      end

    with true <- is_map(rules) || {:error, {:missing_field, :admission_rules}},
         value when is_binary(value) and value != "" <-
           Map.get(rules, key) || {:error, {:invalid_field, :admission_rules}},
         true <-
           (is_nil(requested) or requested == value) || {:error, :capability_mismatch} do
      {:ok, value}
    else
      {:error, _} = error -> error
      _ -> {:error, {:invalid_field, :admission_rules}}
    end
  end

  defp target_matches(target, resource_or_domain) do
    actual = inspect(resource_or_domain)
    if target == actual, do: :ok, else: {:error, {:target_mismatch, target, actual}}
  end

  defp authority_matches(candidate, authority) do
    command = candidate.command

    with true <-
           Authority.admits?(authority, %{
             principal_id: command.principal_id,
             capability_id: command.capability_id
           }) || {:error, :authority_identity_mismatch},
         :ok <- exact_constraint(authority, :target, candidate.target),
         :ok <- exact_constraint(authority, :scope, candidate.scope),
         :ok <- exact_constraint(authority, :budget, candidate.budget) do
      :ok
    end
  end

  defp exact_constraint(%Authority{constraints: constraints}, key, expected) do
    actual = Map.get(constraints, key, Map.get(constraints, to_string(key)))

    if actual == expected,
      do: :ok,
      else: {:error, {:authority_constraint_mismatch, key, expected, actual}}
  end

  defp authorize(%Command{} = command, %Authority{} = authority) do
    Command.new(command.capability_id,
      command_id: command.command_id,
      agent_id: command.agent_id,
      principal_id: command.principal_id,
      task_id: command.task_id,
      authority: authority,
      input: command.input,
      submitted_at: command.submitted_at,
      metadata: command.metadata
    )
  end

  defp required(attrs, key) do
    value = Map.get(attrs, key, Map.get(attrs, to_string(key)))
    if is_nil(value), do: {:error, {:missing_field, key}}, else: {:ok, value}
  end

  defp required_string(attrs, key) do
    with {:ok, value} <- required(attrs, key),
         true <- is_binary(value) and value != "" do
      {:ok, value}
    else
      false -> {:error, {:invalid_field, key}}
      {:error, _} = error -> error
    end
  end

  defp refusal(reason), do: {:error, {:refused_process_intervention, reason}}

  defp refusal_map(reason) do
    %{
      code: :process_intervention_refused,
      detail: reason,
      standing: "REFUSED"
    }
    |> then(&{:error, &1})
  end
end
