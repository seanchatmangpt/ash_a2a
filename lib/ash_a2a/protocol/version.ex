defmodule AshA2A.Protocol.Version do
  @moduledoc """
  Helpers for the `A2A-Version` HTTP header (A2A v1.0 spec §3.6).

  Versions are negotiated as `Major.Minor` strings. Patch components are
  not significant and are stripped during normalization. Per spec §3.6.2
  an empty or missing version is interpreted as `"0.3"`.
  """

  # Single source of truth for the A2A protocol version carried by every
  # emitted Agent Card interface (spec v1.0, sections 4.4/8.2).
  @protocol_version "1.0"
  @draft_version "1.1"
  @well_known_path "/.well-known/agent-card.json"

  @default "1.0"
  @supported_default ["0.3", "1.0", "1.1"]

  @doc """
  The A2A protocol version (spec v1.0, sections 4.4/8.2): the single source of
  truth for the `protocolVersion` advertised on every emitted Agent Card
  interface.
  """
  @spec protocol_version() :: String.t()
  def protocol_version, do: @protocol_version

  @doc """
  The draft 1.1 version string. Advertised only when a mount explicitly opts in
  (`protocol_version: "1.1"`); 1.1-only wire fields reach only callers that
  negotiated it.
  """
  @spec draft_version() :: String.t()
  def draft_version, do: @draft_version

  @doc "The well-known Agent Card discovery path (spec v1.0, section 4.4)."
  @spec well_known_path() :: String.t()
  def well_known_path, do: @well_known_path

  @doc "Default version a client sends in the `A2A-Version` request header."
  @spec default() :: String.t()
  def default, do: @default

  @doc "Default list of versions a server accepts."
  @spec supported_default() :: [String.t()]
  def supported_default, do: @supported_default

  @doc """
  Whether `version` (a `Major.Minor[.Patch]` string; patch ignored) is at or
  above `minimum` (`Major.Minor`). Unparseable input is `false`.

      iex> AshA2A.Protocol.Version.at_least?("1.1", "1.1")
      true
      iex> AshA2A.Protocol.Version.at_least?("1.0.9", "1.1")
      false
      iex> AshA2A.Protocol.Version.at_least?("2.0", "1.1")
      true
  """
  @spec at_least?(String.t() | nil, String.t()) :: boolean()
  def at_least?(version, minimum) when is_binary(minimum) do
    case major_minor(version) do
      {:ok, v} ->
        case major_minor(minimum) do
          {:ok, m} -> v >= m
          :error -> false
        end

      :error ->
        false
    end
  end

  defp major_minor(version) when is_binary(version) do
    case Regex.run(~r/\A\s*(\d{1,4})\.(\d{1,4})(?:\.\d{1,4})?\s*\z/, version) do
      [_, major, minor] -> {:ok, {String.to_integer(major), String.to_integer(minor)}}
      _ -> :error
    end
  end

  defp major_minor(_), do: :error

  @doc """
  The version actually negotiated for a request: the normalized `Major.Minor`
  of the `A2A-Version` header value(s) (a list, string or `nil`; empty/missing
  is `"0.3"`, spec §3.6.2), or of a `%Plug.Conn{}`'s header / `A2A-Version`
  query parameter (spec §3.6.1, header wins).
  """
  @spec negotiated_version(term()) :: String.t()
  def negotiated_version(%{req_headers: _, query_string: _} = conn), do: from_conn(conn)
  def negotiated_version(header), do: parse_header(header)

  @doc """
  Reads the requested version from a conn: the `a2a-version` header, else the
  `A2A-Version` query parameter (spec §3.6.1 permits either), else `"0.3"`.
  """
  @spec from_conn(map()) :: String.t()
  def from_conn(%{req_headers: headers, query_string: query}) do
    # Precedence: first NON-BLANK header value, else first non-blank
    # `A2A-Version` query value (exact key), else "0.3". A blank header never
    # shadows a valid query value.
    case for({"a2a-version", v} <- headers, String.trim(v) != "", do: v) do
      [] -> parse_header(query_param(query))
      values -> parse_header(values)
    end
  end

  defp query_param(query) when is_binary(query) and query != "" do
    query
    |> String.split("&", trim: true)
    |> Enum.find_value(fn pair ->
      case String.split(pair, "=", parts: 2) do
        ["A2A-Version", value] ->
          decoded = URI.decode_www_form(value)
          if String.trim(decoded) == "", do: nil, else: decoded

        _ ->
          nil
      end
    end)
  end

  defp query_param(_), do: nil

  @doc """
  A rejected version made safe to echo in a response header: values that are
  not short printable tokens (CR/LF, control characters, oversize) become
  `"invalid"`, so a hostile `A2A-Version` can never break response framing.
  """
  @spec safe_echo(String.t()) :: String.t()
  def safe_echo(value) when is_binary(value) do
    if Regex.match?(~r/\A[A-Za-z0-9._-]{1,32}\z/, value), do: value, else: "invalid"
  end

  @doc """
  Records the negotiated `version` on `conn.private[:a2a][:version]` (the
  per-request slot `AshA2A.Protocol.Plug` already uses) so downstream code can
  gate behaviour with `at_least?/2`.
  """
  @spec put_negotiated(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def put_negotiated(conn, version) do
    a2a = Map.get(conn.private, :a2a, %{})
    %{conn | private: Map.put(conn.private, :a2a, Map.put(a2a, :version, version))}
  end

  @doc "The version recorded by `put_negotiated/2`, or `nil`."
  @spec get_negotiated(Plug.Conn.t()) :: String.t() | nil
  def get_negotiated(conn), do: conn.private |> Map.get(:a2a, %{}) |> Map.get(:version)

  @doc """
  Normalizes a version string to its `Major.Minor` form.

  - `nil` and `""` → `"0.3"` (per spec §3.6.2)
  - `"1.0.3"` → `"1.0"`
  - `"  0.3  "` → `"0.3"`

  Values that can't be parsed as `Major.Minor` are returned trimmed so the
  caller can include them in an error response.

  ## Examples

      iex> AshA2A.Protocol.Version.normalize("1.0.3")
      "1.0"

      iex> AshA2A.Protocol.Version.normalize(nil)
      "0.3"
  """
  @spec normalize(String.t() | nil) :: String.t()
  def normalize(nil), do: "0.3"
  def normalize(""), do: "0.3"

  def normalize(version) when is_binary(version) do
    case String.trim(version) do
      "" ->
        "0.3"

      trimmed ->
        case Regex.run(~r/^(\d{1,4})\.(\d{1,4})(?:\.\d{1,4})?\z/, trimmed) do
          [_, major, minor | _] -> major <> "." <> minor
          _ -> trimmed
        end
    end
  end

  @doc """
  Parses a Plug-style header value (list of strings, single string, or nil)
  into a normalized `Major.Minor` version. An empty list or missing value
  becomes `"0.3"`.
  """
  @spec parse_header([String.t()] | String.t() | nil) :: String.t()
  def parse_header(nil), do: "0.3"
  def parse_header([]), do: "0.3"
  def parse_header(value) when is_binary(value), do: normalize(value)
  def parse_header([value | _]) when is_binary(value), do: normalize(value)

  @doc """
  Returns `:ok` when `version` is in the supported list, otherwise
  `{:error, version}` with the rejected value so the caller can surface it
  in a `VersionNotSupportedError`.
  """
  @spec validate(String.t(), [String.t()]) :: :ok | {:error, String.t()}
  def validate(version, supported) when is_binary(version) and is_list(supported) do
    if version in supported, do: :ok, else: {:error, version}
  end
end
