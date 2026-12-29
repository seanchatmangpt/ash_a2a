# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DfCM.RevopsEdge do
  @moduledoc """
  Fail-closed subprocess consumer for `dfcm-edge-mcp revops` (`vito-triage`,
  `pii-check`, and `mttw1`).

  Invokes the real `dfcm-edge-mcp` binary via `System.cmd/3`, validates all
  inputs before spawning, decodes stdout JSON via Elixir's built-in `JSON`
  module, and extracts Ring 0 refusal codes (`0xE210`, `0xE564`, `0xE84B`)
  on non-zero exits.
  """

  @default_cli_path "/Users/sac/dfcm-conformance-edge/target/release/dfcm-edge-mcp"
  @u32_max 4_294_967_295
  @u64_max 18_446_744_073_709_551_615
  @known_refusal_codes %{
    "0xE210" => :"0xE210",
    "0xE564" => :"0xE564",
    "0xE84B" => :"0xE84B"
  }

  @type refusal_code ::
          :dfcm_edge_not_built
          | :invalid_args
          | :"0xE210"
          | :"0xE564"
          | :"0xE84B"
          | :non_json_stdout
          | :nonzero_exit

  @type failure :: %{required(:code) => refusal_code(), optional(atom()) => term()}

  @doc """
  Resolves the `dfcm-edge-mcp` executable path in precedence order:
  `opts[:cli_path]`, `DFCM_EDGE_MCP_BIN` environment variable,
  `Application.get_env(:ash_a2a, :dfcm_edge_mcp_bin)`, or
  `#{@default_cli_path}`.
  """
  @spec cli_path(keyword()) :: String.t()
  def cli_path(opts \\ []) when is_list(opts) do
    case Keyword.fetch(opts, :cli_path) do
      {:ok, path} when is_binary(path) ->
        path

      _ ->
        env_path = System.get_env("DFCM_EDGE_MCP_BIN")

        if is_binary(env_path) and env_path != "" do
          env_path
        else
          case Application.get_env(:ash_a2a, :dfcm_edge_mcp_bin) do
            app_path when is_binary(app_path) and app_path != "" -> app_path
            _ -> @default_cli_path
          end
        end
    end
  end

  @doc """
  Runs `dfcm-edge-mcp revops vito-triage <eta_bps>`.

  Validates `eta_bps` (`0..4_294_967_295`) before spawning. Returns
  `{:ok, %{"ok" => true, "class" => "Sovereign_VITO", "eta_bps" => eta_bps}}`
  for `eta_bps < 7000`, `{:error, %{code: :"0xE210", ...}}` for `7000..9999`,
  and `{:error, %{code: :"0xE564", ...}}` for `>= 10000`.
  """
  @spec vito_triage(term(), keyword()) :: {:ok, map()} | {:error, failure()}
  def vito_triage(eta_bps, opts \\ []) do
    with :ok <- validate_opts(opts),
         :ok <- validate_u32(eta_bps, :eta_bps, :invalid_eta_bps) do
      invoke(["revops", "vito-triage", Integer.to_string(eta_bps)], opts)
    end
  end

  @doc """
  Runs `dfcm-edge-mcp revops pii-check <text>`.

  Validates `text` is a non-empty valid UTF-8 binary without NUL bytes before
  spawning. Returns `{:ok, %{"ok" => true}}` for clean text or
  `{:error, %{code: :"0xE84B", ...}}` on bank/PII detection.
  """
  @spec pii_check(term(), keyword()) :: {:ok, map()} | {:error, failure()}
  def pii_check(text, opts \\ []) do
    with :ok <- validate_opts(opts),
         :ok <- validate_text(text) do
      invoke(["revops", "pii-check", text], opts)
    end
  end

  @doc """
  Runs `dfcm-edge-mcp revops mttw1 <d_prin> <d_cos>`.

  Validates both durations are non-negative `u64` integers before spawning.
  Returns `{:ok, %{"ok" => true, "tropical_max" => ..., "naive_sum" => ..., "saved" => ...}}`.
  """
  @spec mttw1(term(), term(), keyword()) :: {:ok, map()} | {:error, failure()}
  def mttw1(d_prin, d_cos, opts \\ []) do
    with :ok <- validate_opts(opts),
         :ok <- validate_u64(d_prin, :d_prin, :invalid_d_prin),
         :ok <- validate_u64(d_cos, :d_cos, :invalid_d_cos) do
      invoke(["revops", "mttw1", Integer.to_string(d_prin), Integer.to_string(d_cos)], opts)
    end
  end

  defp validate_opts(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Keyword.fetch(opts, :cli_path) do
        {:ok, val} when not is_nil(val) and not is_binary(val) ->
          {:error, %{code: :invalid_args, reason: :invalid_cli_path}}

        _ ->
          :ok
      end
    else
      {:error, %{code: :invalid_args, reason: :invalid_opts}}
    end
  end

  defp validate_opts(_opts), do: {:error, %{code: :invalid_args, reason: :invalid_opts}}

  defp validate_u32(val, _field, _reason)
       when is_integer(val) and val >= 0 and val <= @u32_max,
       do: :ok

  defp validate_u32(val, field, reason) do
    {:error, %{code: :invalid_args, reason: reason, field: field, value: val}}
  end

  defp validate_u64(val, _field, _reason)
       when is_integer(val) and val >= 0 and val <= @u64_max,
       do: :ok

  defp validate_u64(val, field, reason) do
    {:error, %{code: :invalid_args, reason: reason, field: field, value: val}}
  end

  defp validate_text(text) when is_binary(text) do
    if byte_size(text) > 0 and String.valid?(text) and not String.contains?(text, <<0>>) do
      :ok
    else
      {:error, %{code: :invalid_args, reason: :invalid_text, field: :text}}
    end
  end

  defp validate_text(_text) do
    {:error, %{code: :invalid_args, reason: :invalid_text, field: :text}}
  end

  defp invoke(args, opts) do
    path = cli_path(opts)

    if path != "" and File.regular?(path) do
      exec_cmd(path, args)
    else
      {:error,
       %{
         code: :dfcm_edge_not_built,
         cli_path: path,
         message:
           "dfcm-edge-mcp binary not built at #{path}. " <>
             "Run: cd /Users/sac/dfcm-conformance-edge && cargo build --release"
       }}
    end
  end

  # `stderr_to_stdout: true` is required so Elixir's `System.cmd/3` captures
  # `dfcm-edge-mcp` stderr refusal lines (`0xE210`, `0xE564`, `0xE84B`);
  # `dfcm-edge-mcp revops` writes nothing to stderr on exit 0 and nothing to
  # stdout on non-zero exit.
  defp exec_cmd(path, args) do
    case System.cmd(path, args, stderr_to_stdout: true) do
      {stdout, 0} ->
        decode_success(stdout)

      {output, exit_code} ->
        classify_nonzero(output, exit_code)
    end
  rescue
    error in ErlangError ->
      {:error,
       %{
         code: :dfcm_edge_not_built,
         cli_path: path,
         message: "dfcm-edge-mcp could not be executed at #{path}: #{inspect(error.original)}"
       }}
  end

  defp decode_success(stdout) do
    case JSON.decode(stdout) do
      {:ok, %{"ok" => true} = decoded} ->
        {:ok, decoded}

      {:ok, decoded} ->
        {:error, %{code: :non_json_stdout, reason: :unexpected_payload, stdout: stdout, decoded: decoded}}

      {:error, reason} ->
        {:error, %{code: :non_json_stdout, reason: reason, stdout: stdout}}
    end
  end

  defp classify_nonzero(output, exit_code) do
    trimmed = String.trim(output)

    case extract_refusal_code(trimmed) do
      nil ->
        {:error, %{code: :nonzero_exit, exit_code: exit_code, stderr: trimmed}}

      code ->
        {:error, %{code: code, exit_code: exit_code, stderr: trimmed}}
    end
  end

  defp extract_refusal_code(output) do
    Enum.find_value(@known_refusal_codes, fn {token, code} ->
      if String.contains?(output, token), do: code
    end)
  end
end
