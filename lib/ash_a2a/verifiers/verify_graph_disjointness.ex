defmodule AshA2a.Verifiers.VerifyGraphDisjointness do
  @moduledoc """
  Compile-time verifier enforcing six-graph disjointness (0xE409)
  and public-ontology URI schemes with DCAT = false (0xE102).
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Extension
  alias Spark.Error.DslError

  @six_graphs [:g_tbox, :g_charter, :g_telemetry, :g_design, :g_verdict, :g_quarantine]
  @retired_graphs [:g_obs, :g_pol, :g_plan, :g_cand, :g_rcpt]
  @admission_outputs [:g_charter, :g_verdict]
  @allowed_uri_regex ~r/\A(urn:(oid|uuid):|ni:\/\/\/sha-512;|did:)[^\s]+\z/

  @impl true
  def verify(dsl_state) do
    if foundry_enabled?(dsl_state) do
      module = Extension.get_persisted(dsl_state, :module)
      skills = Extension.get_entities(dsl_state, [:a2a])
      policy_uri = agent_card_opt(dsl_state, :odrl_policy_uri, nil)

      with :ok <- verify_policy_uri(module, policy_uri),
           :ok <- verify_skills(module, skills) do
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

  defp verify_policy_uri(module, uri) when is_binary(uri) do
    cond do
      String.contains?(String.downcase(uri), "dcat") ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :agent_card, :odrl_policy_uri],
           message: "0xE102: DCAT = false forbids DCAT references in policy URI."
         )}

      Regex.match?(@allowed_uri_regex, uri) ->
        :ok

      true ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :agent_card, :odrl_policy_uri],
           message: "0xE102: Policy URI requires urn:oid:, urn:uuid:, ni:///sha-512;, or did: scheme."
         )}
    end
  end

  defp verify_policy_uri(module, _invalid) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :agent_card, :odrl_policy_uri],
       message: "0xE102: Agent card requires an ODRL 2.2 policy URI."
     )}
  end

  defp verify_skills(module, skills) do
    Enum.reduce_while(skills, :ok, fn skill, :ok ->
      case verify_skill_graphs(module, skill) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp verify_skill_graphs(module, %{name: name, wave: wave, graph_in: g_in, graph_out: g_out}) do
    cond do
      g_in in @retired_graphs or g_out in @retired_graphs ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name],
           message: "0xE101: Skill references a retired five-graph name."
         )}

      g_out not in @six_graphs ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :graph_out],
           message: "0xE101: graph_out must belong to the six-graph lattice."
         )}

      g_in == :external_untrusted and (wave != 0 or g_out != :g_quarantine) ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name],
           message: "0xE409: External untrusted inputs must enter G_QUARANTINE in Wave 0."
         )}

      g_in != :external_untrusted and g_in not in @six_graphs ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name, :graph_in],
           message: "0xE101: graph_in must belong to the six-graph lattice."
         )}

      g_in == :g_quarantine and g_out in @admission_outputs ->
        {:error,
         DslError.exception(
           module: module,
           path: [:a2a, :skill, name],
           message: "0xE409: Admission gates cannot read G_QUARANTINE directly."
         )}

      true ->
        :ok
    end
  end

  defp verify_skill_graphs(module, _invalid) do
    {:error,
     DslError.exception(
       module: module,
       path: [:a2a, :skill],
       message: "0xE101: Malformed skill entity missing required graph fields."
     )}
  end
end
