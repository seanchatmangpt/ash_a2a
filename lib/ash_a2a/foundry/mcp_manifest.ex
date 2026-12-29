# SPDX-FileCopyrightText: 2026 ash_a2a contributors
# SPDX-License-Identifier: MIT

defmodule AshA2A.Foundry.McpManifest do
  @moduledoc """
  Stateless MCP `2026-07-28` manifest, request validator, and Multi Round-Trip
  Request (MRTR) evaluator for `chatman-quarantine-mcp`.

  All tool schemas conform to JSON Schema Draft 2020-12 and use lowercase
  128-hex SHA-512 commitments. MRTR evaluation is strictly fail-closed:
  unresolved `missing_facts` halt with `input_required` and never guess
  defaults.
  """

  @protocol_version "2026-07-28"
  @server_name "chatman-quarantine-mcp"
  @server_version "26.12.29"
  @schema_uri "https://json-schema.org/draft/2020-12/schema"
  @sha512_pattern "^[0-9a-f]{128}$"

  @pv_key "io.modelcontextprotocol/protocolVersion"
  @caps_key "io.modelcontextprotocol/clientCapabilities"
  @client_info_key "io.modelcontextprotocol/clientInfo"
  @server_info_key "io.modelcontextprotocol/serverInfo"

  @ambient_session_keys ["session_id", "session_state", "session", "ambient_session"]

  @type error_payload :: %{
          code: integer(),
          message: String.t(),
          data: map()
        }

  @type validated_request :: %{
          method: String.t(),
          id: String.t() | integer(),
          protocol_version: String.t(),
          client_info: map(),
          client_capabilities: map(),
          params: map()
        }

  @doc """
  Returns the MCP `2026-07-28` `discoverResult` payload for `chatman-quarantine-mcp`.
  """
  @spec discover_result() :: map()
  def discover_result do
    %{
      resultType: "complete",
      supportedVersions: [@protocol_version],
      capabilities: %{
        tools: %{listChanged: false},
        tasks: %{extension: "io.modelcontextprotocol/tasks"}
      },
      _meta: %{
        @server_info_key => %{
          name: @server_name,
          version: @server_version
        }
      },
      instructions:
        "Stateless MCP 2026-07-28 quarantine foundry. Every request must carry " <>
          "#{@pv_key}=#{@protocol_version}, client identity, and client capabilities " <>
          "inside params._meta without ambient session state."
    }
  end

  @doc """
  Returns the JSON Schema 2020-12 definitions for all 4 quarantine tools.
  """
  @spec tools() :: [map()]
  def tools do
    [
      scan_repo_tool(),
      extract_ast_tool(),
      run_upstream_tests_tool(),
      verify_witness_tool()
    ]
  end

  @doc """
  Validates an inbound stateless MCP `2026-07-28` JSON-RPC 2.0 request.

  Requires:
  - JSON-RPC 2.0 envelope (`"jsonrpc" => "2.0"`, non-empty binary `"method"`,
    binary or integer `"id"`, map `"params"`).
  - Non-`"initialize"` method and zero ambient session keys.
  - `_meta["io.modelcontextprotocol/protocolVersion"] == "2026-07-28"`.
  - `_meta["io.modelcontextprotocol/clientInfo"]` as a map with non-empty binary
    `"name"` and `"version"`.
  - `_meta["io.modelcontextprotocol/clientCapabilities"]` as a map.
  """
  @spec validate_stateless_request(term()) :: {:ok, validated_request()} | {:error, error_payload()}
  def validate_stateless_request(req) when not is_map(req) do
    {:error, rpc_error(-32600, "invalid JSON-RPC 2.0 request", %{})}
  end

  def validate_stateless_request(%{"jsonrpc" => "2.0", "method" => "initialize"}) do
    {:error, rpc_error(-32600, "0xE841: initialize forbidden in stateless MCP", %{})}
  end

  def validate_stateless_request(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = req)
      when is_binary(method) and method != "" and (is_binary(id) or is_integer(id)) do
    params = Map.get(req, "params")

    with :ok <- validate_params_map(params),
         :ok <- reject_ambient_session(params),
         {:ok, meta} <- extract_meta(params),
         :ok <- reject_ambient_session(meta),
         :ok <- validate_protocol_version(meta),
         {:ok, client_info} <- validate_client_info(meta),
         {:ok, client_caps} <- validate_client_capabilities(meta) do
      {:ok,
       %{
         method: method,
         id: id,
         protocol_version: @protocol_version,
         client_info: client_info,
         client_capabilities: client_caps,
         params: params
       }}
    end
  end

  def validate_stateless_request(%{"jsonrpc" => "2.0"}) do
    {:error, rpc_error(-32600, "invalid JSON-RPC 2.0 method or id", %{})}
  end

  def validate_stateless_request(_req) do
    {:error, rpc_error(-32600, "jsonrpc must be \"2.0\"", %{})}
  end

  @doc """
  Evaluates a Multi Round-Trip Request (MRTR) against supplied `inputResponses`.

  If `missing_facts` is non-empty and any required fact is unresolved by
  `input_responses`, halts with `%{resultType: "input_required", inputRequests: ...}`
  without guessing defaults. Only emits `%{resultType: "task", ...}` once all
  `inputRequests` are resolved.
  """
  @spec evaluate_mrtr(map(), map() | [map()]) :: map()
  def evaluate_mrtr(request, input_responses) when is_map(request) do
    missing_facts = fetch_field(request, :missing_facts, "missing_facts") || []
    responses = normalize_responses(input_responses)

    {resolved, unresolved} = partition_facts(missing_facts, responses)

    if unresolved != [] do
      %{
        resultType: "input_required",
        inputRequests: unresolved
      }
    else
      %{
        resultType: "task",
        status: "ready",
        resolvedInputs: resolved,
        task: build_task_payload(request, resolved)
      }
    end
  end

  # -- Tool Schemas (JSON Schema 2020-12) ------------------------------------

  defp scan_repo_tool do
    %{
      name: "logic.quarantine.scan_repo",
      title: "Quarantine Scan Repository",
      description:
        "Scan a repository inside the quarantine airlock to inventory source files and compute SHA-512 commitments without executing untrusted code.",
      inputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["repo_url"],
        "properties" => %{
          "repo_url" => %{"type" => "string", "format" => "uri", "minLength" => 1},
          "ref" => %{"type" => "string", "minLength" => 1},
          "include_patterns" => %{
            "type" => "array",
            "items" => %{"type" => "string", "minLength" => 1}
          },
          "exclude_patterns" => %{
            "type" => "array",
            "items" => %{"type" => "string", "minLength" => 1}
          },
          "max_bytes" => %{"type" => "integer", "minimum" => 1}
        }
      },
      outputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["repo_sha512", "files", "quarantine_seal"],
        "properties" => %{
          "repo_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "quarantine_seal" => %{"type" => "string", "pattern" => @sha512_pattern},
          "files" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["path", "size_bytes", "sha512"],
              "properties" => %{
                "path" => %{"type" => "string", "minLength" => 1},
                "size_bytes" => %{"type" => "integer", "minimum" => 0},
                "sha512" => %{"type" => "string", "pattern" => @sha512_pattern}
              }
            }
          }
        }
      },
      annotations: %{
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
      }
    }
  end

  defp extract_ast_tool do
    %{
      name: "logic.quarantine.extract_ast",
      title: "Quarantine Extract AST",
      description:
        "Extract a deterministic, side-effect-free AST projection from quarantined source files.",
      inputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["quarantine_seal", "paths"],
        "properties" => %{
          "quarantine_seal" => %{"type" => "string", "pattern" => @sha512_pattern},
          "paths" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{"type" => "string", "minLength" => 1}
          },
          "language" => %{
            "type" => "string",
            "enum" => ["elixir", "erlang", "rust", "lean4", "python"]
          }
        }
      },
      outputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["ast_sha512", "modules", "witness_digest"],
        "properties" => %{
          "ast_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "witness_digest" => %{"type" => "string", "pattern" => @sha512_pattern},
          "modules" => %{
            "type" => "array",
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["name", "path", "node_count"],
              "properties" => %{
                "name" => %{"type" => "string", "minLength" => 1},
                "path" => %{"type" => "string", "minLength" => 1},
                "node_count" => %{"type" => "integer", "minimum" => 0}
              }
            }
          }
        }
      },
      annotations: %{
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
      }
    }
  end

  defp run_upstream_tests_tool do
    %{
      name: "logic.quarantine.run_upstream_tests",
      title: "Quarantine Run Upstream Tests",
      description:
        "Execute upstream test suites inside an isolated, network-disabled quarantine sandbox and emit a deterministic test witness.",
      inputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["quarantine_seal", "command"],
        "properties" => %{
          "quarantine_seal" => %{"type" => "string", "pattern" => @sha512_pattern},
          "command" => %{
            "type" => "array",
            "minItems" => 1,
            "items" => %{"type" => "string", "minLength" => 1}
          },
          "timeout_ms" => %{"type" => "integer", "minimum" => 1000, "maximum" => 600_000},
          "env" => %{
            "type" => "object",
            "additionalProperties" => %{"type" => "string"}
          }
        }
      },
      outputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["exit_code", "passed", "stdout_sha512", "stderr_sha512", "witness_digest"],
        "properties" => %{
          "exit_code" => %{"type" => "integer"},
          "passed" => %{"type" => "boolean"},
          "stdout_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "stderr_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "witness_digest" => %{"type" => "string", "pattern" => @sha512_pattern}
        }
      },
      annotations: %{
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false
      }
    }
  end

  defp verify_witness_tool do
    %{
      name: "logic.quarantine.verify_witness",
      title: "Quarantine Verify Witness",
      description:
        "Verify a quarantine witness digest and receipt against expected SHA-512 commitments without trusting disk state.",
      inputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["witness_digest", "expected_sha512"],
        "properties" => %{
          "witness_digest" => %{"type" => "string", "pattern" => @sha512_pattern},
          "expected_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "receipt" => %{"type" => "object"}
        }
      },
      outputSchema: %{
        "$schema" => @schema_uri,
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["valid", "verified_sha512"],
        "properties" => %{
          "valid" => %{"type" => "boolean"},
          "verified_sha512" => %{"type" => "string", "pattern" => @sha512_pattern},
          "refusal_code" => %{"type" => "string"}
        }
      },
      annotations: %{
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
      }
    }
  end

  # -- Request Validation Helpers --------------------------------------------

  defp validate_params_map(params) when is_map(params), do: :ok

  defp validate_params_map(_other) do
    {:error, rpc_error(-32602, "params must be an object containing _meta", %{})}
  end

  defp extract_meta(%{"_meta" => meta}) when is_map(meta), do: {:ok, meta}

  defp extract_meta(_params) do
    {:error, rpc_error(-32602, "params._meta must be an object", %{})}
  end

  defp reject_ambient_session(map) when is_map(map) do
    found = Enum.find(@ambient_session_keys, &Map.has_key?(map, &1))

    if found do
      {:error,
       rpc_error(-32600, "0xE841: ambient session state forbidden in stateless MCP", %{
         "key" => found
       })}
    else
      :ok
    end
  end

  defp validate_protocol_version(%{@pv_key => @protocol_version}), do: :ok

  defp validate_protocol_version(%{@pv_key => version}) do
    {:error,
     rpc_error(-32022, "unsupported protocol version", %{
       "supported" => [@protocol_version],
       "requested" => version
     })}
  end

  defp validate_protocol_version(_meta) do
    {:error, rpc_error(-32602, "_meta missing #{@pv_key}", %{})}
  end

  defp validate_client_info(%{@client_info_key => %{"name" => name, "version" => version} = info})
       when is_binary(name) and name != "" and is_binary(version) and version != "" do
    {:ok, info}
  end

  defp validate_client_info(%{@client_info_key => _other}) do
    {:error,
     rpc_error(-32602, "_meta.#{@client_info_key} requires non-empty name and version", %{})}
  end

  defp validate_client_info(_meta) do
    {:error, rpc_error(-32602, "_meta missing #{@client_info_key}", %{})}
  end

  defp validate_client_capabilities(%{@caps_key => caps}) when is_map(caps), do: {:ok, caps}

  defp validate_client_capabilities(_meta) do
    {:error, rpc_error(-32602, "_meta needs #{@caps_key}", %{})}
  end

  defp rpc_error(code, message, data) do
    %{code: code, message: message, data: data}
  end

  # -- MRTR Helpers ----------------------------------------------------------

  defp normalize_responses(%{inputResponses: inner}) when is_map(inner) or is_list(inner) do
    normalize_responses(inner)
  end

  defp normalize_responses(%{"inputResponses" => inner}) when is_map(inner) or is_list(inner) do
    normalize_responses(inner)
  end

  defp normalize_responses(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_responses(list) when is_list(list) do
    Enum.reduce(list, %{}, fn
      %{"id" => id, "value" => val}, acc when is_binary(id) or is_atom(id) ->
        Map.put(acc, to_string(id), val)

      %{id: id, value: val}, acc when is_binary(id) or is_atom(id) ->
        Map.put(acc, to_string(id), val)

      _other, acc ->
        acc
    end)
  end

  defp normalize_responses(_other), do: %{}

  defp partition_facts(facts, responses) when is_list(facts) do
    {resolved, unresolved_rev} =
      Enum.reduce(facts, {%{}, []}, fn fact, {res_acc, unres_acc} ->
        req = normalize_fact(fact)
        id = req.id

        case Map.fetch(responses, id) do
          {:ok, val} when not is_nil(val) and val != "" ->
            {Map.put(res_acc, id, val), unres_acc}

          _ ->
            {res_acc, [req | unres_acc]}
        end
      end)

    {resolved, Enum.reverse(unresolved_rev)}
  end

  defp partition_facts(_other, _responses) do
    {%{}, [%{id: "missing_facts", prompt: "Provide valid missing_facts list", required: true, schema: %{"type" => "string"}}]}
  end

  defp normalize_fact(fact) when is_binary(fact) or is_atom(fact) do
    id = to_string(fact)

    %{
      id: id,
      prompt: "Provide required value for #{id}",
      required: true,
      schema: %{"type" => "string", "minLength" => 1}
    }
  end

  defp normalize_fact(fact) when is_map(fact) do
    id = to_string(fetch_field(fact, :id, "id") || fetch_field(fact, :name, "name") || "unknown_fact")
    prompt = fetch_field(fact, :prompt, "prompt") || "Provide required value for #{id}"
    schema = fetch_field(fact, :schema, "schema") || %{"type" => "string", "minLength" => 1}

    %{
      id: id,
      prompt: prompt,
      required: true,
      schema: schema
    }
  end

  defp build_task_payload(request, resolved) do
    %{
      id: fetch_field(request, :id, "id"),
      method: fetch_field(request, :method, "method"),
      params: fetch_field(request, :params, "params") || %{},
      inputs: resolved
    }
  end

  defp fetch_field(map, atom_key, string_key) do
    case Map.fetch(map, atom_key) do
      {:ok, val} -> val
      :error -> Map.get(map, string_key)
    end
  end
end
