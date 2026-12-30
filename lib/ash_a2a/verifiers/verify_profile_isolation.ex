defmodule AshA2a.Verifiers.VerifyProfileIsolation do
  @moduledoc """
  Compile-time verifier enforcing PQC profile isolation (0xE401, 0xE820, 0xE824),
  768-byte PccfV2 framing (0xE607), wire CalVer 0x2612_2100, and hex refusal slots.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Extension
  alias Spark.Error.DslError

  @cnsa2_sig_allowlist [:ml_dsa_87, :lms_single_tree, :xmss_single_tree]
  @hybrid_sig_allowlist [:ml_dsa_87, :slh_dsa]
  @downgraded_algs [:rsa, :ecdsa, :eddsa, :ecdh, :ml_dsa_65, :fn_dsa, :hash_ml_dsa, :hss, :xmssmt]
  @expected_wire_calver 0x2612_2100
  @expected_pccf_bytes 768
  @forbidden_emit_slots [0xE541, 0xE920, 0xE921]

  @impl true
  def verify(dsl_state) do
    if foundry_enabled?(dsl_state) do
      module = Extension.get_persisted(dsl_state, :module)
      profile = agent_card_opt(dsl_state, :pqc_profile, nil)
      sig_alg = agent_card_opt(dsl_state, :signature_alg, nil)
      wire_calver = agent_card_opt(dsl_state, :wire_calver, nil)
      pccf_bytes = agent_card_opt(dsl_state, :pccf_envelope_bytes, nil)
      canon = agent_card_opt(dsl_state, :canonicalization, nil)
      skills = Extension.get_entities(dsl_state, [:a2a])

      with :ok <- verify_profile_and_alg(module, profile, sig_alg),
           :ok <- verify_envelope_and_wire(module, wire_calver, pccf_bytes, canon),
           :ok <- verify_skill_refusal_slots(module, skills) do
        :ok
      end
    else
      :ok
    end
  end

  defp foundry_enabled?(dsl_state) do
    if is_map(dsl_state) and Map.has_key?(dsl_state, [:a2a, :agent_card]) do
      Extension.get_opt(dsl_state, [:a2a, :agent_card], :enforce_aaif_foundry?, true) == true
    else
      Extension.get_opt(dsl_state, [:agent_card], :enforce_aaif_foundry?, false) == true
    end
  end

  defp agent_card_opt(dsl_state, key, default) do
    if is_map(dsl_state) and Map.has_key?(dsl_state, [:a2a, :agent_card]) do
      Extension.get_opt(dsl_state, [:a2a, :agent_card], key, default)
    else
      Extension.get_opt(dsl_state, [:agent_card], key, default)
    end
  end

  defp verify_profile_and_alg(_module, :cnsa2_nss_0x0014, alg) when alg in @cnsa2_sig_allowlist do
    :ok
  end

  defp verify_profile_and_alg(module, :cnsa2_nss_0x0014, :slh_dsa) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :signature_alg],
       message: "0xE820: SLH-DSA is excluded from 0x0014 CNSA2-NSS. Route SLH-DSA to 0x0015."
     )}
  end

  defp verify_profile_and_alg(module, :cnsa2_nss_0x0014, alg) when alg in @downgraded_algs do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :signature_alg],
       message: "0xE401: CNSA2-NSS forbids legacy or downgraded algorithm #{inspect(alg)}."
     )}
  end

  defp verify_profile_and_alg(_module, :eu_nato_hybrid_0x0015, alg)
       when alg in @hybrid_sig_allowlist do
    :ok
  end

  defp verify_profile_and_alg(module, profile, _alg)
       when profile not in [:cnsa2_nss_0x0014, :eu_nato_hybrid_0x0015] do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :pqc_profile],
       message: "0xE824: Resource must bind strictly to one isolated profile (0x0014 or 0x0015)."
     )}
  end

  defp verify_profile_and_alg(module, _profile, alg) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :signature_alg],
       message: "0xE820: Signature algorithm #{inspect(alg)} violates active profile allowlist."
     )}
  end

  defp verify_envelope_and_wire(_module, @expected_wire_calver, @expected_pccf_bytes, :rfc8785) do
    :ok
  end

  defp verify_envelope_and_wire(module, _calver, pccf_bytes, _canon)
       when pccf_bytes != @expected_pccf_bytes do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :pccf_envelope_bytes],
       message: "0xE607: PccfV2 envelope requires exactly 768 bytes."
     )}
  end

  defp verify_envelope_and_wire(module, _calver, _pccf_bytes, _canon) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card],
       message: "0xE845: Agent card requires wire_calver 0x2612_2100 and :rfc8785 canonicalization."
     )}
  end

  defp verify_skill_refusal_slots(module, skills) do
    Enum.reduce_while(skills, :ok, fn
      %{name: name, refusals: refusals}, :ok ->
        case check_refusal_list(module, name, refusals) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end

      _invalid, :ok ->
        {:halt,
         {:error,
          DslError.exception(
            module: module,
            path: [:a2a, :skill],
            message: "0xE605: Malformed skill entity missing required refusal slots."
          )}}
    end)
  end

  defp check_refusal_list(module, name, refusals) when is_list(refusals) and refusals != [] do
    Enum.reduce_while(refusals, :ok, fn code, :ok ->
      cond do
        not is_integer(code) or is_boolean(code) ->
          {:halt,
           {:error,
            DslError.exception(
              module: module,
              path: [:a2a, :skill, name, :refusals],
              message: "0xE811: Refusal code must use a 16-bit integer matching 0xE000..0xEFFF."
            )}}

        code in @forbidden_emit_slots ->
          {:halt,
           {:error,
            DslError.exception(
              module: module,
              path: [:a2a, :skill, name, :refusals],
              message: "0xE811: Skill cannot emit foreign or reserved CVE2REQ slot #{inspect(code)}."
            )}}

        code < 0xE000 or code > 0xEFFF ->
          {:halt,
           {:error,
            DslError.exception(
              module: module,
              path: [:a2a, :skill, name, :refusals],
              message: "0xE811: Refusal code #{inspect(code)} lies outside 0xE000..0xEFFF."
            )}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp check_refusal_list(module, name, _refusals) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill, name, :refusals],
       message: "0xE605: Every skill requires explicit fail-closed refusal slots."
     )}
  end
end
