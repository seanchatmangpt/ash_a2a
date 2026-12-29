# SPDX-FileCopyrightText: 2026 ash_a2a contributors
# SPDX-License-Identifier: MIT

defmodule AshA2A.Foundry.QuarantineContract do
  @moduledoc """
  Fail-closed quarantine contract for the `ash_a2a` foundry pipeline.

  Enforces:
  - Six-graph lattice isolation (`ash_graphlaw` admission reads from `:G_QUARANTINE`
    are refused with `0xE409`).
  - Full-string UUID URN handle validation (`\\A...\\z`) and symlink / `../` path
    traversal refusal (`0xE840`..`0xE844`).
  - `1 MiB` (`1_048_576` bytes) chunk ceiling and boolean-as-integer rejection (`0xE210`).
  - Public-ontology / non-HTTP instance URI allowlist (`urn:uuid:`, `urn:oid:`,
    `ni:///sha-512;`, `did:`) with `DCAT = false` (`0xE102`).
  - Decidability gate rejecting imperative callbacks, raw SQL strings, network
    calls, and unbounded loops (`0xE301`).
  - Total error classification mapping JSON-RPC protocol errors to `-32602` and
    domain refusals to `%{isError: true, code: "0xE..."}`.
  - Exact Wave 0..Wave 5 projection schedule (`pccf_v2_bytes: 768`,
    `ga_eligible: false`, `pushed: false`, `build_ceiling: 1` for Waves 2–3).
  """

  @six_graph_lattice [
    :G_TBOX,
    :G_CHARTER,
    :G_TELEMETRY,
    :G_DESIGN,
    :G_VERDICT,
    :G_QUARANTINE
  ]

  @max_chunk_bytes 1_048_576
  @pccf_v2_bytes 768

  @uuid_urn_regex ~r/\Aurn:uuid:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @refusal_code_regex ~r/\A0xE[0-9A-Fa-f]+\z/
  @sql_regex ~r/\b(SELECT\s+.+\s+FROM|INSERT\s+INTO|UPDATE\s+\w+\s+SET|DELETE\s+FROM|DROP\s+TABLE|ALTER\s+TABLE|CREATE\s+TABLE|TRUNCATE\s+TABLE)\b/i

  @allowed_uri_prefixes [
    "urn:uuid:",
    "urn:oid:",
    "ni:///sha-512;",
    "did:"
  ]

  @forbidden_decidability_tokens [
    "httpc",
    "gen_tcp",
    "gen_udp",
    ":ssl",
    "Finch",
    "HTTPoison",
    "Tesla",
    "Mint",
    "Req.",
    "System.cmd",
    "Port.open",
    ":os.cmd",
    "GenServer.call",
    "GenServer.cast",
    "Process.send",
    "Stream.repeatedly",
    "Stream.cycle",
    "while ",
    "while(",
    ":infinity"
  ]

  @forbidden_decidability_atoms [
    :httpc,
    :gen_tcp,
    :gen_udp,
    :ssl,
    :os,
    :infinity,
    :apply,
    :callback,
    :raw_sql,
    :sql,
    :while,
    :loop,
    :unbounded
  ]

  @type graph_id ::
          :G_TBOX
          | :G_CHARTER
          | :G_TELEMETRY
          | :G_DESIGN
          | :G_VERDICT
          | :G_QUARANTINE

  @type refusal_code ::
          :"0xE102"
          | :"0xE210"
          | :"0xE301"
          | :"0xE409"
          | :"0xE840"
          | :"0xE841"
          | :"0xE842"
          | :"0xE843"
          | :"0xE844"

  @doc """
  Returns the canonical six-graph lattice in deterministic order.
  """
  @spec six_graph_lattice() :: [graph_id()]
  def six_graph_lattice, do: @six_graph_lattice

  @doc """
  Enforces six-graph isolation.

  Refuses `ash_graphlaw` admission reads targeting `:G_QUARANTINE` (and any graph
  outside `six_graph_lattice/0`) with `{:error, :"0xE409"}`.
  """
  @spec check_graph_isolation(atom() | String.t(), graph_id() | term()) ::
          :ok | {:error, :"0xE409"}
  def check_graph_isolation(reader, graph) when graph in @six_graph_lattice do
    if ash_graphlaw_reader?(reader) and graph == :G_QUARANTINE do
      {:error, :"0xE409"}
    else
      :ok
    end
  end

  def check_graph_isolation(_reader, _graph), do: {:error, :"0xE409"}

  @doc """
  Validates a handle as a full-string UUID URN (`\\Aurn:uuid:...\\z`).
  """
  @spec validate_handle(term()) :: {:ok, String.t()} | {:error, :"0xE840"}
  def validate_handle(handle) when is_binary(handle) do
    if Regex.match?(@uuid_urn_regex, handle) do
      {:ok, handle}
    else
      {:error, :"0xE840"}
    end
  end

  def validate_handle(_handle), do: {:error, :"0xE840"}

  @doc """
  Validates a path against a root directory, refusing malformed paths (`0xE840`),
  `../` traversal (`0xE841`), root escapes (`0xE842`), symlinks (`0xE843`), and
  invalid roots (`0xE844`).
  """
  @spec validate_path(term(), term()) ::
          {:ok, String.t()}
          | {:error, :"0xE840" | :"0xE841" | :"0xE842" | :"0xE843" | :"0xE844"}
  def validate_path(root, path) when is_binary(root) and is_binary(path) do
    cond do
      root == "" or String.contains?(root, <<0>>) ->
        {:error, :"0xE844"}

      symlink_path?(root) ->
        {:error, :"0xE844"}

      path == "" or String.contains?(path, <<0>>) ->
        {:error, :"0xE840"}

      traversal_segment?(path) ->
        {:error, :"0xE841"}

      true ->
        expanded_root = Path.expand(root)
        expanded_target = Path.expand(path, expanded_root)

        cond do
          not inside_root?(expanded_target, expanded_root) ->
            {:error, :"0xE842"}

          symlink_within_root?(expanded_root, expanded_target) ->
            {:error, :"0xE843"}

          true ->
            {:ok, expanded_target}
        end
    end
  end

  def validate_path(root, _path) when not is_binary(root), do: {:error, :"0xE844"}
  def validate_path(_root, _path), do: {:error, :"0xE840"}

  @doc """
  Validates a binary payload chunk against the `1 MiB` (`1_048_576` bytes) ceiling
  and ensures `int_val` is an integer, explicitly rejecting booleans (`0xE210`).
  """
  @spec validate_chunk_and_int(term(), term()) ::
          {:ok, {binary(), integer()}} | {:error, :"0xE210"}
  def validate_chunk_and_int(chunk, int_val)
      when is_binary(chunk) and byte_size(chunk) <= @max_chunk_bytes and
             is_integer(int_val) and not is_boolean(int_val) do
    {:ok, {chunk, int_val}}
  end

  def validate_chunk_and_int(_chunk, _int_val), do: {:error, :"0xE210"}

  @doc """
  Validates an instance URI against the strict non-HTTP allowlist
  (`urn:uuid:`, `urn:oid:`, `ni:///sha-512;`, `did:`). Refuses `http://`,
  `https://`, and all other schemes with `{:error, :"0xE102"}`.
  """
  @spec validate_instance_uri(term()) :: {:ok, String.t()} | {:error, :"0xE102"}
  def validate_instance_uri(uri) when is_binary(uri) do
    trimmed = String.trim(uri)

    cond do
      trimmed == "" or trimmed != uri ->
        {:error, :"0xE102"}

      String.match?(uri, ~r/\s/) ->
        {:error, :"0xE102"}

      allowed_instance_uri?(uri) ->
        {:ok, uri}

      true ->
        {:error, :"0xE102"}
    end
  end

  def validate_instance_uri(_uri), do: {:error, :"0xE102"}

  @doc """
  Checks decidability of a rule, AST, map, or expression.

  Refuses imperative callbacks, raw SQL strings, network calls, and unbounded
  loops with `{:error, :"0xE301"}`.
  """
  @spec check_decidability(term()) :: :ok | {:error, :"0xE301"}
  def check_decidability(term) do
    if decidable?(term) do
      :ok
    else
      {:error, :"0xE301"}
    end
  end

  @doc """
  Classifies protocol and domain errors.

  - JSON-RPC protocol errors return `-32602`.
  - Domain refusals (`0xE...`) return `%{isError: true, code: "0xE..."}`.
  """
  @spec classify_error(term()) :: -32_602 | %{isError: true, code: String.t()}
  def classify_error({:error, reason}), do: classify_error(reason)
  def classify_error({:refused, %{code: code}}), do: classify_error(code)
  def classify_error(%{code: code}), do: classify_error(code)
  def classify_error({code, _detail}) when is_atom(code) or is_binary(code), do: classify_error(code)

  def classify_error(code) when is_atom(code) do
    str = Atom.to_string(code)

    if Regex.match?(@refusal_code_regex, str) do
      %{isError: true, code: str}
    else
      -32_602
    end
  end

  def classify_error(code) when is_binary(code) do
    if Regex.match?(@refusal_code_regex, code) do
      %{isError: true, code: code}
    else
      -32_602
    end
  end

  def classify_error(code) when is_integer(code) and code in 0xE000..0xEFFF do
    %{isError: true, code: "0x" <> Integer.to_string(code, 16)}
  end

  def classify_error(_other), do: -32_602

  @doc """
  Returns the exact Wave 0..Wave 5 projection schedule with `build_ceiling: 1`
  for Waves 2–3, `pccf_v2_bytes: 768`, `ga_eligible: false`, and `pushed: false`.
  """
  @spec projection_waves() :: %{
          pccf_v2_bytes: 768,
          ga_eligible: false,
          pushed: false,
          waves: [%{wave: 0..5, id: String.t(), build_ceiling: nil | 1}]
        }
  def projection_waves do
    %{
      pccf_v2_bytes: @pccf_v2_bytes,
      ga_eligible: false,
      pushed: false,
      waves: [
        %{wave: 0, id: "logic.quarantine.extract", build_ceiling: nil},
        %{wave: 1, id: "logic.gate.partition", build_ceiling: nil},
        %{wave: 2, id: "logic.graphlaw.seal", build_ceiling: 1},
        %{wave: 3, id: "logic.ggen.project_public", build_ceiling: 1},
        %{wave: 4, id: "logic.witness.verify", build_ceiling: nil},
        %{wave: 5, id: "logic.trunk.stage", build_ceiling: nil}
      ]
    }
  end

  # -- Private Helpers ---------------------------------------------------------

  defp ash_graphlaw_reader?(:ash_graphlaw), do: true
  defp ash_graphlaw_reader?("ash_graphlaw"), do: true
  defp ash_graphlaw_reader?(_other), do: false

  defp traversal_segment?(path) do
    normalized = String.replace(path, "\\", "/")
    downcased = String.downcase(normalized)

    String.contains?(downcased, "%2e%2e") or
      normalized
      |> String.split("/", trim: true)
      |> Enum.any?(&(&1 == ".."))
  end

  defp inside_root?(target, root) do
    target == root or String.starts_with?(target, root <> "/")
  end

  defp symlink_path?(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} -> true
      _other -> false
    end
  end

  defp symlink_within_root?(root, target) do
    rel = Path.relative_to(target, root)

    if rel == "." do
      false
    else
      rel
      |> Path.split()
      |> Enum.reduce_while(root, fn segment, acc ->
        next = Path.join(acc, segment)

        if symlink_path?(next) do
          {:halt, :symlink}
        else
          {:cont, next}
        end
      end)
      |> Kernel.==(:symlink)
    end
  end

  defp allowed_instance_uri?(uri) do
    Enum.any?(@allowed_uri_prefixes, fn prefix ->
      String.starts_with?(uri, prefix) and byte_size(uri) > byte_size(prefix)
    end)
  end

  defp decidable?(term) when is_function(term), do: false

  defp decidable?(term) when is_atom(term) do
    term not in @forbidden_decidability_atoms
  end

  defp decidable?(term) when is_binary(term) do
    not Regex.match?(@sql_regex, term) and
      not Enum.any?(@forbidden_decidability_tokens, &String.contains?(term, &1))
  end

  defp decidable?(term) when is_list(term) do
    Enum.all?(term, &decidable?/1)
  end

  defp decidable?(term) when is_tuple(term) do
    case term do
      {:fn, _, _} -> false
      {:&, _, _} -> false
      {:unbounded, true} -> false
      {:max_iterations, :infinity} -> false
      _other -> term |> Tuple.to_list() |> Enum.all?(&decidable?/1)
    end
  end

  defp decidable?(term) when is_map(term) do
    if Map.get(term, :unbounded) == true or Map.get(term, "unbounded") == true or
         Map.get(term, :max_iterations) == :infinity do
      false
    else
      Enum.all?(term, fn {k, v} -> decidable?(k) and decidable?(v) end)
    end
  end

  defp decidable?(_term), do: true
end
