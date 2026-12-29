if Code.ensure_loaded?(Plug) do
  defmodule AshA2A.Protocol.Plug.CardServe do
    @moduledoc """
    Shared Agent Card serving helpers for `AshA2A.Protocol.Plug` and
    `AshA2A.Transport.Plug` (A2A v1.0 §8.6.1 distribution headers):

      * `respond/5` -- conditional GET: `If-None-Match` (RFC 9110 §13.1.2, weak
        comparison, comma-separated value lists, `*`) takes precedence over
        `If-Modified-Since` (§13.1.3); a satisfied precondition answers `304`
        carrying the SAME `ETag` / `Last-Modified` / `Cache-Control` headers.
      * `signed_body/2` -- serve-time card signing (`:sign_with`), memoised by
        the unsigned body so the signed bytes -- and therefore the `ETag` --
        are stable across requests even for randomised signature algorithms
        (ES256).
      * `http_date/1` / `parse_http_date/1` -- IMF-fixdate round trip.
    """

    import Plug.Conn

    @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
    @cache_table :ash_a2a_card_serve_cache
    @max_entries 128

    @doc """
    Sends the card `body` with `etag`, `last_modified` (an IMF-fixdate string)
    and `cache_control`, or a `304` with the same headers when the request's
    validators match.
    """
    @spec respond(Plug.Conn.t(), binary(), String.t(), String.t(), String.t()) :: Plug.Conn.t()
    def respond(conn, body, etag, last_modified, cache_control) do
      conn =
        conn
        |> put_resp_header("etag", etag)
        |> put_resp_header("last-modified", last_modified)
        # Plug defaults every response to "max-age=0, private, must-revalidate",
        # which is wrong for a public, shareable agent card.
        |> put_resp_header("cache-control", cache_control)

      if not_modified?(conn, etag, last_modified) do
        conn |> send_resp(304, "") |> halt()
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, body)
        |> halt()
      end
    end

    @doc """
    Whether the request's conditional headers are satisfied by the current
    representation (`etag`, `last_modified`).
    """
    @spec not_modified?(Plug.Conn.t(), String.t(), String.t()) :: boolean()
    def not_modified?(conn, etag, last_modified) do
      case get_req_header(conn, "if-none-match") do
        [] -> modified_since_check(conn, last_modified)
        values -> none_match?(values, etag)
      end
    end

    defp none_match?(values, etag) do
      candidates =
        values
        |> Enum.flat_map(&String.split(&1, ","))
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      "*" in candidates or Enum.any?(candidates, &(weak_tag(&1) == weak_tag(etag)))
    end

    # Weak comparison (RFC 9110 §8.8.3.2): the `W/` prefix is ignored.
    defp weak_tag("W/" <> tag), do: tag
    defp weak_tag(tag), do: tag

    defp modified_since_check(conn, last_modified) do
      case get_req_header(conn, "if-modified-since") do
        [ims | _] ->
          case parse_http_date(ims) do
            {:ok, since} ->
              case parse_http_date(last_modified) do
                {:ok, current} -> current <= since
                :error -> false
              end

            :error ->
              false
          end

        [] ->
          false
      end
    end

    @doc "Formats a `DateTime` as an RFC 9110 IMF-fixdate (UTC)."
    @spec http_date(DateTime.t()) :: String.t()
    def http_date(%DateTime{} = dt) do
      dt
      |> DateTime.to_unix()
      |> DateTime.from_unix!()
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")
    end

    @doc "Parses an IMF-fixdate into Unix seconds."
    @spec parse_http_date(String.t()) :: {:ok, integer()} | :error
    def parse_http_date(value) when is_binary(value) do
      case Regex.run(
             ~r/\A\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT\z/,
             String.trim(value)
           ) do
        [_, d, mon, y, h, mi, s] ->
          case Enum.find_index(@months, &(&1 == mon)) do
            nil ->
              :error

            month ->
              {day, ""} = Integer.parse(d)
              {year, ""} = Integer.parse(y)

              if :calendar.valid_date(year, month + 1, day) do
                {hour, ""} = Integer.parse(h)
                {min, ""} = Integer.parse(mi)
                {sec, ""} = Integer.parse(s)

                gregorian =
                  :calendar.datetime_to_gregorian_seconds(
                    {{year, month + 1, day}, {hour, min, sec}}
                  )

                {:ok, gregorian - 62_167_219_200}
              else
                :error
              end
          end

        nil ->
          :error
      end
    end

    def parse_http_date(_), do: :error

    @doc """
    Encodes `json` (the wire card map) to a body binary, signing it first when
    `sign_with` is configured. Two forms:

      * `[jwk: private_jwk, kid: kid, alg: "ES256" | "EdDSA"]` -- a standard
        A2A v1.1 `AgentCardSignature` entry (`protected`, `signature`): a
        detached JWS over the RFC 8785 canonical JSON of the exact served
        document minus `signatures`, by `AshA2A.Protocol.AgentCardSignature`.
        `:kid` defaults to the JWK's `"kid"`; `:alg` is inferred from the key.
        A key that cannot sign raises `ArgumentError`: a card configured to be
        signed is never served unsigned.
      * `[key:, alg:, kid:]` -- the older `AshA2A.Protocol.CardSigner.sign/2`
        scheme (HS256/RS256/ES256 with a digest header).

    The signed body is memoised under the digest of the unsigned body and the
    signing options, so repeated requests serve byte-identical bytes (stable
    `ETag`).
    """
    @spec signed_body(map(), keyword() | nil) :: binary()
    def signed_body(json, nil), do: Jason.encode!(json)

    def signed_body(json, sign_with) when is_list(sign_with) and sign_with != [] do
      unsigned = Jason.encode!(json)

      cache_key =
        {__MODULE__, :signed,
         :crypto.hash(:sha512, [
           unsigned,
           :erlang.term_to_binary(Enum.sort(sign_with), [:deterministic])
         ])}

      ensure_cache_table()

      case :ets.lookup(@cache_table, cache_key) do
        [{^cache_key, body}] ->
          body

        [] ->
          body = json |> sign(sign_with) |> Jason.encode!()
          AshA2A.Protocol.Plug.CardServe.CacheOwner.put(@cache_table, cache_key, body, @max_entries)
      end
    end

    defp ensure_cache_table do
      if :ets.whereis(@cache_table) == :undefined do
        case AshA2A.Protocol.Plug.CardServe.CacheOwner.ensure_started(@cache_table) do
          :ok -> :ok
          {:error, _reason} -> raise RuntimeError, "failed to initialize agent card cache"
        end
      else
        :ok
      end
    end

    @doc """
    Signs a card map with `sign_with` (the forms of `signed_body/2`) and
    returns the map with its `signatures` entry. Used for cards that are not
    served through `signed_body/2`, such as the authenticated extended card.
    """
    @spec sign_card(map(), keyword()) :: map()
    def sign_card(json, sign_with)
        when is_map(json) and is_list(sign_with) and sign_with != [],
        do: sign(json, sign_with)

    defp sign(json, sign_with) do
      case Keyword.fetch(sign_with, :jwk) do
        {:ok, jwk} when is_map(jwk) -> sign_jws(json, jwk, sign_with)
        _ -> AshA2A.Protocol.CardSigner.sign(json, sign_with)
      end
    end

    # The signature covers the document a client decodes from the served
    # bytes: the card is normalised to its wire form (string keys) first.
    defp sign_jws(json, jwk, sign_with) do
      wire = json |> Jason.encode!() |> Jason.decode!()

      opts =
        sign_with
        |> Keyword.take([:kid, :alg])
        |> Keyword.put_new(:kid, Map.get(jwk, "kid"))

      case AshA2A.Protocol.AgentCardSignature.sign(wire, jwk, opts) do
        {:ok, entry} ->
          AshA2A.Protocol.AgentCardSignature.attach(wire, [entry])

        {:error, _reason} ->
          raise ArgumentError, "cannot sign the agent card"
      end
    end
  end

  defmodule AshA2A.Protocol.Plug.CardServe.CacheOwner do
    @moduledoc """
    Long-lived owner of the `:ash_a2a_card_serve_cache` ETS table.

    Started lazily and unlinked on first signed-card serve so HTTP request
    process exit never drops the ETS table, and serializes bounded-cache
    insertions with FIFO eviction at `@max_entries`.
    """
    use GenServer

    @doc "Starts the cache owner unlinked if it is not already running."
    @spec ensure_started(atom()) :: :ok | {:error, term()}
    def ensure_started(table) when is_atom(table) do
      case GenServer.start(__MODULE__, table, name: __MODULE__) do
        {:ok, _pid} ->
          :ok

        {:error, {:already_started, pid}} ->
          if :ets.whereis(table) == :undefined do
            GenServer.call(pid, :ensure_ready)
          else
            :ok
          end

        {:error, reason} ->
          {:error, reason}
      end
    end

    @doc "Inserts `body` under `key` with FIFO eviction when `table` reaches `max_entries`."
    @spec put(atom(), term(), binary(), pos_integer()) :: binary()
    def put(table, key, body, max_entries)
        when is_atom(table) and is_binary(body) and is_integer(max_entries) and max_entries > 0 do
      GenServer.call(__MODULE__, {:put, key, body, max_entries})
    end

    @impl GenServer
    def init(table) do
      :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
      {:ok, %{table: table, queue: :queue.new()}}
    end

    @impl GenServer
    def handle_call(:ensure_ready, _from, %{table: table} = state) do
      if :ets.whereis(table) == :undefined do
        :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
        {:reply, :ok, %{state | queue: :queue.new()}}
      else
        {:reply, :ok, state}
      end
    end

    @impl GenServer
    def handle_call({:put, key, body, max_entries}, _from, %{table: table, queue: queue} = state) do
      queue =
        if :ets.whereis(table) == :undefined do
          :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
          :queue.new()
        else
          queue
        end

      case :ets.lookup(table, key) do
        [{^key, existing}] ->
          {:reply, existing, %{state | queue: queue}}

        [] ->
          queue = evict_to_capacity(table, queue, max_entries)
          :ets.insert(table, {key, body})
          {:reply, body, %{state | queue: :queue.in(key, queue)}}
      end
    end

    defp evict_to_capacity(table, queue, max_entries) do
      if :ets.info(table, :size) >= max_entries do
        case :queue.out(queue) do
          {{:value, oldest_key}, rest} ->
            :ets.delete(table, oldest_key)
            evict_to_capacity(table, rest, max_entries)

          {:empty, empty} ->
            :ets.delete_all_objects(table)
            empty
        end
      else
        queue
      end
    end
  end
end
