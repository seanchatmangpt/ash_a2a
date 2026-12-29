# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.CapabilityRelease do
  @moduledoc """
  Frozen capability lifecycle and deployment closure.

  Candidate, admitted, released, and retired are distinct states. Only released
  capabilities may enter a frozen closure, and only members of that closure may
  pass the strict runtime guard. A closure digest is evidence identity, never
  authority by itself.

  Existing deployments remain backward-compatible until strict mode is enabled.
  Supplying a capability_release_closure in CommandBus opts enables strict mode
  for that call automatically.
  """

  # ABI v2 requires migrating out the `sha256:` alternative once existing
  # `sha256:` fixtures/manifests are upgraded to `sha512:`.
  @digest ~r/\A(?:sha512:[0-9a-f]{128}|sha256:[0-9a-f]{64})\z/
  @zero_sha256 "sha256:" <> String.duplicate("0", 64)
  @zero_sha512 "sha512:" <> String.duplicate("0", 128)

  defmodule Capability do
    @moduledoc false
    @enforce_keys [:id, :version, :digest, :state]
    defstruct [
      :id,
      :version,
      :digest,
      :state,
      :admission_digest,
      :release_digest,
      :retirement_digest,
      :subject_revision,
      :standing_binding
    ]

    @type state :: :candidate | :admitted | :released | :retired

    @type t :: %__MODULE__{
            id: String.t(),
            version: String.t(),
            digest: String.t(),
            state: state(),
            admission_digest: String.t() | nil,
            release_digest: String.t() | nil,
            retirement_digest: String.t() | nil,
            subject_revision: String.t() | nil,
            standing_binding: AshA2A.StandingBinding.t() | nil
          }
  end

  defmodule Closure do
    @moduledoc false
    @enforce_keys [:digest, :portable_digest, :capabilities]
    defstruct [:digest, :portable_digest, :capabilities]

    @type t :: %__MODULE__{
            digest: String.t(),
            portable_digest: String.t(),
            capabilities: %{required(String.t()) => Capability.t()}
          }
  end

  defmodule Binding do
    @moduledoc false
    @enforce_keys [
      :closure_digest,
      :portable_closure_digest,
      :capability_id,
      :capability_version,
      :capability_digest,
      :admission_digest,
      :release_digest,
      :standing_binding_identity,
      :standing_subject_revision,
      :technical_standing,
      :standing_receipt_digest,
      :binding_digest
    ]
    defstruct [
      :closure_digest,
      :portable_closure_digest,
      :capability_id,
      :capability_version,
      :capability_digest,
      :admission_digest,
      :release_digest,
      :standing_binding_identity,
      :standing_subject_revision,
      :technical_standing,
      :standing_receipt_digest,
      :binding_digest
    ]

    @type t :: %__MODULE__{
            closure_digest: String.t(),
            portable_closure_digest: String.t(),
            capability_id: String.t(),
            capability_version: String.t(),
            capability_digest: String.t(),
            admission_digest: String.t(),
            release_digest: String.t(),
            standing_binding_identity: String.t(),
            standing_subject_revision: String.t(),
            technical_standing: String.t(),
            standing_receipt_digest: String.t(),
            binding_digest: String.t()
          }
  end

  alias __MODULE__.{Binding, Capability, Closure}
  alias AshA2A.StandingBinding

  @spec candidate(String.t(), String.t(), String.t()) :: %Capability{}
  def candidate(id, version, digest), do: candidate(id, version, digest, [])

  @spec candidate(String.t(), String.t(), String.t(), keyword()) :: %Capability{}
  def candidate(id, version, digest, opts) when is_list(opts) do
    validate_text!(:id, id)
    validate_text!(:version, version)
    validate_digest!(:digest, digest)

    %Capability{
      id: id,
      version: version,
      digest: digest,
      state: :candidate,
      subject_revision: Keyword.get(opts, :subject_revision)
    }
  end

  @spec admit(%Capability{}, String.t()) :: {:ok, %Capability{}} | {:error, term()}
  def admit(%Capability{state: :candidate} = capability, admission_digest) do
    with :ok <- validate_digest(:admission_digest, admission_digest) do
      {:ok,
       %{
         capability
         | state: :admitted,
           admission_digest: admission_digest
       }}
    end
  end

  def admit(%Capability{state: state}, _digest),
    do: {:error, {:invalid_release_transition, state, :admitted}}

  @doc """
  Release only after resolving durable admitted standing for the exact subject.

  Digest-shaped caller input is intentionally not accepted. The options are
  resolved by StandingBinding/StandingRef against git-tracked or CI-artifact
  court evidence.
  """
  @spec release(%Capability{}, keyword()) :: {:ok, %Capability{}} | {:error, term()}
  def release(%Capability{state: :admitted} = capability, opts) when is_list(opts) do
    with {:ok, standing_binding} <- StandingBinding.resolve(capability, opts) do
      {:ok,
       %{
         capability
         | state: :released,
           release_digest: standing_binding.portable_identity,
           standing_binding: standing_binding
       }}
    end
  end

  def release(%Capability{state: :admitted}, release_digest) when is_binary(release_digest),
    do: {:error, {:standing_binding_required, release_digest}}

  def release(%Capability{state: state}, _evidence),
    do: {:error, {:invalid_release_transition, state, :released}}

  @spec retire(%Capability{}, String.t()) :: {:ok, %Capability{}} | {:error, term()}
  def retire(%Capability{state: :released} = capability, retirement_digest) do
    with :ok <- validate_digest(:retirement_digest, retirement_digest) do
      {:ok,
       %{
         capability
         | state: :retired,
           retirement_digest: retirement_digest
       }}
    end
  end

  def retire(%Capability{state: state}, _digest),
    do: {:error, {:invalid_release_transition, state, :retired}}

  @doc """
  Freezes one deployment closure. Every member must already be released and each
  capability id may occur only once. The digest is stable under input ordering.
  """
  @spec freeze([%Capability{}]) :: {:ok, %Closure{}} | {:error, term()}
  def freeze(capabilities), do: freeze(capabilities, [])

  @doc """
  Freeze only after every released member's exact durable standing evidence
  replays and re-admits at the closure boundary. Structural digest-shaped data
  is insufficient to manufacture an executable fleet closure.
  """
  @spec freeze([%Capability{}], keyword()) :: {:ok, %Closure{}} | {:error, term()}
  def freeze(capabilities, opts) when is_list(capabilities) and is_list(opts) do
    with :ok <- require_released(capabilities),
         :ok <- require_unique_ids(capabilities),
         :ok <- require_standing_bound(capabilities, opts) do
      ordered = Enum.sort_by(capabilities, &{&1.id, &1.version, &1.digest})
      digest = digest_term(Enum.map(ordered, &closure_projection/1))
      portable_digest = portable_digest(ordered)
      by_id = Map.new(ordered, &{&1.id, &1})
      {:ok, %Closure{digest: digest, portable_digest: portable_digest, capabilities: by_id}}
    end
  end

  @spec select(%Closure{}, String.t()) :: {:ok, %Capability{}} | {:error, term()}
  def select(%Closure{} = closure, capability_id) when is_binary(capability_id) do
    case Map.fetch(closure.capabilities, capability_id) do
      {:ok, %Capability{state: :released} = capability} -> {:ok, capability}
      _ -> {:error, {:capability_not_released, capability_id, closure.digest}}
    end
  end

  @doc """
  Runtime release gate used by CommandBus and Dispatcher.

  Modes:
    * legacy - preserve pre-v26.9.26 behavior.
    * strict - require a frozen closure and exact skill id membership.

  Passing a closure in opts implies strict for that call unless a mode is
  explicitly supplied.
  """
  @spec guard(String.t(), keyword()) :: :ok | {:error, term()}
  def guard(capability_id, opts \\ []) when is_binary(capability_id) and is_list(opts) do
    case binding(capability_id, opts) do
      {:ok, _binding_or_nil} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Resolve the exact released version selected by the current closure.

  Legacy mode returns {:ok, nil}; strict mode returns an immutable Binding.
  The binding is evidence identity and may be recorded on a receipt, but it is
  never an authority token.
  """
  @spec binding(String.t(), keyword()) :: {:ok, %Binding{} | nil} | {:error, term()}
  def binding(capability_id, opts \\ []) when is_binary(capability_id) and is_list(opts) do
    case release_config(opts) do
      {:legacy, _closure} ->
        {:ok, nil}

      {:strict, %Closure{} = closure} ->
        with {:ok, capability} <- select(closure, capability_id),
             :ok <- StandingBinding.verify_durable(capability.standing_binding, opts) do
          {:ok, build_binding(closure, capability)}
        end

      {:strict, nil} ->
        {:error, :capability_release_closure_missing}

      {other, _closure} ->
        {:error, {:invalid_capability_release_mode, other}}
    end
  end

  @doc "Return released capability ids in stable lexical order."
  @spec released_ids(%Closure{}) :: [String.t()]
  def released_ids(%Closure{} = closure) do
    closure.capabilities
    |> Map.keys()
    |> Enum.sort()
  end

  @doc """
  Filter an advertised/dispatchable skill index through the current release
  mode. Strict mode never advertises a skill that the same closure would refuse
  at runtime.
  """
  @spec filter_skills([map()], keyword()) :: {:ok, [map()]} | {:error, term()}
  def filter_skills(skills, opts \\ []) when is_list(skills) and is_list(opts) do
    case release_config(opts) do
      {:legacy, _closure} ->
        {:ok, skills}

      {:strict, %Closure{} = closure} ->
        Enum.reduce_while(skills, {:ok, []}, fn skill, {:ok, acc} ->
          if Map.has_key?(closure.capabilities, skill.id) do
            case binding(skill.id, opts) do
              {:ok, %Binding{}} -> {:cont, {:ok, [skill | acc]}}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          else
            {:cont, {:ok, acc}}
          end
        end)
        |> case do
          {:ok, admitted} -> {:ok, Enum.reverse(admitted)}
          error -> error
        end

      {:strict, nil} ->
        {:error, :capability_release_closure_missing}

      {other, _closure} ->
        {:error, {:invalid_capability_release_mode, other}}
    end
  end

  @doc "Stable receipt/intended-effect projection of one strict release binding."
  @spec attributes(%Binding{} | nil) :: map()
  def attributes(nil), do: %{}

  def attributes(%Binding{} = binding) do
    %{
      release_closure_digest: binding.closure_digest,
      release_portable_closure_digest: binding.portable_closure_digest,
      release_capability_id: binding.capability_id,
      release_capability_version: binding.capability_version,
      release_capability_digest: binding.capability_digest,
      release_admission_digest: binding.admission_digest,
      release_evidence_digest: binding.release_digest,
      standing_binding_identity: binding.standing_binding_identity,
      standing_subject_revision: binding.standing_subject_revision,
      technical_standing: binding.technical_standing,
      standing_receipt_digest: binding.standing_receipt_digest,
      external_standing: "NONE",
      runtime_authority: "NONE",
      release_binding_digest: binding.binding_digest
    }
  end

  defp build_binding(%Closure{} = closure, %Capability{state: :released} = capability) do
    projection = {
      closure.digest,
      closure.portable_digest,
      capability.id,
      capability.version,
      capability.digest,
      capability.admission_digest,
      capability.release_digest,
      capability.standing_binding.portable_identity
    }

    %Binding{
      closure_digest: closure.digest,
      portable_closure_digest: closure.portable_digest,
      capability_id: capability.id,
      capability_version: capability.version,
      capability_digest: capability.digest,
      admission_digest: capability.admission_digest,
      release_digest: capability.release_digest,
      standing_binding_identity: capability.standing_binding.portable_identity,
      standing_subject_revision: capability.standing_binding.subject_revision,
      technical_standing: capability.standing_binding.technical_standing,
      standing_receipt_digest: capability.standing_binding.receipt_digest,
      binding_digest: digest_term(projection)
    }
  end

  defp release_config(opts) do
    closure =
      Keyword.get(opts, :capability_release_closure) ||
        Application.get_env(:ash_a2a, :capability_release_closure)

    env_mode = Application.get_env(:ash_a2a, :capability_release_mode, :legacy)

    mode =
      case Keyword.fetch(opts, :capability_release_mode) do
        {:ok, :legacy} when env_mode == :strict ->
          :legacy_override_rejected

        {:ok, opt_mode} ->
          opt_mode

        :error ->
          cond do
            env_mode == :strict -> :strict
            env_mode != :legacy -> env_mode
            Keyword.has_key?(opts, :capability_release_closure) -> :strict
            true -> :legacy
          end
      end

    {mode, closure}
  end

  defp require_released(capabilities) do
    case Enum.find(capabilities, &(&1.state != :released)) do
      nil -> :ok
      %Capability{} = capability -> {:error, {:not_released, capability.id, capability.state}}
    end
  end

  defp require_standing_bound(capabilities, opts) do
    Enum.reduce_while(capabilities, :ok, fn
      %Capability{
        id: id,
        digest: digest,
        release_digest: release_digest,
        subject_revision: subject,
        standing_binding: %StandingBinding{} = binding
      },
      :ok ->
        with true <-
               binding.capability_id == id || {:error, {:standing_capability_id_mismatch, id}},
             true <-
               binding.capability_digest == digest ||
                 {:error, {:standing_capability_digest_mismatch, id}},
             true <-
               binding.subject_revision == subject ||
                 {:error, {:standing_subject_revision_mismatch, id}},
             true <-
               release_digest == binding.portable_identity ||
                 {:error, {:standing_release_digest_mismatch, id}},
             :ok <- StandingBinding.verify_durable(binding, opts) do
          {:cont, :ok}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end

      %Capability{id: id}, :ok ->
        {:halt, {:error, {:standing_binding_missing, id}}}
    end)
  end

  defp require_unique_ids(capabilities) do
    ids = Enum.map(capabilities, & &1.id)

    case ids -- Enum.uniq(ids) do
      [] -> :ok
      [duplicate | _] -> {:error, {:duplicate_capability_id, duplicate}}
    end
  end

  defp closure_projection(%Capability{} = capability) do
    {
      capability.id,
      capability.version,
      capability.digest,
      capability.admission_digest,
      capability.release_digest,
      capability.standing_binding.portable_identity
    }
  end

  @doc """
  Cross-runtime closure identity using RFC 8785 JCS.

  The existing `Closure.digest` remains the compatibility identity based on
  deterministic Erlang-term encoding. This portable digest is an additional
  identity over JSON-native data so Python/RDF/tooling can independently
  recompute the same closure without understanding BEAM term encoding.
  """
  @spec portable_digest([%Capability{}]) :: String.t()
  def portable_digest(capabilities) when is_list(capabilities) do
    members =
      capabilities
      |> Enum.sort_by(&{&1.id, &1.version, &1.digest})
      |> Enum.map(fn capability ->
        %{
          "capability_id" => capability.id,
          "version" => capability.version,
          "capability_digest" => capability.digest,
          "admission_digest" => capability.admission_digest,
          "release_digest" => capability.release_digest,
          "standing_binding_identity" => capability.standing_binding.portable_identity,
          "standing_subject_revision" => capability.standing_binding.subject_revision,
          "technical_standing" => capability.standing_binding.technical_standing,
          "standing_receipt_digest" => capability.standing_binding.receipt_digest
        }
      end)

    payload = %{
      "schema" => "chatman.release-closure/v1",
      "members" => members
    }

    "sha256:" <>
      (:crypto.hash(:sha256, Jcs.encode(payload))
       |> Base.encode16(case: :lower))
  end

  defp digest_term(term) do
    "sha256:" <>
      (:crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
       |> Base.encode16(case: :lower))
  end

  defp validate_text!(name, value) when is_binary(value) do
    if String.trim(value) == "", do: raise(ArgumentError, "#{name} is required")
    value
  end

  defp validate_text!(name, _value), do: raise(ArgumentError, "#{name} must be a string")

  defp validate_digest(name, value) when is_binary(value) do
    if Regex.match?(@digest, value) and not all_zero_digest?(value) do
      :ok
    else
      {:error, {:invalid_digest, name}}
    end
  end

  defp validate_digest(name, _value), do: {:error, {:invalid_digest, name}}

  defp all_zero_digest?(value), do: value in [@zero_sha256, @zero_sha512]

  defp validate_digest!(name, value) do
    case validate_digest(name, value) do
      :ok -> value
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end
end
