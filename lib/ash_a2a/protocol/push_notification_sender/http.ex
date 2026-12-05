if Code.ensure_loaded?(Req) do
  defmodule AshA2A.Protocol.PushNotificationSender.HTTP do
    @moduledoc """
    Default `AshA2A.Protocol.PushNotificationSender`, POSTing payloads with `Req`.

    Available only when the optional `:req` dependency is present, and used
    automatically when it is.

    ## Options

    - `:timeout` — per-attempt receive timeout in ms (default: `15_000`). The
      spec recommends 10-30s.
    - `:attempts` — total delivery attempts including the first
      (default: `3`). Retries back off exponentially from 200ms.
    - `:require_https` — reject `http://` webhook URLs (default: `true`).
    - `:block_private_ips` — reject loopback, link-local and RFC 1918 hosts
      (default: `true`). The delivery connects to the address that was
      admitted, never to a second DNS answer.
    - `:resolver`, `:allow_cidrs` — passed to
      `AshA2A.A2ATransport.WebhookPolicy` (a custom resolver; CIDRs allowed
      despite the private-address block).

    ## Opting out for local development

    Both hardening options are ON by default: an agent that accepts webhook
    URLs from untrusted callers must not become an SSRF or plaintext-credential
    channel by accident. The spec makes SSRF protection and HTTPS a SHOULD for
    the agent, not a MUST, and the defaults do break ordinary local
    development — a webhook receiver on `localhost` is how the A2A compliance
    suite itself tests delivery — so both are explicit opt-OUTs, intended to
    be set loudly at the construction site:

        # Development / compliance-suite receiver on localhost:
        MyAgent.start_link(
          push_sender: {AshA2A.Protocol.PushNotificationSender.HTTP,
                        require_https: false, block_private_ips: false}
        )
    """

    @behaviour AshA2A.Protocol.PushNotificationSender

    require Logger

    @default_timeout 15_000
    @default_attempts 3
    @base_backoff_ms 200
    @max_backoff_ms 5_000
    @max_response_bytes 65_536

    @impl AshA2A.Protocol.PushNotificationSender
    def deliver(config, payload, opts \\ []) do
      with :ok <- validate_auth(config),
           {:ok, pin} <- validate_url(config.url, opts) do
        attempts = Keyword.get(opts, :attempts, @default_attempts)
        post_with_retry(config, payload, Keyword.put(opts, :pin, pin), attempts, 1)
      end
    end

    # The configured credentials travel verbatim inside the `authorization`
    # request header. A credential carrying CR/LF/NUL is a header-injection /
    # request-smuggling vector (and would only crash the delivery process in
    # Mint anyway), so it is refused typed before any connection is opened.
    defp validate_auth(%{authentication: %{scheme: scheme, credentials: credentials}})
         when is_binary(scheme) and is_binary(credentials) do
      if safe_header_value?(scheme) and safe_header_value?(credentials),
        do: :ok,
        else: {:error, {:invalid_credentials, :control_characters}}
    end

    defp validate_auth(%{token: token}) when is_binary(token) do
      if safe_header_value?(token),
        do: :ok,
        else: {:error, {:invalid_credentials, :control_characters}}
    end

    defp validate_auth(_config), do: :ok

    defp safe_header_value?(value),
      do: value != "" and not String.contains?(value, ["\r", "\n", "\0"])

    defp post_with_retry(config, payload, opts, attempts, attempt) do
      case post(config, payload, opts) do
        :ok ->
          :ok

        {:error, reason} when attempt < attempts ->
          Logger.debug(
            "A2A push delivery attempt #{attempt}/#{attempts} failed: #{inspect(reason)}"
          )

          # SLEEP-CLASS: SCHEDULING (capped exponential delivery backoff)
          Process.sleep(min(@base_backoff_ms * 2 ** (attempt - 1), @max_backoff_ms))
          post_with_retry(config, payload, opts, attempts, attempt + 1)

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp post(config, payload, opts) do
      {url, extra_headers, connect_options} = target(config.url, Keyword.get(opts, :pin))

      req_opts = [
        headers: headers(config) ++ extra_headers,
        connect_options: connect_options,
        receive_timeout: Keyword.get(opts, :timeout, @default_timeout),
        json: payload,
        retry: false,
        redirect: false,
        compressed: false,
        decode_body: false,
        # The receiver's body is never read: discard it, fail past 64 KB.
        into: AshA2A.Protocol.FetchPolicy.discard_collector(@max_response_bytes)
      ]

      # Total per-attempt deadline (receive_timeout is per chunk).
      deadline = Keyword.get(opts, :attempt_deadline, 30_000)

      task =
        Task.async(fn ->
          try do
            Req.post(url, req_opts)
          rescue
            e -> {:error, e}
          catch
            kind, reason -> {:error, {kind, reason}}
          end
        end)

      case Task.yield(task, deadline) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, %Req.Response{private: %{a2a_overflow: true}}}} ->
          {:error, {:response_too_large, @max_response_bytes}}

        {:ok, {:ok, %Req.Response{status: status}}} when status in 200..299 ->
          :ok

        {:ok, {:ok, %Req.Response{status: status}}} ->
          {:error, {:http_status, status}}

        {:ok, {:error, reason}} ->
          {:error, reason}

        nil ->
          {:error, {:attempt_deadline_exceeded, deadline}}

        {:exit, reason} ->
          {:error, {:exit, reason}}
      end
    end

    # The admitted address is connected to directly (the name is only SNI and
    # the Host header), so a DNS answer that changes between admission and
    # delivery (rebinding) cannot redirect the request inward.
    defp target(url, nil), do: {url, [], []}

    defp target(url, pin), do: AshA2A.Protocol.FetchPolicy.target(url, pin)

    # The spec requires the configured credentials to travel as an
    # Authorization header; `token` is the v0.3 spelling of the same thing.
    defp headers(config) do
      case authorization(config) do
        nil -> []
        value -> [{"authorization", value}]
      end
    end

    defp authorization(%{authentication: %{scheme: scheme, credentials: credentials}})
         when is_binary(scheme) and is_binary(credentials) do
      "#{scheme} #{credentials}"
    end

    defp authorization(%{token: token}) when is_binary(token), do: "Bearer #{token}"
    defp authorization(_config), do: nil

    defp validate_url(url, opts) do
      uri = URI.parse(url)

      cond do
        # Only HTTP(S) delivery is defined; a caller-supplied config URL with
        # any other scheme (file://, ftp://, gopher://...) is refused before
        # Req ever sees it — unconditionally, dev-friendly defaults or not.
        uri.scheme not in ["http", "https"] ->
          {:error, {:unsupported_scheme, uri.scheme}}

        Keyword.get(opts, :require_https, true) and uri.scheme != "https" ->
          {:error, {:insecure_url, url}}

        Keyword.get(opts, :block_private_ips, true) and private_host?(uri.host) ->
          {:error, {:private_host, uri.host}}

        Keyword.get(opts, :block_private_ips, true) ->
          # Resolve the host and refuse any non-public address (DNS names that
          # point inside, IPv4-mapped v6, CGNAT, ULA, link-local, metadata).
          admit_resolved(url, opts)

        true ->
          {:ok, nil}
      end
    end

    defp admit_resolved(url, opts) do
      allow_http = not Keyword.get(opts, :require_https, true)

      case AshA2A.A2ATransport.WebhookPolicy.admit(
             url,
             [allow_http: allow_http] ++ Keyword.take(opts, [:resolver, :allow_cidrs])
           ) do
        {:ok, %{uri: uri, addresses: [ip | _]}} -> {:ok, {uri, ip}}
        {:error, code, _detail} -> {:error, {:private_host, code}}
      end
    end

    defp private_host?(nil), do: true
    defp private_host?("localhost"), do: true

    # Literal addresses defer to the one blocklist (0.0.0.0, CGNAT, ULA,
    # link-local, IPv4-mapped v6, ...); names are resolved and checked later.
    defp private_host?(host) do
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, ip} -> AshA2A.A2ATransport.WebhookPolicy.blocked_address?(ip)
        _ -> false
      end
    end
  end
end
