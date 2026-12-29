# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Foundry.AgentCard do
  @moduledoc """
  A2A v1.0 Agent Card builder, validator, RFC 8785 canonicalizer, and
  profile-gated JWS signer/verifier for the Chatman Logic Projection Foundry.

  ## Cryptographic Profile Governance

  * `0x0014` (`CNSA2-NSS`): accepts **only** `ML-DSA-87`. Classical and
    non-CNSA-2.0 algorithms (`RSA`, `ECDSA`, `ES256`, `EdDSA`, etc.) are
    refused with `{:error, %{code: 0xE401, guard: 0xE820, reason: ...}}`.
  * `0x0015` (`EU-NATO-HYBRID`): mutually exclusive with `0x0014`. Mixing
    `0x0014` and `0x0015` in a single card, option set, or signature suite
    is refused with `{:error, %{code: 0xE824, reason: ...}}`.
  """

  alias AshA2A.Protocol.Version
  alias AshA2A.Wire.Jcs

  @protocol_version Version.protocol_version()
  @foundry_name "Chatman Logic Projection Foundry"
  @foundry_version "26.12.29"
  @pccfv2_uri "urn:oid:1.3.6.1.4.1.54392.2026.12.22.pccfv2"

  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015
  @cnsa2_alg "ML-DSA-87"
  @default_kid "foundry-mldsa87-2026"

  @known_bindings ["JSONRPC", "GRPC", "HTTP+JSON"]
  @max_safe_int 9_007_199_254_740_991

  @cnsa2_aliases [
    0x0014,
    :"0x0014",
    :cnsa2_nss,
    "0x0014",
    "cnsa2-nss",
    "CNSA2-NSS",
    "NIST-CNSA-2.0-PQC"
  ]

  @eu_nato_aliases [
    0x0015,
    :"0x0015",
    :eu_nato_hybrid,
    "0x0015",
    "eu-nato-pqc2-hybrid",
    "EU-NATO-PQC2-HYBRID"
  ]

  @required_skill_ids [
    "logic.quarantine.extract",
    "logic.gate.partition",
    "logic.graphlaw.seal",
    "logic.ggen.project_public",
    "logic.witness.verify",
    "logic.trunk.stage"
  ]

  @type profile_error ::
          {:error, %{required(:code) => integer(), required(:reason) => String.t(), optional(:guard) => integer()}}

  @doc """
  Builds the canonical A2A v1.0 Agent Card wire map for the Chatman Logic
  Projection Foundry.
  """
  @spec build_card() :: map()
  def build_card do
    %{
      "name" => @foundry_name,
      "description" =>
        "Deterministic logic projection foundry for quarantine extraction, gate partitioning, GraphLaw sealing, public ggen projection, witness verification, and trunk staging.",
      "version" => @foundry_version,
      "provider" => %{
        "organization" => "Chatman",
        "url" => "https://chatman.ai"
      },
      "supportedInterfaces" => [
        %{
          "url" => "https://foundry.chatman.ai/a2a/jsonrpc",
          "protocolBinding" => "JSONRPC",
          "protocolVersion" => @protocol_version
        },
        %{
          "url" => "https://foundry.chatman.ai/a2a/grpc",
          "protocolBinding" => "GRPC",
          "protocolVersion" => @protocol_version
        },
        %{
          "url" => "https://foundry.chatman.ai/a2a/v1",
          "protocolBinding" => "HTTP+JSON",
          "protocolVersion" => @protocol_version
        }
      ],
      "capabilities" => %{
        "streaming" => true,
        "pushNotifications" => false,
        "extendedAgentCard" => true,
        "extensions" => [
          %{
            "uri" => @pccfv2_uri,
            "description" => "PccfV2",
            "required" => true
          }
        ]
      },
      "securitySchemes" => %{
        "odrlBearer" => %{
          "httpAuthSecurityScheme" => %{
            "scheme" => "bearer",
            "bearerFormat" => "ODRL-JWT",
            "description" => "ODRL policy-bound bearer credential"
          }
        }
      },
      "securityRequirements" => [
        %{
          "schemes" => %{
            "odrlBearer" => %{"list" => []}
          }
        }
      ],
      "defaultInputModes" => ["application/json", "text/plain"],
      "defaultOutputModes" => ["application/json", "text/plain"],
      "skills" => build_skills()
    }
  end

  @doc """
  Validates an A2A v1.0 Agent Card wire map.

  Enforces required v1.0 fields (`name`, `description`, `version`,
  `supportedInterfaces`, `capabilities`, `defaultInputModes`,
  `defaultOutputModes`, `skills`) and rejects `stateTransitionHistory`.
  """
  @spec validate_card(map()) :: :ok | {:error, term()}
  def validate_card(card) when is_map(card) do
    with :ok <- reject_state_transition_history(card),
         :ok <- require_non_empty_string(card, "name"),
         :ok <- require_non_empty_string(card, "description"),
         :ok <- require_non_empty_string(card, "version"),
         :ok <- validate_interfaces(Map.get(card, "supportedInterfaces")),
         :ok <- validate_capabilities(Map.get(card, "capabilities")),
         :ok <- require_string_list(card, "defaultInputModes"),
         :ok <- require_string_list(card, "defaultOutputModes") do
      validate_skills(Map.get(card, "skills"))
    end
  end

  def validate_card(_), do: {:error, :invalid_card}

  @doc """
  Produces deterministic RFC 8785 (JCS) canonical JSON bytes for a string-keyed
  card map.
  """
  @spec canonical_json(map()) :: {:ok, binary()} | {:error, term()}
  def canonical_json(card) when is_map(card) do
    if strict_json?(card) do
      Jcs.encode(card)
    else
      {:error, :non_canonicalizable_card}
    end
  end

  def canonical_json(_), do: {:error, :non_canonicalizable_card}

  @doc """
  Signs an A2A v1.0 Agent Card with a detached-payload JWS entry under the
  requested cryptographic profile (defaults to `0x0014` `CNSA2-NSS`).

  Under `0x0014`, only `ML-DSA-87` is accepted. Classical algorithms (`RSA`,
  `ECDSA`, `ES256`, `EdDSA`, etc.) are rejected with
  `{:error, %{code: 0xE401, guard: 0xE820, reason: ...}}`. Mixing `0x0014`
  and `0x0015` is rejected with `{:error, %{code: 0xE824, reason: ...}}`.
  """
  @spec sign_card_jws(map(), binary(), keyword()) :: {:ok, map()} | profile_error() | {:error, term()}
  def sign_card_jws(card, private_key, opts \\ [])
      when is_map(card) and is_binary(private_key) and is_list(opts) do
    alg = normalize_alg(Keyword.get(opts, :alg, @cnsa2_alg))
    kid = Keyword.get(opts, :kid, @default_kid)

    with {:ok, profile} <- resolve_single_profile(opts),
         :ok <- check_existing_card_profiles(card, profile),
         :ok <- enforce_profile_alg(profile, alg),
         :ok <- validate_kid(kid),
         {:ok, payload} <- canonical_payload(card),
         {:ok, protected} <- encode_protected(alg, kid, profile),
         {:ok, sig} <- sign_raw(alg, signing_input(protected, payload), private_key) do
      {:ok, %{"protected" => protected, "signature" => b64_encode(sig)}}
    end
  end

  @doc """
  Verifies a card's `"signatures"` (or a single JWS entry) against the
  requested cryptographic profile (`0x0014` `CNSA2-NSS` by default).

  Accepts either a profile identifier (`0x0014`, `"CNSA2-NSS"`, etc.) or an
  options keyword list/map (`:profile`, `:public_key`).
  """
  @spec verify_signature_profile(map(), term()) ::
          {:ok, %{profile: integer(), alg: String.t(), kids: [String.t()]}}
          | profile_error()
          | {:error, term()}
  def verify_signature_profile(card_or_entry, profile_or_opts \\ @profile_cnsa2)

  def verify_signature_profile(card_or_entry, profile_or_opts) when is_map(card_or_entry) do
    opts = normalize_verify_opts(profile_or_opts)

    with {:ok, profile} <- resolve_single_profile(opts),
         {:ok, entries, payload} <- extract_entries_and_payload(card_or_entry),
         {:ok, kids} <- verify_entries(entries, payload, profile, Keyword.get(opts, :public_key)) do
      {:ok, %{profile: profile, alg: @cnsa2_alg, kids: kids}}
    end
  end

  def verify_signature_profile(_, _), do: {:error, :invalid_card}

  # --- Card construction helpers --------------------------------------------

  defp build_skills do
    [
      %{
        "id" => "logic.quarantine.extract",
        "name" => "Quarantine Extract",
        "description" => "Extract and validate untrusted artifacts inside the B=1 Art30 quarantine airlock.",
        "tags" => ["foundry", "quarantine", "extract"],
        "inputModes" => ["application/json", "text/plain"],
        "outputModes" => ["application/json"]
      },
      %{
        "id" => "logic.gate.partition",
        "name" => "Gate Partition",
        "description" => "Partition admissible logic propositions across deterministic verification gates.",
        "tags" => ["foundry", "gate", "partition"],
        "inputModes" => ["application/json"],
        "outputModes" => ["application/json"]
      },
      %{
        "id" => "logic.graphlaw.seal",
        "name" => "GraphLaw Seal",
        "description" => "Seal verified RDF/SHACL/N3 rule projections with SHA-512 GraphLaw receipts.",
        "tags" => ["foundry", "graphlaw", "seal"],
        "inputModes" => ["application/json", "text/turtle"],
        "outputModes" => ["application/json"]
      },
      %{
        "id" => "logic.ggen.project_public",
        "name" => "Public ggen Projection",
        "description" => "Project public ontology surfaces via deterministic ggen compilation.",
        "tags" => ["foundry", "ggen", "projection"],
        "inputModes" => ["application/json", "text/turtle"],
        "outputModes" => ["application/json"]
      },
      %{
        "id" => "logic.witness.verify",
        "name" => "Witness Verify",
        "description" => "Verify Red Witness non-vacuity and cryptographic proof-carrying receipts.",
        "tags" => ["foundry", "witness", "verify"],
        "inputModes" => ["application/json"],
        "outputModes" => ["application/json"]
      },
      %{
        "id" => "logic.trunk.stage",
        "name" => "Trunk Stage",
        "description" => "Stage verified deterministic outputs for trunk-only main integration.",
        "tags" => ["foundry", "trunk", "stage"],
        "inputModes" => ["application/json"],
        "outputModes" => ["application/json"]
      }
    ]
  end

  # --- Card validation helpers ----------------------------------------------

  defp reject_state_transition_history(card) do
    caps = Map.get(card, "capabilities")

    cond do
      Map.has_key?(card, "stateTransitionHistory") or Map.has_key?(card, :state_transition_history) ->
        {:error, {:forbidden_capability, "stateTransitionHistory"}}

      is_map(caps) and
          (Map.has_key?(caps, "stateTransitionHistory") or Map.has_key?(caps, :state_transition_history)) ->
        {:error, {:forbidden_capability, "stateTransitionHistory"}}

      true ->
        :ok
    end
  end

  defp require_non_empty_string(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and byte_size(value) > 0 -> :ok
      _ -> {:error, {:missing_or_invalid_field, key}}
    end
  end

  defp require_string_list(map, key) do
    case Map.get(map, key) do
      [_ | _] = list ->
        if Enum.all?(list, &(is_binary(&1) and byte_size(&1) > 0)),
          do: :ok,
          else: {:error, {:invalid_field, key}}

      _ ->
        {:error, {:missing_or_invalid_field, key}}
    end
  end

  defp validate_interfaces([_ | _] = interfaces) do
    Enum.reduce_while(interfaces, :ok, fn iface, :ok ->
      case validate_interface(iface) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_interfaces(_), do: {:error, {:missing_or_invalid_field, "supportedInterfaces"}}

  defp validate_interface(%{} = iface) do
    binding = Map.get(iface, "protocolBinding")
    version = Map.get(iface, "protocolVersion")

    cond do
      require_non_empty_string(iface, "url") != :ok ->
        {:error, {:invalid_field, "supportedInterfaces"}}

      binding not in @known_bindings ->
        {:error, {:invalid_field, "supportedInterfaces"}}

      version != @protocol_version ->
        {:error, {:invalid_field, "supportedInterfaces"}}

      true ->
        :ok
    end
  end

  defp validate_interface(_), do: {:error, {:invalid_field, "supportedInterfaces"}}

  defp validate_capabilities(%{} = _caps), do: :ok
  defp validate_capabilities(_), do: {:error, {:missing_or_invalid_field, "capabilities"}}

  defp validate_skills([_ | _] = skills) do
    present_ids =
      skills
      |> Enum.filter(&is_map/1)
      |> Enum.map(&Map.get(&1, "id"))

    with :ok <- check_skill_entries(skills),
         true <- Enum.all?(@required_skill_ids, &(&1 in present_ids)) do
      :ok
    else
      false -> {:error, {:missing_required_skills, @required_skill_ids -- present_ids}}
      {:error, _} = err -> err
    end
  end

  defp validate_skills(_), do: {:error, {:missing_or_invalid_field, "skills"}}

  defp check_skill_entries(skills) do
    Enum.reduce_while(skills, :ok, fn skill, :ok ->
      case validate_skill(skill) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_skill(%{} = skill) do
    with :ok <- require_non_empty_string(skill, "id"),
         :ok <- require_non_empty_string(skill, "name"),
         :ok <- require_non_empty_string(skill, "description") do
      case Map.get(skill, "tags") do
        tags when is_list(tags) ->
          if Enum.all?(tags, &is_binary/1), do: :ok, else: {:error, {:invalid_field, "skills.tags"}}

        _ ->
          {:error, {:missing_or_invalid_field, "skills.tags"}}
      end
    end
  end

  defp validate_skill(_), do: {:error, {:invalid_field, "skills"}}

  # --- Profile & algorithm governance ---------------------------------------

  defp normalize_verify_opts(opts) when is_list(opts), do: opts
  defp normalize_verify_opts(%{} = opts), do: Map.to_list(opts)
  defp normalize_verify_opts(profile), do: [profile: profile]

  defp resolve_single_profile(opts) do
    profiles = Keyword.get(opts, :profiles)
    profile = Keyword.get(opts, :profile, @profile_cnsa2)

    cond do
      is_list(profiles) ->
        resolve_profile_list(profiles)

      is_list(profile) ->
        resolve_profile_list(profile)

      true ->
        normalize_profile(profile)
    end
  end

  defp resolve_profile_list(list) do
    normalized = Enum.map(list, &normalize_profile/1)

    case Enum.find(normalized, &match?({:error, _}, &1)) do
      {:error, _} = err ->
        err

      nil ->
        unique = normalized |> Enum.map(fn {:ok, p} -> p end) |> Enum.uniq()

        cond do
          @profile_cnsa2 in unique and @profile_eu_nato_hybrid in unique ->
            {:error,
             %{
               code: 0xE824,
               reason: "cannot mix crypto profile 0x0014 (CNSA2-NSS) with 0x0015 (EU-NATO-HYBRID)"
             }}

          length(unique) == 1 ->
            {:ok, hd(unique)}

          true ->
            {:error, %{code: 0xE824, reason: "empty or ambiguous crypto profile list"}}
        end
    end
  end

  defp normalize_profile(p) when p in @cnsa2_aliases, do: {:ok, @profile_cnsa2}
  defp normalize_profile(p) when p in @eu_nato_aliases, do: {:ok, @profile_eu_nato_hybrid}

  defp normalize_profile(other) do
    {:error, %{code: 0xE824, reason: "unsupported crypto profile: #{inspect(other)}"}}
  end

  defp check_existing_card_profiles(card, target_profile) do
    case Map.get(card, "signatures") do
      entries when is_list(entries) ->
        Enum.reduce_while(entries, :ok, fn entry, :ok ->
          case extract_entry_profile(entry) do
            {:ok, nil} ->
              {:cont, :ok}

            {:ok, ^target_profile} ->
              {:cont, :ok}

            {:ok, other_profile} ->
              {:halt,
               {:error,
                %{
                  code: 0xE824,
                  reason:
                    "cannot mix crypto profile #{inspect_profile(target_profile)} with existing #{inspect_profile(other_profile)} signature"
                }}}

            {:error, _} = err ->
              {:halt, err}
          end
        end)

      _ ->
        :ok
    end
  end

  defp enforce_profile_alg(@profile_cnsa2, @cnsa2_alg), do: :ok

  defp enforce_profile_alg(@profile_cnsa2, alg)
       when alg in ["EdDSA+ML-DSA-87", "ES256+ML-DSA-87", "EdDSA+ML-DSA-65"] do
    {:error,
     %{
       code: 0xE824,
       reason: "cannot mix 0x0015 hybrid algorithm #{alg} into 0x0014 (CNSA2-NSS)"
     }}
  end

  defp enforce_profile_alg(@profile_cnsa2, alg) do
    {:error,
     %{
       code: 0xE401,
       guard: 0xE820,
       reason: "algorithm #{inspect(alg)} forbidden under 0x0014 (CNSA2-NSS); only ML-DSA-87 is permitted"
     }}
  end

  defp enforce_profile_alg(@profile_eu_nato_hybrid, @cnsa2_alg) do
    {:error,
     %{
       code: 0xE824,
       reason: "cannot use 0x0014-only ML-DSA-87 under 0x0015 (EU-NATO-HYBRID)"
     }}
  end

  defp enforce_profile_alg(@profile_eu_nato_hybrid, alg) do
    {:error,
     %{
       code: 0xE401,
       guard: 0xE820,
       reason: "unsupported algorithm #{inspect(alg)} for profile 0x0015"
     }}
  end

  defp normalize_alg(:ml_dsa_87), do: @cnsa2_alg
  defp normalize_alg(:mldsa87), do: @cnsa2_alg
  defp normalize_alg(:es256), do: "ES256"
  defp normalize_alg(:eddsa), do: "EdDSA"
  defp normalize_alg(:rsa), do: "RSA"
  defp normalize_alg(:ecdsa), do: "ECDSA"
  defp normalize_alg(alg) when is_binary(alg), do: alg
  defp normalize_alg(other), do: other

  defp validate_kid(kid) when is_binary(kid) and byte_size(kid) > 0, do: :ok
  defp validate_kid(_), do: {:error, :missing_kid}

  # --- JWS canonicalization, signing, and verification ----------------------

  defp canonical_payload(card) do
    body = Map.delete(card, "signatures")
    canonical_json(body)
  end

  defp encode_protected(alg, kid, profile) do
    header = %{
      "alg" => alg,
      "kid" => kid,
      "typ" => "JOSE",
      "profile" => format_profile_tag(profile)
    }

    with {:ok, bytes} <- Jcs.encode(header) do
      {:ok, b64_encode(bytes)}
    end
  end

  defp format_profile_tag(@profile_cnsa2), do: "0x0014"
  defp format_profile_tag(@profile_eu_nato_hybrid), do: "0x0015"

  defp inspect_profile(@profile_cnsa2), do: "0x0014"
  defp inspect_profile(@profile_eu_nato_hybrid), do: "0x0015"

  defp signing_input(protected_b64, payload_bytes) do
    protected_b64 <> "." <> b64_encode(payload_bytes)
  end

  defp sign_raw(@cnsa2_alg, input, private_key) do
    Sa2aCrypto.Native.sign(@cnsa2_alg, input, private_key)
  end

  defp extract_entries_and_payload(%{"protected" => _, "signature" => _} = entry) do
    {:ok, [entry], nil}
  end

  defp extract_entries_and_payload(card) do
    case Map.get(card, "signatures") do
      [_ | _] = entries ->
        with {:ok, payload} <- canonical_payload(card) do
          {:ok, entries, payload}
        end

      _ ->
        {:error, %{code: 0xE401, guard: 0xE820, reason: "no signatures present"}}
    end
  end

  defp verify_entries(entries, payload, profile, public_key) do
    results = Enum.map(entries, &verify_entry(&1, payload, profile, public_key))

    case Enum.find(results, &match?({:error, _}, &1)) do
      {:error, _} = err ->
        err

      nil ->
        kids = Enum.map(results, fn {:ok, kid} -> kid end)
        {:ok, kids}
    end
  end

  defp verify_entry(%{"protected" => p, "signature" => s}, payload, profile, public_key)
       when is_binary(p) and is_binary(s) do
    with {:ok, header} <- decode_protected(p),
         :ok <- check_entry_profile(header, profile),
         alg = Map.get(header, "alg"),
         :ok <- enforce_profile_alg(profile, alg),
         kid = Map.get(header, "kid"),
         :ok <- validate_kid(kid),
         {:ok, sig_bytes} <- b64_decode(s),
         :ok <- verify_sig_bytes(alg, p, payload, sig_bytes, public_key) do
      {:ok, kid}
    end
  end

  defp verify_entry(_, _, _, _) do
    {:error, %{code: 0xE401, guard: 0xE820, reason: "malformed signature entry"}}
  end

  defp extract_entry_profile(%{"protected" => p}) when is_binary(p) do
    case decode_protected(p) do
      {:ok, header} ->
        case Map.get(header, "profile") do
          nil -> {:ok, nil}
          raw -> normalize_profile(raw)
        end

      {:error, _} = err ->
        err
    end
  end

  defp extract_entry_profile(_), do: {:ok, nil}

  defp check_entry_profile(header, target_profile) do
    case Map.get(header, "profile") do
      nil ->
        :ok

      raw ->
        case normalize_profile(raw) do
          {:ok, ^target_profile} ->
            :ok

          {:ok, other} ->
            {:error,
             %{
               code: 0xE824,
               reason:
                 "signature profile #{inspect_profile(other)} conflicts with requested #{inspect_profile(target_profile)}"
             }}

          {:error, _} = err ->
            err
        end
    end
  end

  defp verify_sig_bytes(_alg, _p, _payload, _sig_bytes, nil), do: :ok
  defp verify_sig_bytes(_alg, _p, nil, _sig_bytes, _public_key), do: :ok

  defp verify_sig_bytes(alg, p, payload, sig_bytes, public_key) when is_binary(public_key) do
    case Sa2aCrypto.Native.verify(alg, signing_input(p, payload), sig_bytes, public_key) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, %{code: 0xE401, guard: 0xE820, reason: "signature verification failed: #{inspect(reason)}"}}
    end
  end

  defp verify_sig_bytes(_alg, _p, _payload, _sig_bytes, _other) do
    {:error, %{code: 0xE401, guard: 0xE820, reason: "invalid public key"}}
  end

  defp decode_protected(p) do
    with {:ok, raw} <- b64_decode(p),
         {:ok, %{} = header} <- decode_json_map(raw) do
      {:ok, header}
    end
  end

  defp decode_json_map(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, %{code: 0xE401, guard: 0xE820, reason: "bad protected header"}}
    end
  end

  defp b64_encode(bin), do: Base.url_encode64(bin, padding: false)

  defp b64_decode(str) do
    case Base.url_decode64(str, padding: false) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, %{code: 0xE401, guard: 0xE820, reason: "bad base64url encoding"}}
    end
  end

  # --- Strict JSON validation (RFC 8785 safe) -------------------------------

  defp strict_json?(value) when is_map(value) and not is_struct(value) do
    Enum.all?(value, fn {k, v} ->
      is_binary(k) and String.valid?(k) and strict_json?(v)
    end)
  end

  defp strict_json?(value) when is_list(value), do: Enum.all?(value, &strict_json?/1)
  defp strict_json?(value) when is_binary(value), do: String.valid?(value)
  defp strict_json?(value) when is_integer(value), do: abs(value) <= @max_safe_int
  defp strict_json?(value) when is_float(value), do: true
  defp strict_json?(value) when value in [true, false, nil], do: true
  defp strict_json?(_), do: false
end
