# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.FetchPolicy do
  @moduledoc """
  Egress admission for URLs derived from remote documents (agent-card URLs,
  OIDC `jwks_uri`, discovery and introspection endpoints).

  Admission reuses `AshA2A.A2ATransport.WebhookPolicy` (the same range list as
  the push-notification sender); no second list exists.

  ## Configuration

      config :ash_a2a, :fetch_policy,
        require_https: true,
        block_private_ips: true

  Both default to `true`. Per-module overrides nest under the module key
  (`:card_cache`, `:security_validators`, `:oidc_discovery`) and win over the
  global keys:

      config :ash_a2a, :fetch_policy,
        oidc_discovery: [require_https: false, block_private_ips: false]

  Additional keys: `:allow_cidrs` (list, forwarded to `WebhookPolicy`) and
  `:resolver`.

  Redirects are never followed by callers (`redirect: false`), so an admitted
  URL cannot hop to an unadmitted host.
  """

  alias AshA2A.A2ATransport.WebhookPolicy

  @type module_key :: :card_cache | :security_validators | :oidc_discovery

  @doc "Effective policy for `module_key` as a keyword list."
  @spec policy(module_key()) :: keyword()
  def policy(module_key) do
    global = normalize_config(Application.get_env(:ash_a2a, :fetch_policy, []))
    local = normalize_config(Keyword.get(global, module_key, []))
    policy_merge(global, local)
  end

  defp normalize_config(%{} = map) do
    map
    |> Enum.filter(fn {k, _} -> is_atom(k) end)
    |> Enum.to_list()
  end

  defp normalize_config(list) when is_list(list) do
    if Keyword.keyword?(list), do: list, else: []
  end

  defp normalize_config(_), do: []

  defp policy_merge(global, local) do
    base = Keyword.drop(global, [:card_cache, :security_validators, :oidc_discovery])
    Keyword.merge([require_https: true, block_private_ips: true], Keyword.merge(base, local))
  end

  @doc """
  Admits `url` for `module_key` or returns `{:error, code, detail}`.
  """
  @spec admit(term(), module_key()) :: :ok | {:error, atom(), String.t()}
  def admit(url, module_key) do
    with {:ok, _pin} <- admit_pinned(url, module_key), do: :ok
  end

  @typedoc "Admitted connect target: `nil` when private-IP blocking is off (no pinning)."
  @type pin :: nil | {URI.t(), :inet.ip_address()}

  @doc """
  Like `admit/2`, but returns the admitted address so the fetch can connect to
  exactly that IP (`target/2`), closing the DNS-rebinding window. `{:ok, nil}`
  when `block_private_ips` is off (nothing was resolved, nothing to pin).
  """
  @spec admit_pinned(term(), module_key()) :: {:ok, pin()} | {:error, atom(), String.t()}
  def admit_pinned(url, module_key) when is_binary(url) do
    pol = policy(module_key)
    https? = Keyword.fetch!(pol, :require_https)

    if Keyword.fetch!(pol, :block_private_ips) do
      opts =
        [allow_http: not https?] ++ Keyword.take(pol, [:allow_cidrs, :resolver])

      case WebhookPolicy.admit(url, opts) do
        {:ok, %{uri: uri, addresses: [ip | _]}} ->
          {:ok, {uri, ip}}

        {:ok, _no_addresses} ->
          {:error, :refused_fetch_malformed, "fetch host resolved to no addresses"}

        {:error, _, _} = err ->
          err
      end
    else
      with :ok <- scheme_only(url, https?), do: {:ok, nil}
    end
  end

  def admit_pinned(_url, _module_key),
    do: {:error, :refused_fetch_malformed, "fetch url must be a string"}

  defp scheme_only(url, https?) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" ->
        :ok

      %URI{scheme: "http", host: h} when is_binary(h) and h != "" and not https? ->
        :ok

      %URI{scheme: s} ->
        {:error, :refused_webhook_scheme, "fetch scheme #{inspect(s)} is not admitted"}
    end
  end

  @doc """
  `{request_url, extra_headers, connect_options}` for an admitted `pin`: the
  IP is connected to directly while `Host`, TLS SNI and certificate
  verification keep the original hostname. `nil` pin leaves the URL untouched.
  """
  @spec target(String.t(), pin()) :: {String.t(), [{String.t(), String.t()}], keyword()}
  def target(url, nil), do: {url, [], []}

  def target(_url, {%URI{} = uri, ip}) do
    {URI.to_string(%{uri | host: pinned_host(ip)}), [{"host", host_header(uri)}],
     [hostname: uri.host]}
  end

  @doc """
  Bare address string for the URI `host` field. `URI.to_string/1` adds the IPv6
  brackets itself, so the host must not carry them.
  """
  @spec pinned_host(:inet.ip_address()) :: String.t()
  def pinned_host(ip), do: ip |> :inet.ntoa() |> to_string()

  @doc """
  `Host` header value for `uri`: IPv6 literals are bracketed, the port is
  appended only when it is not the scheme default.
  """
  @spec host_header(URI.t()) :: String.t()
  def host_header(%URI{host: host, port: port, scheme: scheme}) do
    h =
      if String.contains?(host, ":") and not String.starts_with?(host, "["),
        do: "[" <> host <> "]",
        else: host

    if port == nil or URI.default_port(scheme) == port, do: h, else: "#{h}:#{port}"
  end

  @doc """
  Req `into:` collector that buffers at most `max` body bytes and halts the
  transfer once exceeded (the response then carries private `:a2a_overflow`).
  """
  @spec collector(pos_integer()) :: (term(), term() -> {:cont | :halt, term()})
  def collector(max) do
    fn {:data, data}, {req, resp} ->
      acc = if is_binary(resp.body), do: resp.body, else: ""

      if byte_size(acc) + byte_size(data) > max do
        {:halt, {req, Req.Response.put_private(resp, :a2a_overflow, true)}}
      else
        {:cont, {req, %{resp | body: acc <> data}}}
      end
    end
  end

  @doc """
  Req `into:` collector that discards the body (status and headers are kept)
  and halts once more than `max` bytes arrive, marking private `:a2a_overflow`.
  Used by webhook delivery, where the receiver's body is never read.
  """
  @spec discard_collector(pos_integer()) :: (term(), term() -> {:cont | :halt, term()})
  def discard_collector(max) do
    fn {:data, data}, {req, resp} ->
      seen = Map.get(resp.private, :a2a_seen, 0) + byte_size(data)
      resp = Req.Response.put_private(resp, :a2a_seen, seen)

      if seen > max,
        do: {:halt, {req, Req.Response.put_private(resp, :a2a_overflow, true)}},
        else: {:cont, {req, resp}}
    end
  end

  @doc """
  Byte-capped, IP-pinned, non-redirecting fetch. `method` is `:get | :post`;
  `opts` are Req options plus `decode: :json | :raw` (default `:json`: a JSON
  body is decoded, anything else stays binary). Returns
  `{:error, {:refused_fetch_too_large, max}}` when the body exceeds `max`.
  """
  @spec fetch(:get | :post, String.t(), pin(), pos_integer(), keyword()) ::
          {:ok, Req.Response.t()}
          | {:error, {:refused_fetch_too_large, pos_integer()}}
          | {:error, Exception.t()}
  def fetch(method, url, pin, max, opts \\ []) when method in [:get, :post] do
    {decode, opts} = Keyword.pop(opts, :decode, :json)
    {target_url, extra, connect} = target(url, pin)

    opts =
      opts
      |> Keyword.update(:headers, extra, &(&1 ++ extra))
      |> Keyword.update(:connect_options, connect, &Keyword.merge(&1, connect))

    # compressed: false -> only suppresses the request accept-encoding offer.
    # decode_body: false -> skips Req's content-type body decoding (JSON etc.).
    # KD: response gzip inflation is UNVERIFIED -- `raw: true` (skips decompress_body
    # too) could not be confirmed for the locked req 0.7.5, so a server that sends
    # Content-Encoding unasked may still be inflated; callers decode JSON explicitly.
    base = [
      retry: false,
      redirect: false,
      compressed: false,
      decode_body: false,
      into: collector(max)
    ]

    case apply(Req, method, [target_url, Keyword.merge(base, opts)]) do
      {:ok, %{private: %{a2a_overflow: true}}} ->
        {:error, {:refused_fetch_too_large, max}}

      {:ok, %{} = resp} ->
        {:ok, decode_body(resp, decode)}

      {:error, _} = err ->
        err
    end
  end

  defp decode_body(%{body: body} = resp, :json) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> %{resp | body: decoded}
      {:error, _} -> resp
    end
  end

  defp decode_body(resp, _), do: resp

  @doc false
  # S42 refusal totality: this module's own code plus the reused
  # WebhookPolicy codes it can return from admit/2.
  @spec __sa2a_refusal_codes__() :: %{atom() => atom()}
  def __sa2a_refusal_codes__ do
    Map.merge(
      WebhookPolicy.__sa2a_refusal_codes__(),
      %{refused_fetch_malformed: :refused_structure, refused_fetch_too_large: :refused_bounds}
    )
  end

  @doc "Admission failure as the `%{code:, detail:}` map shape used by the validators."
  @spec error_map({:error, atom(), String.t()}, atom()) :: %{code: atom(), detail: String.t()}
  def error_map({:error, _code, detail}, code), do: %{code: code, detail: detail}
end
