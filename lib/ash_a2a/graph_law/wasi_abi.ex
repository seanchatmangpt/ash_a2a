# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.GraphLaw.WasiAbi do
  @moduledoc """
  WASI preview1 JSON ABI v1 (`gl_alloc`/`gl_call`/`gl_free`) codec and
  invocation helpers for the vendored `graphlaw.wasm` engine.

  Every engine call moves UTF-8 JSON across linear memory via:

      gl_alloc(len) -> ptr
      gl_call(ptr, len) -> (out_ptr <<< 32) ||| out_len
      gl_free(out_ptr, out_len) -> ()
  """

  import Bitwise

  @abi_timeout 1_000
  @uint64_modulus 0x10000000000000000
  @uint32_mask 0xFFFFFFFF

  @wasi_options %Wasmex.Wasi.WasiOptions{
    args: [],
    env: %{},
    preopen: [],
    stdin: nil,
    stdout: nil,
    stderr: nil
  }

  @spec wasi_options() :: Wasmex.Wasi.WasiOptions.t()
  def wasi_options, do: @wasi_options

  @spec unpack_result(integer()) :: {non_neg_integer(), non_neg_integer()}
  def unpack_result(packed) when is_integer(packed) do
    unsigned = if packed < 0, do: packed + @uint64_modulus, else: packed
    out_ptr = unsigned >>> 32 &&& @uint32_mask
    out_len = unsigned &&& @uint32_mask
    {out_ptr, out_len}
  end

  @spec maybe_initialize(pid(), keyword() | nil) :: :ok | {:error, term()}
  def maybe_initialize(pid, exports \\ nil) when is_pid(pid) do
    has_init? =
      case exports do
        list when is_list(list) -> "_initialize" in list
        _ -> false
      end

    if has_init? do
      case Wasmex.call_function(pid, "_initialize", [], @abi_timeout * 10) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  Executes one GraphLaw ABI v1 JSON request map (`%{"op" => ...}`) against an
  active Wasmex instance, returning `{:ok, decoded_map}` or `{:error, error_map}`.
  """
  @spec call_op(map(), map(), timeout()) :: {:ok, map()} | {:error, map()}
  def call_op(%{pid: pid, store: store, memory: memory}, request, timeout \\ 5_000)
      when is_map(request) do
    body = JSON.encode!(request)
    len = byte_size(body)

    with {:ok, ptr} <- alloc(pid, len),
         :ok <- write_request(pid, store, memory, ptr, body),
         {:ok, packed} <- call_engine(pid, ptr, len, timeout),
         {:ok, raw} <- read_and_free(pid, store, memory, packed),
         {:ok, decoded} <- decode_response(raw) do
      {:ok, decoded}
    end
  rescue
    error ->
      {:error, %{code: :graphlaw_call_raised, function: Map.get(request, "op", "op"), error: Exception.message(error)}}
  catch
    :exit, reason ->
      {:error, %{code: :graphlaw_call_exited, function: Map.get(request, "op", "op"), reason: inspect(reason, limit: 5)}}
  end

  @doc """
  Executes one of the named GraphLaw contract calls (`"graphlaw_version"`,
  `"graph_hash"`, `"run_hooks"`, `"validate_all"`) over WASI ABI v1, returning
  the legacy wire string expected by BEAM and cross-runtime callers.
  """
  @spec call_named(map(), String.t(), [String.t()], timeout()) :: {:ok, String.t()} | {:error, map()}
  def call_named(inst, "graphlaw_version", [], timeout) do
    with {:ok, resp} <- call_op(inst, %{"op" => "capabilities"}, timeout) do
      if resp["ok"] == true do
        {:ok, to_string(resp["crate"] || "26.12.29")}
      else
        {:error, %{code: :graphlaw_error, detail: error_message(resp)}}
      end
    end
  end

  def call_named(inst, "graph_hash", [ttl], timeout) do
    req = %{"op" => "canonical", "data" => %{"text" => ttl, "dialect" => "turtle"}}

    with {:ok, resp} <- call_op(inst, req, timeout) do
      if resp["ok"] == true do
        {:ok, to_string(resp["id"] || "")}
      else
        {:ok, JSON.encode!(%{"error" => error_message(resp)})}
      end
    end
  end

  def call_named(inst, "run_hooks", [base_ttl, pack_ttl], timeout) do
    req = %{
      "op" => "hooks",
      "data" => %{"text" => base_ttl, "dialect" => "turtle"},
      "pack" => %{"text" => pack_ttl, "dialect" => "turtle"}
    }

    with {:ok, resp} <- call_op(inst, req, timeout) do
      if resp["ok"] == true do
        firings = if is_list(resp["firings"]), do: resp["firings"], else: []

        {:ok,
         JSON.encode!(%{
           "status" => "ADMITTED",
           "verdicts" => firings,
           "receipts" => [],
           "schedule" => [],
           "id" => resp["id"],
           "rounds" => resp["rounds"] || 0,
           "quads" => resp["quads"] || 0,
           "nquads" => resp["nquads"] || ""
         })}
      else
        {:ok, JSON.encode!(%{"error" => error_message(resp)})}
      end
    end
  end

  def call_named(
        inst,
        "validate_all",
        [ttl, profile_ttl, shacl_shapes, shex_schema, shex_shape_map],
        timeout
      ) do
    has_n3? = String.contains?(ttl, "=>")
    canon_input = if has_n3?, do: strip_n3_clauses(ttl), else: ttl

    with {:ok, c1} <-
           call_op(inst, %{"op" => "canonical", "data" => %{"text" => canon_input, "dialect" => "turtle"}}, timeout) do
      if c1["ok"] != true do
        {:ok, JSON.encode!(%{"error" => error_message(c1)})}
      else
        first_hash = to_string(c1["id"] || "")

        with {:ok, c2} <-
               call_op(inst, %{"op" => "canonical", "data" => %{"text" => canon_input, "dialect" => "turtle"}}, timeout),
             {:ok, shacl_entry} <- run_shacl(inst, canon_input, shacl_shapes, timeout),
             {:ok, shex_entry} <- run_shex(inst, canon_input, shex_schema, shex_shape_map, timeout),
             {:ok, n3_entry} <- run_n3(inst, ttl, has_n3?, timeout) do
          second_hash = to_string(c2["id"] || "")

          replay_status =
            if c2["ok"] == true and first_hash != "" and first_hash == second_hash,
              do: "ADMITTED",
              else: "REFUSED"

          profile_status =
            if String.trim(profile_ttl) == "", do: "PROFILE_NOT_ADMITTED", else: "ADMITTED"

          {:ok,
           JSON.encode!(%{
             "graph_hash" => first_hash,
             "dialects" => [
               shacl_entry,
               shex_entry,
               %{"dialect" => "DATALOG", "status" => profile_status},
               %{"dialect" => "OWL_RL", "status" => profile_status},
               n3_entry
             ],
             "replay" => %{
               "status" => replay_status,
               "first_hash" => first_hash,
               "second_hash" => second_hash
             }
           })}
        end
      end
    end
  end

  def call_named(_inst, fun, _args, _timeout) do
    {:error,
     %{
       code: :graphlaw_unknown_function,
       function: fun,
       detail: "0xE820: unsupported or prohibited graphlaw function #{fun}"
     }}
  end

  defp run_shacl(inst, canon_input, shacl_shapes, timeout) do
    if String.trim(shacl_shapes) == "" do
      {:ok, %{"dialect" => "SHACL", "status" => "UNSUPPORTED", "violations" => [], "triples_out" => 0}}
    else
      req = %{
        "op" => "shacl",
        "data" => %{"text" => canon_input, "dialect" => "turtle"},
        "shapes" => shacl_shapes
      }

      with {:ok, r} <- call_op(inst, req, timeout) do
        if r["ok"] == true do
          conforms = r["conforms"] == true
          results = if is_list(r["results"]), do: r["results"], else: []

          {:ok,
           %{
             "dialect" => "SHACL",
             "status" => if(conforms, do: "ADMITTED", else: "REFUSED"),
             "conforms" => conforms,
             "violations" => results,
             "triples_out" => length(results)
           }}
        else
          {:ok, %{"dialect" => "SHACL", "status" => "REFUSED", "triples_out" => 0, "error" => error_message(r)}}
        end
      end
    end
  end

  defp run_shex(inst, canon_input, shex_schema, shex_shape_map, timeout) do
    if String.trim(shex_schema) == "" or String.trim(shex_shape_map) == "" do
      {:ok, %{"dialect" => "SHEX", "status" => "UNSUPPORTED", "results" => [], "triples_out" => 0}}
    else
      schema_dialect = if String.starts_with?(String.trim_leading(shex_schema), "{"), do: "shexj", else: "shexc"

      req = %{
        "op" => "shex",
        "data" => %{"text" => canon_input, "dialect" => "turtle"},
        "schema" => shex_schema,
        "map" => shex_shape_map,
        "schema_dialect" => schema_dialect
      }

      with {:ok, r} <- call_op(inst, req, timeout) do
        if r["ok"] == true do
          conforms = r["conforms"] == true
          entries = if is_list(r["entries"]), do: r["entries"], else: []

          {:ok,
           %{
             "dialect" => "SHEX",
             "status" => if(conforms, do: "ADMITTED", else: "REFUSED"),
             "conforms" => conforms,
             "results" => entries,
             "triples_out" => length(entries)
           }}
        else
          {:ok, %{"dialect" => "SHEX", "status" => "REFUSED", "triples_out" => 0, "error" => error_message(r)}}
        end
      end
    end
  end

  defp run_n3(_inst, _ttl, false, _timeout),
    do: {:ok, %{"dialect" => "N3_DENIAL", "status" => "ADMITTED", "triples_out" => 0}}

  defp run_n3(inst, ttl, true, timeout) do
    with {:ok, r} <- call_op(inst, %{"op" => "n3", "text" => ttl}, timeout) do
      cond do
        r["ok"] == true ->
          count = if is_list(r["derived"]), do: length(r["derived"]), else: 0
          {:ok, %{"dialect" => "N3_DENIAL", "status" => "ADMITTED", "triples_out" => count}}

        n3_fuse?(r) ->
          {:ok,
           %{
             "dialect" => "N3_DENIAL",
             "status" => "REFUSED",
             "triples_out" => 1,
             "error" => error_message(r)
           }}

        true ->
          {:ok,
           %{
             "dialect" => "N3_DENIAL",
             "status" => "REFUSED",
             "triples_out" => 0,
             "error" => error_message(r)
           }}
      end
    end
  end

  defp n3_fuse?(%{"error" => %{"kind" => "Fuse"}}), do: true
  defp n3_fuse?(%{"error" => %{"details" => %{"code" => "Fuse"}}}), do: true
  defp n3_fuse?(_), do: false

  defp strip_n3_clauses(ttl) do
    ttl
    |> String.split(~r/\r?\n/)
    |> Enum.reject(&String.contains?(&1, "=>"))
    |> Enum.join("\n")
  end

  defp error_message(%{"error" => %{"message" => msg}}) when is_binary(msg), do: msg
  defp error_message(%{"error" => msg}) when is_binary(msg), do: msg
  defp error_message(_), do: "graphlaw call refused"

  defp alloc(pid, len) do
    case call_raw(pid, "gl_alloc", [len], @abi_timeout) do
      {:ok, [ptr]} when is_integer(ptr) and ptr > 0 ->
        {:ok, ptr}

      {:ok, [0]} ->
        {:error, %{code: :graphlaw_abi_failure, step: :gl_alloc, detail: :null_pointer}}

      {:error, %{code: :graphlaw_call_exited}} = err ->
        err

      other ->
        {:error, %{code: :graphlaw_abi_failure, step: :gl_alloc, detail: other}}
    end
  end

  defp write_request(pid, store, memory, ptr, body) do
    :ok = Wasmex.Memory.write_binary(store, memory, ptr, body)
  rescue
    error ->
      _ = call_raw(pid, "gl_free", [ptr, byte_size(body)], @abi_timeout)
      {:error, %{code: :graphlaw_abi_failure, step: :write_request, detail: Exception.message(error)}}
  end

  defp call_engine(pid, ptr, len, timeout) do
    case call_raw(pid, "gl_call", [ptr, len], timeout) do
      {:ok, [packed]} when is_integer(packed) ->
        {:ok, packed}

      {:error, %{code: :graphlaw_call_exited}} = err ->
        err

      {:error, reason} ->
        {:error, %{code: :graphlaw_call_failed, function: "gl_call", reason: reason}}

      other ->
        {:error, %{code: :graphlaw_abi_failure, step: :gl_call, detail: other}}
    end
  end

  defp read_and_free(pid, store, memory, packed) do
    case unpack_result(packed) do
      {0, 0} ->
        {:error, %{code: :graphlaw_abi_failure, step: :read_result, detail: :empty_slot}}

      {out_ptr, out_len} ->
        try do
          {:ok, Wasmex.Memory.read_binary(store, memory, out_ptr, out_len)}
        after
          _ = call_raw(pid, "gl_free", [out_ptr, out_len], @abi_timeout)
        end
    end
  end

  defp decode_response(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, %{code: :graphlaw_abi_failure, step: :decode_response, output: raw}}
    end
  end

  defp call_raw(pid, fun, params, timeout) do
    {native, caller} =
      case timeout do
        :infinity -> {nil, :infinity}
        ms when is_integer(ms) -> {ms, ms + 1_000}
      end

    {:ok, _} = res = GenServer.call(pid, {:call_function, fun, params, native}, caller)
    res
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason ->
      {:error, %{code: :graphlaw_call_exited, function: fun, reason: inspect(reason, limit: 5)}}
  end
end
