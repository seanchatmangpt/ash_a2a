# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.PolicyEvidence.PdpClient do
  @moduledoc """
  Req-based AuthZEN PDP client (the PEP side). It yields `PolicyEvidence` only;
  it never calls the authority or an actuator. Redirects are disabled so a
  response cannot come from a PDP other than the configured identifier.

  `req_options` is filtered by `AshA2A.C2.RemoteOptions.build/2` (only `:plug`
  when `:c2_allow_test_plug` is enabled) and merged under the client's fixed
  request options (`method`, `url`, `redirect: false`, `retry: false`, and
  egress-pinned headers/TLS options), so caller overrides never weaken transport
  invariants.
  Outside the test-plug seam (`:c2_allow_test_plug`), both `pdp` and
  `metadata["access_evaluation_endpoint"]` are admitted through
  `AshA2A.Egress.EndpointPolicy.admit/1` and pinned to the admitted IP.
  """

  alias AshA2A.C2.{AuthorityRequest, PolicyEvidence, RemoteOptions, Wire}
  alias AshA2A.Egress.EndpointPolicy

  @metadata_path "/.well-known/authzen-configuration"
  @tls_transport_opts [
    verify: :verify_peer,
    depth: 4,
    versions: [:"tlsv1.3"],
    supported_groups: [:mlkem1024, :secp384r1],
    ciphers: [%{cipher: :aes_256_gcm, key_exchange: :any, mac: :aead, prf: :sha384}]
  ]

  @spec evidence(AuthorityRequest.t(), binary(), keyword()) ::
          {:ok, PolicyEvidence.t()} | {:error, atom() | {:c2_endpoint_refused, atom()}}
  def evidence(%AuthorityRequest{} = r, pdp, req_options \\ []) when is_binary(pdp) do
    with :ok <- https(pdp),
         {:ok, metadata} <- request(:get, pdp, @metadata_path, nil, req_options),
         :ok <- PolicyEvidence.validate_metadata(metadata, pdp),
         {:ok, sarc} <- PolicyEvidence.sarc_request(r),
         {:ok, endpoint} <- endpoint(metadata),
         {:ok, response} <- request(:post, endpoint, "", sarc, req_options) do
      PolicyEvidence.from_response(r, response, pdp, metadata)
    end
  end

  defp endpoint(%{"access_evaluation_endpoint" => e}) when is_binary(e), do: {:ok, e}
  defp endpoint(_), do: {:error, :pdp_endpoint_missing}

  defp request(method, url, path, body, opts) do
    ctx = %{c2_req_options: opts}
    plug? = Keyword.get(RemoteOptions.build([], ctx), :plug) != nil

    with {:ok, pinned} <- pinned(url, path, plug?) do
      base =
        ([method: method, compressed: false, decode_body: false] ++
           pinned ++ if(body, do: [json: body], else: []))
        |> with_cnsa2_tls()

      case Req.request(RemoteOptions.build(base, ctx)) do
        {:ok, %Req.Response{status: 200, body: b}} when is_binary(b) -> decode_json_map(b)
        {:ok, _} -> {:error, :pdp_bad_response}
        {:error, _} -> {:error, :pdp_unreachable}
      end
    end
  end

  defp decode_json_map(body) do
    case Wire.strict_json(body) do
      {:ok, %{} = map} -> {:ok, map}
      {:ok, _} -> {:error, :pdp_bad_response}
      {:error, :duplicate_json_key} -> {:error, :duplicate_json_key}
      {:error, :invalid_certificate_wire} -> {:error, :pdp_bad_response}
    end
  end

  defp with_cnsa2_tls(opts) do
    Keyword.update(
      opts,
      :connect_options,
      [transport_opts: @tls_transport_opts],
      &Keyword.update(&1, :transport_opts, @tls_transport_opts, fn transport_opts ->
        Keyword.merge(transport_opts, @tls_transport_opts)
      end)
    )
  end

  defp pinned(url, path, true) do
    target = if path == "", do: url, else: String.trim_trailing(url, "/") <> path
    {:ok, [url: target, redirect: false, retry: false]}
  end

  defp pinned(url, path, false) do
    case EndpointPolicy.admit(url) do
      {:ok, admitted} -> {:ok, EndpointPolicy.request_options(admitted, path)}
      {:error, code, _detail} -> {:error, {:c2_endpoint_refused, code}}
    end
  end

  defp https(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
      when is_binary(host) and host != "" ->
        :ok

      _ ->
        {:error, :pdp_not_https}
    end
  end

  defp https(_), do: {:error, :pdp_not_https}
end
