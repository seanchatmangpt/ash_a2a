# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DfCM.FleetIntake do
  @moduledoc """
  DfCM fleet-capability intake.

  The donor ontology is canonical. The JSON manifest and per-donor modules are
  projections. Every imported capability is evidence-only at this boundary:
  authority is NONE and consequence is EVIDENCE_ONLY. Native donor runtimes
  remain the owners of their own semantics.

  This module does not copy donor implementations and cannot actuate.
  """

  alias AshA2A.Identity.Canonical
  alias AshA2A.Semantic.Envelope

  @manifest_path Path.expand("../../../priv/dfcm/fleet/manifest.json", __DIR__)
  @standing_manifest_path Path.expand("../../../priv/dfcm/fleet/standing-release.json", __DIR__)
  @external_resource @manifest_path
  @external_resource @standing_manifest_path
  @manifest @manifest_path |> File.read!() |> Jason.decode!()
  @standing_donor @standing_manifest_path |> File.read!() |> Jason.decode!()
  @all_donors @manifest["donors"] ++ [@standing_donor]
  @composed_manifest Map.put(@manifest, "donors", @all_donors)
  @donors Map.new(@all_donors, fn donor -> {donor["id"], donor} end)
  @sha40 ~r/\A[0-9a-f]{40}\z/

  @spec manifest() :: map()
  def manifest, do: @composed_manifest

  @spec ids() :: [String.t()]
  def ids, do: @donors |> Map.keys() |> Enum.sort()

  @spec fetch(String.t()) :: {:ok, map()} | {:error, map()}
  def fetch(id) when is_binary(id) do
    case Map.fetch(@donors, id) do
      {:ok, donor} -> {:ok, donor}
      :error -> {:error, %{code: :unknown_dfcm_donor, donor: id}}
    end
  end

  @spec fetch!(String.t()) :: map()
  def fetch!(id), do: Map.fetch!(@donors, id)

  @spec validate() :: :ok | {:error, map()}
  def validate do
    Enum.reduce_while(ids(), :ok, fn id, :ok ->
      case validate_donor(fetch!(id)) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @spec exact_subject?(String.t(), String.t()) :: boolean()
  def exact_subject?(id, subject) when is_binary(subject) do
    case fetch(id) do
      {:ok, donor} -> donor["subject"] == subject
      {:error, _} -> false
    end
  end

  @spec digest(String.t()) :: {:ok, String.t()} | {:error, map()}
  def digest(id) do
    with {:ok, donor} <- fetch(id),
         :ok <- validate_donor(donor) do
      Canonical.digest_sha512(donor)
    end
  end

  @spec project(String.t(), map()) :: {:ok, map()} | {:error, map()}
  def project(id, payload \\ %{}) when is_map(payload) do
    with {:ok, donor} <- fetch(id),
         :ok <- validate_donor(donor),
         {:ok, payload_digest} <- Canonical.digest_sha512(payload),
         {:ok, donor_digest} <- Canonical.digest_sha512(donor) do
      {:ok,
       %{
         "schema" => "ash-a2a.dfcm-fleet-projection.v1",
         "donor" => donor["id"],
         "subject" => donor["subject"],
         "capability" => donor["capability"],
         "owner" => donor["owner"],
         "donorDigest" => donor_digest,
         "payloadDigest" => payload_digest,
         "authority" => "NONE",
         "consequence" => "EVIDENCE_ONLY",
         "standing" => "CANDIDATE",
         "standingBinding" => standing_binding(donor)
       }}
    end
  end

  @spec admit_projection(String.t(), map()) :: {:ok, map()} | {:error, map()}
  def admit_projection(id, projection) when is_map(projection) do
    with {:ok, donor} <- fetch(id),
         :ok <- validate_donor(donor),
         {:ok, donor_digest} <- Canonical.digest_sha512(donor),
         :ok <-
           require_projection(projection["schema"] == "ash-a2a.dfcm-fleet-projection.v1", :schema),
         :ok <- require_projection(projection["donor"] == id, :donor),
         :ok <- require_projection(projection["subject"] == donor["subject"], :subject),
         :ok <- require_projection(projection["capability"] == donor["capability"], :capability),
         :ok <- require_projection(projection["owner"] == donor["owner"], :owner),
         :ok <- require_projection(projection["donorDigest"] == donor_digest, :donor_digest),
         :ok <- require_projection(digest?(projection["payloadDigest"]), :payload_digest),
         :ok <- require_projection(projection["authority"] == "NONE", :authority),
         :ok <- require_projection(projection["consequence"] == "EVIDENCE_ONLY", :consequence),
         :ok <- require_projection(projection["standing"] == "CANDIDATE", :standing),
         :ok <-
           require_projection(
             projection["standingBinding"] == standing_binding(donor),
             :standing_binding
           ) do
      {:ok, projection}
    end
  end

  def admit_projection(id, other),
    do: {:error, %{code: :refused_dfcm_projection_shape, donor: id, observed: other}}

  @spec envelope(String.t()) :: {:ok, Envelope.t()} | {:error, term()}
  def envelope(id) do
    with {:ok, donor} <- fetch(id),
         :ok <- validate_donor(donor) do
      Envelope.new(%{
        envelope_id: "urn:ash-a2a:dfcm:fleet:#{donor["id"]}:#{donor["sha"]}",
        kind: "sa2a:FleetCapabilityDonor",
        subjects: [donor["subject"]],
        semantic_basis: ["urn:ash-a2a:dfcm:capability:#{donor["capability"]}"],
        provenance: %{
          "dfcm" => true,
          "repository" => donor["repository"],
          "sha" => donor["sha"],
          "owner" => donor["owner"],
          "standing_binding" => standing_binding(donor)
        },
        consequence_class: "none",
        authority_requirement: "none",
        bounds: %{
          "authority" => "NONE",
          "consequence" => "EVIDENCE_ONLY",
          "falsifier" => donor["falsifier"],
          "standing_binding" => standing_binding(donor)
        }
      })
    end
  end

  defp validate_donor(donor) do
    cond do
      not is_binary(donor["id"]) or donor["id"] == "" ->
        invalid_field(:id, donor["id"])

      not is_binary(donor["repository"]) or
          not String.starts_with?(donor["repository"], "seanchatmangpt/") ->
        invalid_field(:repository, donor["repository"])

      not is_binary(donor["sha"]) or not Regex.match?(@sha40, donor["sha"]) ->
        invalid_field(:sha, donor["sha"])

      donor["subject"] != donor["repository"] <> "@" <> donor["sha"] ->
        invalid_field(:subject, donor["subject"])

      not is_binary(donor["capability"]) or donor["capability"] == "" ->
        invalid_field(:capability, donor["capability"])

      not is_binary(donor["owner"]) or donor["owner"] == "" ->
        invalid_field(:owner, donor["owner"])

      standing_closed?(donor) and
          (not is_binary(donor["standing_source"]) or donor["standing_source"] == "") ->
        invalid_field(:standing_source, donor["standing_source"])

      standing_closed?(donor) and donor["technical_standing"] != "QUALIFIED" ->
        invalid_field(:technical_standing, donor["technical_standing"])

      standing_closed?(donor) and donor["external_standing"] != "UNSPECIFIED" ->
        invalid_field(:external_standing, donor["external_standing"])

      standing_closed?(donor) and donor["runtime_authority"] != "NONE" ->
        invalid_field(:runtime_authority, donor["runtime_authority"])

      standing_closed?(donor) and
          Enum.any?(
            [
              "requires_exact_subject",
              "requires_release_binding",
              "requires_frozen_closure",
              "requires_receipt_replay_binding"
            ],
            &(donor[&1] != true)
          ) ->
        invalid_field(:standing_requirements, standing_binding(donor))

      donor["authority"] != "NONE" ->
        invalid_field(:authority, donor["authority"])

      donor["consequence"] != "EVIDENCE_ONLY" ->
        invalid_field(:consequence, donor["consequence"])

      not is_list(donor["reuse"]) or donor["reuse"] == [] ->
        invalid_field(:reuse, donor["reuse"])

      not is_list(donor["negative_knowledge"]) or donor["negative_knowledge"] == [] ->
        invalid_field(:negative_knowledge, donor["negative_knowledge"])

      not is_binary(donor["falsifier"]) or donor["falsifier"] == "" ->
        invalid_field(:falsifier, donor["falsifier"])

      true ->
        :ok
    end
  end

  defp standing_closed?(donor) do
    not is_nil(donor["standing_source"]) or
      not is_nil(donor["technical_standing"]) or
      not is_nil(donor["external_standing"]) or
      not is_nil(donor["runtime_authority"])
  end

  defp standing_binding(donor) do
    %{
      "source" => donor["standing_source"],
      "technicalStanding" => donor["technical_standing"],
      "externalStanding" => donor["external_standing"],
      "runtimeAuthority" => donor["runtime_authority"],
      "requiresExactSubject" => donor["requires_exact_subject"],
      "requiresReleaseBinding" => donor["requires_release_binding"],
      "requiresFrozenClosure" => donor["requires_frozen_closure"],
      "requiresReceiptReplayBinding" => donor["requires_receipt_replay_binding"]
    }
  end

  defp digest?("sha512:" <> hex), do: non_zero_hex?(hex, 128)
  defp digest?(_), do: false

  defp non_zero_hex?(hex, len) when byte_size(hex) == len do
    hex != String.duplicate("0", len) and lower_hex?(hex)
  end

  defp non_zero_hex?(_, _), do: false

  defp lower_hex?(<<c, rest::binary>>) when c in ?0..?9 or c in ?a..?f, do: lower_hex?(rest)
  defp lower_hex?(<<>>), do: true
  defp lower_hex?(_), do: false

  defp require_projection(true, _field), do: :ok

  defp require_projection(false, field),
    do: {:error, %{code: :refused_dfcm_projection, field: field}}

  defp invalid_field(field, observed),
    do: {:error, %{code: :invalid_dfcm_donor, field: field, observed: observed}}
end
