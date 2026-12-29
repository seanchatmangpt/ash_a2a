# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.PolicyPopulation do
  @moduledoc """
  Candidate-only weighted population of policy phenotypes.

  The population, not one controller instance, is the design object. This
  module carries that object across SA2A without conflating behavioral
  distribution with capability authority.

  Population kinds:

    * :homogeneous -- exactly one phenotype
    * :incidental -- observed variation, not deliberately designed
    * :engineered -- deliberately selected static distribution
    * :adaptive -- phenotypes carry reaction norms and may be conditioned

  A population never grants anything. Consequence remains behind the existing
  CommandBus/BRCE boundary.
  """

  alias AshA2A.Semantic.CanonicalTermDigest
  alias AshA2A.Semantic.PolicyPhenotype

  @kinds [:homogeneous, :incidental, :engineered, :adaptive]
  @transport_keys ~w(kind members evidence_refs diversity authority_semantics)
  @member_transport_keys ~w(phenotype phenotype_digest weight)

  @enforce_keys [:kind, :members]
  defstruct [:kind, :members, evidence_refs: []]

  @schema_fields MapSet.new([
                   :__struct__,
                   :kind,
                   :members,
                   :evidence_refs
                 ])

  @forbidden_exact ~w(
    authority permission execution_grant execution_authority grant token credential
    lease privilege admin sudo do
  )

  @forbidden_axes MapSet.new([
                    "authority",
                    "permission",
                    "execution_grant",
                    "execution_authority",
                    "do"
                  ])

  @forbidden_tokens MapSet.new([
                      "do",
                      "does",
                      "authority",
                      "authorities",
                      "authorization",
                      "authorizations",
                      "authorize",
                      "authorized",
                      "permission",
                      "permissions",
                      "permitted",
                      "grant",
                      "grants",
                      "granted",
                      "granting",
                      "grantee",
                      "grantor",
                      "lease",
                      "leases",
                      "leased",
                      "leasing",
                      "credential",
                      "credentials",
                      "token",
                      "tokens",
                      "privilege",
                      "privileges",
                      "privileged",
                      "sudo",
                      "superuser",
                      "admin",
                      "admins",
                      "administrator",
                      "administrators"
                    ])

  @max_token_bytes 14
  @max_root_bytes 6

  @leet_i %{?0 => ?o, ?1 => ?i, ?3 => ?e, ?4 => ?a, ?5 => ?s, ?7 => ?t, ?8 => ?b}
  @leet_l Map.put(@leet_i, ?1, ?l)

  @forbidden_stems [
    "authori",
    "authoris",
    "permission",
    "permit",
    "privileg",
    "credential",
    "entitle"
  ]

  @forbidden_affixes ["grant", "lease", "token"]
  @forbidden_suffixes Enum.flat_map(@forbidden_affixes, &[&1, &1 <> "s"])
  @benign_affix_words MapSet.new([
                        "fragrant",
                        "flagrant",
                        "vagrant",
                        "migrant",
                        "emigrant",
                        "immigrant",
                        "release",
                        "please"
                      ])

  @homoglyphs %{
    "\u0430" => "a",
    "\u0431" => "b",
    "\u0432" => "b",
    "\u0435" => "e",
    "\u0451" => "e",
    "\u0433" => "r",
    "\u0456" => "i",
    "\u0457" => "i",
    "\u0458" => "j",
    "\u043A" => "k",
    "\u043C" => "m",
    "\u043D" => "h",
    "\u043E" => "o",
    "\u0440" => "p",
    "\u0441" => "c",
    "\u0442" => "t",
    "\u0443" => "y",
    "\u0445" => "x",
    "\u0455" => "s",
    "\u0501" => "d",
    "\u04BB" => "h",
    "\u04CF" => "l",
    "\u0261" => "g",
    "\u0131" => "i",
    "\u0251" => "a",
    "\u0237" => "j",
    "\u03B1" => "a",
    "\u03B5" => "e",
    "\u03B9" => "i",
    "\u03BA" => "k",
    "\u03BD" => "v",
    "\u03BF" => "o",
    "\u03C1" => "p",
    "\u03C4" => "t",
    "\u03C5" => "u",
    "\u03C7" => "x"
  }

  @type kind :: :homogeneous | :incidental | :engineered | :adaptive
  @type member :: %{required(:phenotype) => PolicyPhenotype.t(), required(:weight) => number()}

  @type t :: %__MODULE__{
          kind: kind(),
          members: [member()],
          evidence_refs: [String.t()]
        }

  @type refusal_code ::
          :invalid_policy_population
          | :invalid_population_kind
          | :population_requires_member
          | :homogeneous_population_requires_one_phenotype
          | :adaptive_population_requires_reaction_norm
          | :invalid_population_weight
          | :policy_population_digest_mismatch
          | :population_authority_smuggling

  @spec new(kind(), [member() | {PolicyPhenotype.t(), number()}], keyword()) ::
          {:ok, t()} | {:error, %{code: refusal_code(), detail: term()}}
  def new(kind, members, opts \\ [])

  def new(kind, members, opts) when is_list(members) and is_list(opts) do
    with :ok <- check_proper_list(opts, :expected_kind_members_and_keyword_options),
         :ok <- check_proper_list(members, {:invalid_members, members}),
         {:ok, kind} <- normalize_kind(kind),
         {:ok, members} <- normalize_members(members),
         :ok <- validate_kind_members(kind, members),
         {:ok, evidence_refs} <- normalize_evidence_refs(Keyword.get(opts, :evidence_refs, [])) do
      validate(%__MODULE__{
        kind: kind,
        members: members,
        evidence_refs: evidence_refs
      })
    end
  end

  def new(_kind, _members, _opts),
    do: refuse(:invalid_policy_population, :expected_kind_members_and_keyword_options)

  @doc "Population kinds admitted by this profile."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "Normalized positive member weights in declared member order."
  @spec normalized_weights(t()) :: [float()]
  def normalized_weights(%__MODULE__{members: members}) do
    total = Enum.reduce(members, 0.0, fn %{weight: weight}, acc -> acc + weight end)
    Enum.map(members, fn %{weight: weight} -> weight / total end)
  end

  @doc """
  Weighted geometric disparity plus inverse-Simpson effective complexity.

  Disparity and complexity remain separate because member count alone does not
  measure how behaviorally different the members actually are.
  """
  @spec diversity(t()) :: %{disparity: float(), complexity: float()}
  def diversity(%__MODULE__{} = population) do
    weights = normalized_weights(population)

    indexed =
      population.members
      |> Enum.with_index()
      |> Enum.map(fn {%{phenotype: phenotype}, index} ->
        {phenotype.condition, Enum.at(weights, index)}
      end)

    {weighted_distance, pair_weight} =
      indexed
      |> Enum.with_index()
      |> Enum.reduce({0.0, 0.0}, fn {{left_condition, left_weight}, left_index},
                                    {distance_acc, weight_acc} ->
        indexed
        |> Enum.drop(left_index + 1)
        |> Enum.reduce({distance_acc, weight_acc}, fn {right_condition, right_weight},
                                                      {inner_distance, inner_weight} ->
          distance = condition_distance(left_condition, right_condition)
          weight = left_weight * right_weight
          {inner_distance + weight * distance, inner_weight + weight}
        end)
      end)

    disparity =
      if pair_weight == 0.0,
        do: 0.0,
        else: weighted_distance / pair_weight

    complexity =
      1.0 /
        Enum.reduce(weights, 0.0, fn weight, acc ->
          acc + weight * weight
        end)

    %{disparity: disparity, complexity: complexity}
  end

  @doc "Apply each member phenotype's reaction norm for one environmental cue."
  @spec condition(t(), number()) ::
          {:ok, t()} | {:error, %{code: atom(), detail: term()}}
  def condition(%__MODULE__{kind: :adaptive} = population, cue) when is_number(cue) do
    with {:ok, population} <- validate(population) do
      population.members
      |> Enum.reduce_while({:ok, []}, fn %{phenotype: phenotype, weight: weight}, {:ok, acc} ->
        case PolicyPhenotype.condition(phenotype, cue) do
          {:ok, conditioned} ->
            {:cont, {:ok, [%{phenotype: conditioned, weight: weight} | acc]}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
      |> case do
        {:ok, members} ->
          {:ok, %{population | members: Enum.reverse(members)}}

        {:error, _} = error ->
          error
      end
    end
  end

  def condition(%__MODULE__{} = population, cue) when is_number(cue),
    do: validate(population)

  def condition(%__MODULE__{}, other),
    do: refuse(:invalid_policy_population, {:cue_must_be_numeric, other})

  def condition(other, _cue),
    do: refuse(:invalid_policy_population, {:expected_policy_population, other})

  @doc "Canonical transport representation. No member can carry a grant."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = population) do
    %{
      "kind" => Atom.to_string(population.kind),
      "members" =>
        Enum.map(population.members, fn %{phenotype: phenotype, weight: weight} ->
          %{
            "phenotype" => PolicyPhenotype.to_map(phenotype),
            "phenotype_digest" => PolicyPhenotype.digest(phenotype),
            "weight" => weight
          }
        end),
      "evidence_refs" => population.evidence_refs,
      "diversity" =>
        population
        |> diversity()
        |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end),
      "authority_semantics" => %{
        "candidate_only" => true,
        "population_has_authority" => false,
        "execution_authority" => "external_command_bus_brce"
      }
    }
  end

  @doc "Canonical term identity of the entire population."
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = population), do: CanonicalTermDigest.digest(to_map(population))

  @doc "Decode the canonical map and optionally verify the expected population digest."
  @spec from_map(map(), String.t() | nil) ::
          {:ok, t()} | {:error, %{code: atom(), detail: term()}}
  def from_map(map, expected_digest \\ nil)

  def from_map(map, expected_digest) when is_map(map) and not is_struct(map) do
    raw_members = value(map, "members", [])

    with :ok <- reject_authority_smuggling(map),
         :ok <- reject_unknown_transport_keys(map),
         {:ok, kind} <- normalize_kind(value(map, "kind")),
         :ok <- validate_members_list(raw_members),
         {:ok, members} <- decode_members(raw_members),
         {:ok, population} <-
           new(kind, members, evidence_refs: List.wrap(value(map, "evidence_refs", []))),
         :ok <- verify_expected_digest(population, expected_digest) do
      {:ok, population}
    end
  end

  def from_map(other, _expected_digest), do: refuse(:invalid_policy_population, other)

  @doc "A population is candidate state, never an authority grant."
  @spec grant?(t()) :: false
  def grant?(%__MODULE__{}), do: false

  @spec standing(t()) :: :candidate
  def standing(%__MODULE__{}), do: :candidate

  @spec actuation_boundary() :: :external_command_bus_brce
  def actuation_boundary, do: :external_command_bus_brce

  defp validate(%__MODULE__{} = population) do
    with :ok <- validate_shape(population),
         :ok <- validate_kind(population.kind),
         :ok <- validate_members(population.members),
         :ok <- validate_kind_members(population.kind, population.members),
         :ok <- validate_evidence_refs(population.evidence_refs) do
      {:ok, population}
    end
  end

  defp validate_shape(%__MODULE__{} = population) do
    population
    |> Map.keys()
    |> Enum.sort()
    |> Enum.find(&(not MapSet.member?(@schema_fields, &1)))
    |> case do
      nil -> :ok
      key -> refuse(:invalid_policy_population, {:unknown_field, key})
    end
  end

  defp validate_kind(kind) when kind in @kinds, do: :ok
  defp validate_kind(other), do: refuse(:invalid_population_kind, other)

  defp validate_members(members) when is_list(members) do
    cond do
      not proper_list?(members) ->
        refuse(:invalid_policy_population, {:invalid_members, members})

      members == [] ->
        refuse(:population_requires_member, [])

      true ->
        Enum.reduce_while(members, :ok, fn
          %{phenotype: %PolicyPhenotype{}, weight: weight} = member, :ok
          when map_size(member) == 2 and is_number(weight) and weight > 0 ->
            {:cont, :ok}

          %{phenotype: %PolicyPhenotype{}, weight: _weight} = member, :ok
          when map_size(member) == 2 ->
            {:halt, refuse(:invalid_population_weight, member)}

          member, :ok ->
            {:halt, refuse(:invalid_policy_population, {:invalid_member, member})}
        end)
    end
  end

  defp validate_members(other),
    do: refuse(:invalid_policy_population, {:invalid_members, other})

  defp validate_members_list(members) when is_list(members) do
    if proper_list?(members),
      do: :ok,
      else: refuse(:invalid_policy_population, {:members, members})
  end

  defp validate_members_list(other),
    do: refuse(:invalid_policy_population, {:members, other})

  defp check_proper_list(list, detail) do
    if proper_list?(list), do: :ok, else: refuse(:invalid_policy_population, detail)
  end

  defp normalize_kind(kind) when kind in @kinds, do: {:ok, kind}

  defp normalize_kind(kind) when is_binary(kind) do
    case kind do
      "homogeneous" -> {:ok, :homogeneous}
      "incidental" -> {:ok, :incidental}
      "engineered" -> {:ok, :engineered}
      "adaptive" -> {:ok, :adaptive}
      other -> refuse(:invalid_population_kind, other)
    end
  end

  defp normalize_kind(other), do: refuse(:invalid_population_kind, other)

  defp normalize_members(members) do
    members
    |> Enum.reduce_while({:ok, []}, fn member, {:ok, acc} ->
      case normalize_member(member) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, _} = error -> error
    end
  end

  defp normalize_member(%{phenotype: %PolicyPhenotype{} = phenotype, weight: weight} = member)
       when map_size(member) == 2 and is_number(weight) and weight > 0,
       do: {:ok, %{phenotype: phenotype, weight: weight * 1.0}}

  defp normalize_member(%{phenotype: %PolicyPhenotype{}, weight: weight} = member)
       when map_size(member) != 2 and is_number(weight) and weight > 0,
       do: refuse(:invalid_policy_population, {:invalid_member, member})

  defp normalize_member({%PolicyPhenotype{} = phenotype, weight})
       when is_number(weight) and weight > 0,
       do: {:ok, %{phenotype: phenotype, weight: weight * 1.0}}

  defp normalize_member(member), do: refuse(:invalid_population_weight, member)

  defp validate_kind_members(_kind, []), do: refuse(:population_requires_member, [])

  defp validate_kind_members(:homogeneous, members) when length(members) != 1,
    do: refuse(:homogeneous_population_requires_one_phenotype, length(members))

  defp validate_kind_members(:adaptive, members) do
    if Enum.all?(members, fn %{phenotype: phenotype} ->
         is_map(phenotype.reaction_norms) and not is_struct(phenotype.reaction_norms) and
           map_size(phenotype.reaction_norms) > 0
       end),
       do: :ok,
       else: refuse(:adaptive_population_requires_reaction_norm, :member_without_reaction_norm)
  end

  defp validate_kind_members(_kind, _members), do: :ok

  defp normalize_evidence_refs(refs) do
    wrapped = List.wrap(refs)

    with :ok <- validate_evidence_refs(wrapped) do
      {:ok, wrapped}
    end
  end

  defp validate_evidence_refs(refs) when is_list(refs) do
    if proper_list?(refs) do
      case Enum.find(refs, &(not (is_binary(&1) and byte_size(&1) > 0))) do
        nil -> :ok
        ref -> refuse(:invalid_policy_population, {:invalid_evidence_ref, ref})
      end
    else
      refuse(:invalid_policy_population, {:invalid_evidence_ref, refs})
    end
  end

  defp validate_evidence_refs(refs),
    do: refuse(:invalid_policy_population, {:invalid_evidence_ref, refs})

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp decode_members(members) when is_list(members) do
    if proper_list?(members) do
      members
      |> Enum.reduce_while({:ok, []}, fn member, {:ok, acc} ->
        case decode_member(member) do
          {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
        {:error, _} = error -> error
      end
    else
      refuse(:invalid_policy_population, {:members, members})
    end
  end

  defp decode_members(other), do: refuse(:invalid_policy_population, {:members, other})

  defp decode_member(member) when is_map(member) and not is_struct(member) do
    with :ok <- reject_unknown_keys(member, @member_transport_keys),
         {:ok, phenotype_map} <- fetch_member_phenotype_map(member),
         {:ok, expected} <- fetch_member_phenotype_digest(member),
         {:ok, weight} <- fetch_member_weight(member),
         {:ok, phenotype} <- PolicyPhenotype.from_map(phenotype_map, expected) do
      normalize_member({phenotype, weight})
    end
  end

  defp decode_member(other),
    do: refuse(:invalid_policy_population, {:invalid_member, other})

  defp fetch_member_phenotype_map(member) do
    case value(member, "phenotype") do
      phenotype_map when is_map(phenotype_map) and not is_struct(phenotype_map) ->
        {:ok, phenotype_map}

      other ->
        refuse(:invalid_policy_population, {:invalid_member_phenotype, other})
    end
  end

  defp fetch_member_phenotype_digest(member) do
    case value(member, "phenotype_digest") do
      expected when is_binary(expected) ->
        {:ok, expected}

      other ->
        refuse(:invalid_policy_population, {:invalid_member_phenotype_digest, other})
    end
  end

  defp fetch_member_weight(member) do
    case value(member, "weight") do
      weight when is_number(weight) ->
        {:ok, weight}

      other ->
        refuse(:invalid_population_weight, other)
    end
  end

  defp reject_authority_smuggling(map) do
    expected = %{
      "candidate_only" => true,
      "population_has_authority" => false,
      "execution_authority" => "external_command_bus_brce"
    }

    # Inspect both string and atom forms so a forged `:authority_semantics`
    # next to a canonical `"authority_semantics"` cannot hide behind `value/3`.
    forged =
      ["authority_semantics", :authority_semantics]
      |> Enum.filter(&Map.has_key?(map, &1))
      |> Enum.map(&Map.fetch!(map, &1))
      |> Enum.find(&(&1 != expected))

    if forged != nil do
      refuse(:population_authority_smuggling, {:authority_semantics, forged})
    else
      payload =
        map
        |> Map.delete("authority_semantics")
        |> Map.delete(:authority_semantics)

      payload
      |> population_transport_keys()
      |> Enum.reduce_while(:ok, fn key, :ok ->
        cond do
          not (is_binary(key) or is_atom(key)) ->
            {:halt, refuse(:invalid_policy_population, {:invalid_key, key})}

          authority_named_key?(key) ->
            {:halt, refuse(:population_authority_smuggling, key)}

          true ->
            {:cont, :ok}
        end
      end)
    end
  end

  defp reject_unknown_transport_keys(map), do: reject_unknown_keys(map, @transport_keys)

  defp reject_unknown_keys(map, allowed) do
    keys = map |> Map.keys() |> Enum.sort()
    names = Enum.map(keys, &key_name/1)

    case Enum.find(keys, &(key_name(&1) not in allowed)) do
      nil ->
        duplicates = names -- Enum.uniq(names)

        if duplicates == [],
          do: :ok,
          else: refuse(:invalid_policy_population, {:duplicate_key, duplicates})

      key ->
        refuse(:invalid_policy_population, {:unknown_key, key})
    end
  end

  defp verify_expected_digest(_population, nil), do: :ok

  defp verify_expected_digest(population, expected) when is_binary(expected) do
    actual = digest(population)

    if byte_size(actual) == byte_size(expected) and :crypto.hash_equals(actual, expected),
      do: :ok,
      else: refuse(:policy_population_digest_mismatch, %{expected: expected, actual: actual})
  end

  defp verify_expected_digest(_population, other),
    do: refuse(:invalid_policy_population, {:expected_digest, other})

  defp condition_distance(left, right) do
    axes =
      left
      |> Map.keys()
      |> Kernel.++(Map.keys(right))
      |> Enum.uniq()

    axes
    |> Enum.reduce(0.0, fn axis, acc ->
      delta = Map.get(left, axis, 0.0) - Map.get(right, axis, 0.0)
      acc + delta * delta
    end)
    |> :math.sqrt()
  end

  defp value(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, String.to_existing_atom(key), default))
  rescue
    ArgumentError -> Map.get(map, key, default)
  end

  defp population_transport_keys(value, context \\ :root)

  defp population_transport_keys(value, context) when is_map(value) and not is_struct(value) do
    value
    |> Enum.sort_by(fn {key, _nested} -> key end)
    |> Enum.flat_map(fn {key, nested} ->
      name = key_name(key)

      cond do
        context == :member and name == "phenotype" ->
          [key]

        context == :root and name == "members" and is_list(nested) ->
          [key | member_transport_keys(nested)]

        true ->
          [key | population_transport_keys(nested, :nested)]
      end
    end)
  end

  defp population_transport_keys(value, _context) when is_list(value),
    do: nested_list_transport_keys(value)

  defp population_transport_keys(_value, _context), do: []

  defp member_transport_keys([head | tail]),
    do: population_transport_keys(head, :member) ++ member_transport_keys(tail)

  defp member_transport_keys(_other), do: []

  defp nested_list_transport_keys([head | tail]),
    do: population_transport_keys(head, :nested) ++ nested_list_transport_keys(tail)

  defp nested_list_transport_keys(_other), do: []

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key) when is_binary(key), do: key
  defp key_name(_key), do: nil

  defp authority_named_key?(key) when is_atom(key),
    do: key |> Atom.to_string() |> authority_named_key?()

  defp authority_named_key?(key) when is_binary(key) do
    if String.valid?(key) do
      normalized = PolicyPhenotype.normalize_axis_name(key)

      String.downcase(String.trim(key)) in @forbidden_exact or
        (is_binary(normalized) and fenced?(normalized))
    else
      true
    end
  end

  defp authority_named_key?(_key), do: true

  defp fenced?(normalized) do
    if String.valid?(normalized) do
      spellings =
        if ascii?(normalized), do: [normalized], else: [normalized, skeleton(normalized)]

      Enum.any?(spellings, &(forbidden_name?(&1) or forbidden_leet?(&1)))
    else
      true
    end
  end

  defp forbidden_leet?(name) do
    if :binary.match(name, ["0", "1", "3", "4", "5", "7", "8"]) == :nomatch do
      false
    else
      forbidden_name?(unleet(name, @leet_i)) or
        (:binary.match(name, "1") != :nomatch and forbidden_name?(unleet(name, @leet_l)))
    end
  end

  defp unleet(name, map), do: for(<<c <- name>>, into: <<>>, do: <<Map.get(map, c, c)>>)

  defp forbidden_name?(normalized) do
    tokens = String.split(normalized, "_", trim: true)
    joined = Enum.join(tokens)

    MapSet.member?(@forbidden_axes, normalized) or
      Enum.any?(tokens, &forbidden_token?/1) or
      forbidden_token?(joined) or
      :binary.match(joined, @forbidden_stems) != :nomatch or
      forbidden_window?(tokens)
  end

  defp forbidden_window?([_single]), do: false
  defp forbidden_window?([]), do: false

  defp forbidden_window?(tokens) do
    forbidden_left_runs?(tokens) or forbidden_right_runs?(Enum.reverse(tokens))
  end

  defp forbidden_left_runs?([head | tail]),
    do: grow_left?(head, tail) or forbidden_left_runs?(tail)

  defp forbidden_left_runs?([]), do: false

  defp grow_left?(_acc, []), do: false
  defp grow_left?(acc, _tokens) when byte_size(acc) >= @max_token_bytes, do: false

  defp grow_left?(acc, [next | tail]) do
    run = acc <> next
    forbidden_token?(run) or grow_left?(run, tail)
  end

  defp forbidden_right_runs?([last | earlier]),
    do: grow_right?(last, earlier) or forbidden_right_runs?(earlier)

  defp forbidden_right_runs?([]), do: false

  defp grow_right?(_run, []), do: false

  defp grow_right?(run, [prev | earlier]) do
    if byte_size(run) >= @max_root_bytes and not MapSet.member?(@benign_affix_words, run) do
      false
    else
      next = prev <> run
      forbidden_token?(next) or grow_right?(next, earlier)
    end
  end

  defp forbidden_token?(token) do
    MapSet.member?(@forbidden_tokens, token) or
      ((String.starts_with?(token, @forbidden_affixes) or
          String.ends_with?(token, @forbidden_suffixes)) and
         not MapSet.member?(@benign_affix_words, token))
  end

  defp skeleton(name) do
    for <<grapheme::utf8 <- name>>, into: <<>> do
      char = <<grapheme::utf8>>
      Map.get(@homoglyphs, char, char)
    end
  end

  defp ascii?(<<c, rest::binary>>) when c < 128, do: ascii?(rest)
  defp ascii?(<<>>), do: true
  defp ascii?(_), do: false

  defp refuse(code, detail), do: {:error, %{code: code, detail: detail}}
end
