defmodule AshA2A.Cgap.Bridge do
  @moduledoc """
  Verification bridge integrating `~/cgap` contracts into `AshA2A`:

  - `pccf-verifier-wasm`: 736-byte PCCf hot-path envelope (64 B LE header + 672 B Bulletproof)
  - `cgap-p28`: 80-byte P28 license attestation wire codec, transpile transform, and opaque spoliation check
  - `cgap-receipt`: forensic receipt header rendering, verification, and release-profile enforcement
  - `cgap-mcp`: MCP JSON-RPC 2.0 bounded-line and `echo` tool wire-shm payload contracts
  """

  import Bitwise

  # ---------------------------------------------------------------------------
  # pccf-verifier-wasm (crates/pccf-verifier-wasm/src/envelope.rs & lib.rs)
  # ---------------------------------------------------------------------------

  @pccf_wasm_filename "pccf_verifier_wasm.wasm"
  @pccf_len 736
  @pccf_header_len 64
  @pccf_bulletproof_len 672
  @pccf_off_marking 0
  @pccf_off_aid 8
  @pccf_off_epoch_digest 24
  @pccf_off_epoch_gamma 56
  @pccf_off_bulletproof 64
  @pccf_v2_len 768
  @pccf_v2_body_len 704
  @pccf_v2_digest_len 64
  @err_pccf_v2_conservation_mismatch 0xE607

  @doc """
  Returns the path to the vendored `pccf_verifier_wasm.wasm` binary inside
  `:code.priv_dir(:ash_a2a)`.
  """
  @spec pccf_wasm_path() :: String.t()
  def pccf_wasm_path do
    :ash_a2a
    |> :code.priv_dir()
    |> to_string()
    |> Path.join(@pccf_wasm_filename)
  end

  @doc """
  Loads the vendored `pccf_verifier_wasm.wasm` binary from `:code.priv_dir(:ash_a2a)`
  into a `Wasmex` instance and returns `{:ok, pid}` with the live instance.
  """
  @spec load_pccf_wasm() :: {:ok, pid()} | {:error, term()}
  def load_pccf_wasm do
    path = pccf_wasm_path()

    with {:ok, bytes} <- File.read(path) do
      Wasmex.start_link(%{bytes: bytes, imports: pccf_wasm_imports()})
    end
  end

  @doc """
  Queries the pinned PCCf envelope length (`736`) directly from the vendored
  `pccf_verifier_wasm.wasm` module loaded from `:code.priv_dir(:ash_a2a)`.
  """
  @spec pccf_wasm_len() :: {:ok, non_neg_integer()} | {:error, term()}
  def pccf_wasm_len do
    path = pccf_wasm_path()

    with {:ok, bytes} <- File.read(path),
         {:ok, store} <- Wasmex.Store.new(),
         {:ok, mod} <- Wasmex.Module.compile(store, bytes),
         export when is_binary(export) <-
           mod
           |> Wasmex.Module.exports()
           |> Map.keys()
           |> Enum.find(&String.starts_with?(&1, "pccfLen")),
         {:ok, pid} <- Wasmex.start_link(%{bytes: bytes, imports: pccf_wasm_imports()}) do
      try do
        case Wasmex.call_function(pid, export, []) do
          {:ok, [len]} -> {:ok, len}
          other -> {:error, other}
        end
      after
        GenServer.stop(pid)
      end
    else
      nil -> {:error, :pccf_len_export_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Seals a 736-byte PCCf envelope using the vendored `pccf_verifier_wasm.wasm`
  (`sealPccfEnvelope`), writing `PCCF0001` magic at bytes `56..64` and the
  canonical BLAKE3 digest (`pccf-envelope-v1`) at bytes `24..56`.
  """
  @spec seal_pccf_wasm(binary()) :: {:ok, binary()} | {:error, term()}
  def seal_pccf_wasm(bytes) when is_binary(bytes) do
    with {:ok, export} <- find_pccf_wasm_export("sealPccfEnvelope"),
         {:ok, pid} <- load_pccf_wasm() do
      try do
        with {:ok, memory} <- Wasmex.memory(pid),
             {:ok, store} <- Wasmex.store(pid),
             {:ok, [in_ptr]} <-
               Wasmex.call_function(pid, "__wbindgen_malloc", [byte_size(bytes), 1]),
             {:ok, [ret_ptr]} <- Wasmex.call_function(pid, "__wbindgen_malloc", [32, 4]),
             :ok <- Wasmex.Memory.write_binary(store, memory, in_ptr, bytes),
             {:ok, []} <- Wasmex.call_function(pid, export, [ret_ptr, in_ptr, byte_size(bytes)]) do
          <<out_ptr::little-32, out_len::little-32, _err_ref::little-32, is_err::little-32>> =
            Wasmex.Memory.read_binary(store, memory, ret_ptr, 16)

          if is_err == 0 do
            {:ok, Wasmex.Memory.read_binary(store, memory, out_ptr, out_len)}
          else
            {:error, :pccf_wasm_refused}
          end
        end
      after
        GenServer.stop(pid)
      end
    end
  end

  @doc """
  Verifies a 736-byte PCCf envelope using the vendored `pccf_verifier_wasm.wasm`
  (`verifyPccfEnvelope`), checking exact length (736), `PCCF0001` magic, and
  canonical BLAKE3 digest. Returns `:ok` (`ALIVE`) or `{:error, :refused}` (`REFUSED`).
  """
  @spec verify_pccf_wasm(binary()) :: :ok | {:error, :refused | term()}
  def verify_pccf_wasm(bytes) when is_binary(bytes) do
    with {:ok, export} <- find_pccf_wasm_export("verifyPccfEnvelope"),
         {:ok, pid} <- load_pccf_wasm() do
      try do
        with {:ok, memory} <- Wasmex.memory(pid),
             {:ok, store} <- Wasmex.store(pid),
             {:ok, [in_ptr]} <-
               Wasmex.call_function(pid, "__wbindgen_malloc", [byte_size(bytes), 1]),
             {:ok, [ret_ptr]} <- Wasmex.call_function(pid, "__wbindgen_malloc", [32, 4]),
             :ok <- Wasmex.Memory.write_binary(store, memory, in_ptr, bytes),
             {:ok, []} <- Wasmex.call_function(pid, export, [ret_ptr, in_ptr, byte_size(bytes)]) do
          <<_err_ref::little-32, is_err::little-32>> =
            Wasmex.Memory.read_binary(store, memory, ret_ptr, 8)

          if is_err == 0, do: :ok, else: {:error, :refused}
        end
      after
        GenServer.stop(pid)
      end
    end
  end

  defp find_pccf_wasm_export(prefix) do
    with {:ok, bytes} <- File.read(pccf_wasm_path()),
         {:ok, store} <- Wasmex.Store.new(),
         {:ok, mod} <- Wasmex.Module.compile(store, bytes),
         export when is_binary(export) <-
           mod
           |> Wasmex.Module.exports()
           |> Map.keys()
           |> Enum.find(&String.starts_with?(&1, prefix)) do
      {:ok, export}
    else
      nil -> {:error, {:pccf_export_not_found, prefix}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp pccf_wasm_imports do
    %{
      "__wbindgen_externref_xform__" => %{
        "__wbindgen_externref_statics_end" => {:fn, [], [:i32], fn _ctx -> 0 end},
        "__wbindgen_externref_table_grow" => {:fn, [:i32], [:i32], fn _ctx, _delta -> 0 end},
        "__wbindgen_externref_table_set_null" => {:fn, [:i32], [], fn _ctx, _idx -> nil end}
      },
      "__wbindgen_placeholder__" => %{
        "__wbindgen_describe" => {:fn, [:i32], [], fn _ctx, _val -> nil end},
        "__wbindgen_describe_generic_import" =>
          {:fn, [:i32, :i32], [:i32], fn _ctx, _a, _b -> 0 end}
      }
    }
  end

  # ---------------------------------------------------------------------------
  # cgap-p28 (crates/cgap-p28/src/attestation.rs & trap.rs)
  # ---------------------------------------------------------------------------

  @p28_license_magic "P28S"
  @p28_attestation_version 1
  @p28_attestation_len 80
  @p28_flag_root 1 <<< 0
  @p28_flag_derivative 1 <<< 1
  @p28_flag_transpiled 1 <<< 2
  @p28_flag_lineage_mask 0b0000_0111
  @p28_flag_reserved_mask 0xFFF8
  @p28_safe_harbor_ceiling_max_cents 5_000_000_000
  @err_p28_spoliation 0x5032_38FF
  @zero_32 <<0::256>>

  # ---------------------------------------------------------------------------
  # cgap-receipt (crates/cgap-receipt/src/lib.rs)
  # ---------------------------------------------------------------------------

  @disqualified_profile "DISQUALIFIED_PROFILE"

  # ---------------------------------------------------------------------------
  # cgap-mcp (crates/cgap-mcp/src/lib.rs & crates/wire-shm/src/lib.rs)
  # ---------------------------------------------------------------------------

  @mcp_protocol_version "2024-11-05"
  @mcp_server_name "cgap-mcpd"
  @mcp_tools ["echo"]
  @mcp_max_line_bytes 1 <<< 20
  @wire_magic "WIR0"
  @wire_header_len 16
  @wire_max_payload 4080
  @mcp_parse_error -32700
  @mcp_invalid_request -32600
  @mcp_method_not_found -32601
  @mcp_invalid_params -32602
  @mcp_internal_error -32603

  # ---------------------------------------------------------------------------
  # Wire constants accessors
  # ---------------------------------------------------------------------------

  @spec pccf_constants() :: map()
  def pccf_constants do
    %{
      pccf_len: @pccf_len,
      pccf_header_len: @pccf_header_len,
      pccf_bulletproof_len: @pccf_bulletproof_len,
      off_marking: @pccf_off_marking,
      off_aid: @pccf_off_aid,
      off_epoch_digest: @pccf_off_epoch_digest,
      off_epoch_gamma: @pccf_off_epoch_gamma,
      off_bulletproof: @pccf_off_bulletproof
    }
  end

  @spec p28_constants() :: map()
  def p28_constants do
    %{
      license_magic: @p28_license_magic,
      attestation_version: @p28_attestation_version,
      attestation_len: @p28_attestation_len,
      flag_root: @p28_flag_root,
      flag_derivative: @p28_flag_derivative,
      flag_transpiled: @p28_flag_transpiled,
      flag_lineage_mask: @p28_flag_lineage_mask,
      flag_reserved_mask: @p28_flag_reserved_mask,
      safe_harbor_ceiling_max_cents: @p28_safe_harbor_ceiling_max_cents,
      err_p28_spoliation: @err_p28_spoliation
    }
  end

  @spec mcp_constants() :: map()
  def mcp_constants do
    %{
      protocol_version: @mcp_protocol_version,
      server_name: @mcp_server_name,
      tools: @mcp_tools,
      max_line_bytes: @mcp_max_line_bytes,
      wire_magic: @wire_magic,
      wire_header_len: @wire_header_len,
      max_payload: @wire_max_payload,
      parse_error: @mcp_parse_error,
      invalid_request: @mcp_invalid_request,
      method_not_found: @mcp_method_not_found,
      invalid_params: @mcp_invalid_params,
      internal_error: @mcp_internal_error
    }
  end

  # ---------------------------------------------------------------------------
  # 1. pccf-verifier-wasm (736B envelope)
  # ---------------------------------------------------------------------------

  @pccf_magic "PCCF0001"

  @doc """
  Verifies a 736-byte PCCf hot-path envelope and returns its parsed `PccfView` map.

  Enforces the exact pinned layout:
  - `0..8`: `marking_le` (u64 little-endian)
  - `8..24`: `aid_slot` (16 bytes)
  - `24..56`: `epoch_anchor_digest` (32 bytes)
  - `56..64`: `epoch_gamma` (8 bytes, must equal `"PCCF0001"`)
  - `64..736`: `bulletproof` (672 bytes)

  Any length other than 736 fails closed with `PCCF-R01`, and any `epoch_gamma`
  other than `"PCCF0001"` fails closed with `:pccf_bad_magic`.
  """
  @deprecated "Retired 736-byte PCCf v1 envelope; use verify_pccf_v2_envelope/1 (768-byte SHA-512)"
  @spec verify_pccf_envelope(binary()) ::
          {:ok, map()}
          | {:error,
             {:pccf_r01_bad_length, non_neg_integer(), String.t()}
             | {:pccf_bad_magic, binary(), String.t()}}
  def verify_pccf_envelope(bytes) when is_binary(bytes) do
    case bytes do
      <<marking_le::little-unsigned-integer-size(64), aid_slot::binary-size(16),
        epoch_anchor_digest::binary-size(32), @pccf_magic::binary,
        bulletproof::binary-size(672)>> ->
        {:ok,
         %{
           marking_le: marking_le,
           aid_slot: aid_slot,
           epoch_anchor_digest: epoch_anchor_digest,
           epoch_gamma: @pccf_magic,
           bulletproof: bulletproof
         }}

      <<_marking_le::little-unsigned-integer-size(64), _aid_slot::binary-size(16),
        _epoch_anchor_digest::binary-size(32), epoch_gamma::binary-size(8),
        _bulletproof::binary-size(672)>> ->
        {:error, {:pccf_bad_magic, epoch_gamma, "PCCF bad magic want=#{@pccf_magic}"}}

      _ ->
        got = byte_size(bytes)
        {:error, {:pccf_r01_bad_length, got, "PCCF-R01 BadLength got=#{got} want=#{@pccf_len}"}}
    end
  end

  @doc """
  Verifies a 768-byte PCCf v2 envelope (`704 B body + 64 B SHA-512 tail`) using
  pure-OTP `:crypto.hash(:sha512, body)` and constant-time `:crypto.hash_equals/2`.

  Refuses any non-768-byte input with
  `{:error, {:refusal, 0xE607, :pccf_v2_length_mismatch}}` and any digest
  mismatch with `{:error, {:refusal, 0xE607, :pccf_v2_digest_mismatch}}`.
  """
  @spec verify_pccf_v2_envelope(binary()) ::
          {:ok, %{body: binary(), digest: binary(), byte_length: 768}}
          | {:error, {:refusal, 0xE607, :pccf_v2_length_mismatch | :pccf_v2_digest_mismatch}}
  def verify_pccf_v2_envelope(
        <<body::binary-size(@pccf_v2_body_len), digest::binary-size(@pccf_v2_digest_len)>>
      ) do
    expected = :crypto.hash(:sha512, body)

    if :crypto.hash_equals(expected, digest) do
      {:ok, %{body: body, digest: digest, byte_length: @pccf_v2_len}}
    else
      {:error, {:refusal, @err_pccf_v2_conservation_mismatch, :pccf_v2_digest_mismatch}}
    end
  end

  def verify_pccf_v2_envelope(_bytes) do
    {:error, {:refusal, @err_pccf_v2_conservation_mismatch, :pccf_v2_length_mismatch}}
  end

  @doc """
  Encodes a `PccfView` map into an exact 736-byte PCCf envelope binary.
  """
  @spec encode_pccf_envelope(map()) :: {:ok, binary()} | {:error, :invalid_pccf_fields}
  def encode_pccf_envelope(%{
        marking_le: marking_le,
        aid_slot: aid_slot,
        epoch_anchor_digest: epoch_anchor_digest,
        epoch_gamma: epoch_gamma,
        bulletproof: bulletproof
      })
      when is_integer(marking_le) and marking_le >= 0 and marking_le <= 0xFFFF_FFFF_FFFF_FFFF and
             is_binary(aid_slot) and byte_size(aid_slot) == 16 and
             is_binary(epoch_anchor_digest) and byte_size(epoch_anchor_digest) == 32 and
             is_binary(epoch_gamma) and byte_size(epoch_gamma) == 8 and
             is_binary(bulletproof) and byte_size(bulletproof) == @pccf_bulletproof_len do
    {:ok,
     <<marking_le::little-unsigned-integer-size(64), aid_slot::binary-size(16),
       epoch_anchor_digest::binary-size(32), epoch_gamma::binary-size(8),
       bulletproof::binary-size(672)>>}
  end

  def encode_pccf_envelope(_), do: {:error, :invalid_pccf_fields}

  # ---------------------------------------------------------------------------
  # 2. cgap-p28 (80B license attestation & opaque spoliation verification)
  # ---------------------------------------------------------------------------

  @doc """
  Parses an 80-byte little-endian `P28LicenseAttestation` record.
  Any length other than 80 maps to the opaque spoliation refusal.
  """
  @spec parse_p28_attestation(binary()) ::
          {:ok, map()} | {:error, {:p28_spoliation, non_neg_integer()}}
  def parse_p28_attestation(
        <<license_magic::binary-size(4), version::little-unsigned-integer-size(16),
          attestation_flags::little-unsigned-integer-size(16),
          safe_harbor_ceiling_cents::little-unsigned-integer-size(64),
          origin_authority_digest::binary-size(32), upstream_receipt::binary-size(32)>>
      ) do
    {:ok,
     %{
       license_magic: license_magic,
       version: version,
       attestation_flags: attestation_flags,
       safe_harbor_ceiling_cents: safe_harbor_ceiling_cents,
       origin_authority_digest: origin_authority_digest,
       upstream_receipt: upstream_receipt
     }}
  end

  def parse_p28_attestation(_), do: {:error, {:p28_spoliation, @err_p28_spoliation}}

  @doc """
  Serializes a `P28LicenseAttestation` map to its exact 80-byte little-endian wire form.
  """
  @spec encode_p28_attestation(map()) :: {:ok, binary()} | {:error, :invalid_p28_fields}
  def encode_p28_attestation(%{
        license_magic: license_magic,
        version: version,
        attestation_flags: attestation_flags,
        safe_harbor_ceiling_cents: safe_harbor_ceiling_cents,
        origin_authority_digest: origin_authority_digest,
        upstream_receipt: upstream_receipt
      })
      when is_binary(license_magic) and byte_size(license_magic) == 4 and
             is_integer(version) and version >= 0 and version <= 0xFFFF and
             is_integer(attestation_flags) and attestation_flags >= 0 and
             attestation_flags <= 0xFFFF and
             is_integer(safe_harbor_ceiling_cents) and safe_harbor_ceiling_cents >= 0 and
             safe_harbor_ceiling_cents <= 0xFFFF_FFFF_FFFF_FFFF and
             is_binary(origin_authority_digest) and byte_size(origin_authority_digest) == 32 and
             is_binary(upstream_receipt) and byte_size(upstream_receipt) == 32 do
    {:ok,
     <<license_magic::binary-size(4), version::little-unsigned-integer-size(16),
       attestation_flags::little-unsigned-integer-size(16),
       safe_harbor_ceiling_cents::little-unsigned-integer-size(64),
       origin_authority_digest::binary-size(32), upstream_receipt::binary-size(32)>>}
  end

  def encode_p28_attestation(_), do: {:error, :invalid_p28_fields}

  @doc """
  Runs `cgap-p28` §5 record-intrinsic validation (steps 2-5 and 8):
  - magic == `"P28S"`
  - version == 1
  - exactly one lineage bit set (`FLAG_ROOT`, `FLAG_DERIVATIVE`, or `FLAG_TRANSPILED`)
  - reserved flag bits (3..15) all zero
  - `FLAG_ROOT` iff `upstream_receipt` is all-zero
  - `safe_harbor_ceiling_cents <= 5_000_000_000`

  Accepts either an 80-byte binary or a parsed attestation map.
  Every failure maps to the single opaque non-fingerprinting `{:error, {:p28_spoliation, 0x503238FF}}`.
  """
  @spec verify_p28_intrinsic(binary() | map()) ::
          {:ok, map()} | {:error, {:p28_spoliation, non_neg_integer()}}
  def verify_p28_intrinsic(bytes) when is_binary(bytes) do
    with {:ok, rec} <- parse_p28_attestation(bytes) do
      verify_p28_intrinsic(rec)
    end
  end

  def verify_p28_intrinsic(
        %{
          license_magic: @p28_license_magic,
          version: @p28_attestation_version,
          attestation_flags: flags,
          safe_harbor_ceiling_cents: ceiling,
          origin_authority_digest: digest,
          upstream_receipt: receipt
        } = rec
      )
      when is_integer(flags) and is_integer(ceiling) and is_binary(digest) and
             byte_size(digest) == 32 and is_binary(receipt) and byte_size(receipt) == 32 do
    lineage = band(flags, @p28_flag_lineage_mask)
    reserved = band(flags, @p28_flag_reserved_mask)
    one_lineage_bit? = lineage in [@p28_flag_root, @p28_flag_derivative, @p28_flag_transpiled]
    is_root? = lineage == @p28_flag_root
    receipt_zero? = receipt == @zero_32

    if one_lineage_bit? and reserved == 0 and is_root? == receipt_zero? and
         ceiling >= 0 and ceiling <= @p28_safe_harbor_ceiling_max_cents do
      {:ok, rec}
    else
      {:error, {:p28_spoliation, @err_p28_spoliation}}
    end
  end

  def verify_p28_intrinsic(_), do: {:error, {:p28_spoliation, @err_p28_spoliation}}

  @doc """
  Applies the `cgap-p28` §4.2 transpile transform: preserves parent fields while
  replacing lineage bits with `FLAG_TRANSPILED` and setting `upstream_receipt`.
  """
  @spec transpile_p28_attestation(map(), binary()) ::
          {:ok, map()} | {:error, {:p28_spoliation, non_neg_integer()}}
  def transpile_p28_attestation(
        %{attestation_flags: flags} = parent,
        transpiler_output_receipt
      )
      when is_integer(flags) and is_binary(transpiler_output_receipt) and
             byte_size(transpiler_output_receipt) == 32 do
    new_flags = bor(band(flags, bnot(@p28_flag_lineage_mask)), @p28_flag_transpiled)

    child = %{
      parent
      | attestation_flags: new_flags,
        upstream_receipt: transpiler_output_receipt
    }

    verify_p28_intrinsic(child)
  end

  def transpile_p28_attestation(_, _), do: {:error, {:p28_spoliation, @err_p28_spoliation}}

  # ---------------------------------------------------------------------------
  # 3. cgap-receipt (forensic receipt header engine)
  # ---------------------------------------------------------------------------

  @doc """
  Renders a byte-faithful `cgap-receipt` header block in stable field order.
  Fails closed on non-release profiles (`DISQUALIFIED_PROFILE`) or invalid fields.
  """
  @spec render_receipt_header(map()) :: {:ok, String.t()} | {:error, term()}
  def render_receipt_header(
        %{
          plane: plane,
          git_sha: git_sha,
          target_binary: target_binary,
          build_profile: build_profile,
          cores: cores,
          load_avg: {l1, l5, l15},
          utc: utc
        } = header
      ) do
    alloc_sig = Map.get(header, :alloc_signature)

    cond do
      build_profile != "release" ->
        {:error, {:disqualified_profile, build_profile}}

      not valid_header_field?(plane) ->
        {:error, :invalid_plane}

      not valid_git_sha?(git_sha) ->
        {:error, :git_identity_missing}

      not valid_header_field?(target_binary) ->
        {:error, :invalid_target_binary}

      not (is_integer(cores) and cores >= 1) ->
        {:error, :cores_unavailable}

      not (is_nil(alloc_sig) or valid_header_field?(alloc_sig)) ->
        {:error, :invalid_alloc_signature}

      not (valid_load_axis?(l1) and valid_load_axis?(l5) and valid_load_axis?(l15)) ->
        {:error, :invalid_load_avg}

      not valid_utc?(utc) ->
        {:error, :invalid_utc}

      true ->
        base_lines = [
          "plane: #{plane}",
          "git-sha: #{git_sha}",
          "target-binary: #{target_binary}",
          "build-profile: #{build_profile}",
          "cores: #{cores}"
        ]

        alloc_lines =
          if is_nil(alloc_sig), do: [], else: ["alloc-signature: #{alloc_sig}"]

        tail_lines = [
          "load-avg: #{l1} #{l5} #{l15}",
          "utc: #{utc}"
        ]

        {:ok, Enum.join(base_lines ++ alloc_lines ++ tail_lines, "\n") <> "\n"}
    end
  end

  def render_receipt_header(_), do: {:error, :invalid_receipt_header}

  @doc """
  Verifies a rendered `cgap-receipt` header block, enforcing release profile,
  exact field order, 40-hex git SHA, positive cores, typed load-avg, and UTC format.
  """
  @spec verify_receipt_header(String.t()) :: {:ok, map()} | {:error, term()}
  def verify_receipt_header(text) when is_binary(text) do
    if String.contains?(text, @disqualified_profile) do
      {:error, {:disqualified_profile, @disqualified_profile}}
    else
      lines = String.split(text, "\n", trim: true)
      parse_receipt_lines(lines)
    end
  end

  def verify_receipt_header(_), do: {:error, :invalid_receipt_header}

  @doc """
  Formats the disqualified-profile ledger line (`LEDGER [DISQUALIFIED_PROFILE] ...`).
  """
  @spec receipt_ledger_line(String.t()) :: String.t()
  def receipt_ledger_line(reason) when is_binary(reason) do
    "LEDGER [#{@disqualified_profile}] #{reason}"
  end

  # ---------------------------------------------------------------------------
  # 4. cgap-mcp (JSON-RPC 2.0 bounded line & wire-shm echo tool contract)
  # ---------------------------------------------------------------------------

  @doc """
  Validates one newline-delimited MCP JSON-RPC line against `MAX_LINE_BYTES` (1 MiB).
  Trailing `\r\n` or `\n` does not count against the cap, matching `read_line_bounded`.
  """
  @spec validate_mcp_line(binary()) :: :ok | {:error, {integer(), String.t()}}
  def validate_mcp_line(line) when is_binary(line) do
    trimmed =
      line
      |> String.trim_trailing("\n")
      |> String.trim_trailing("\r")

    if byte_size(trimmed) > @mcp_max_line_bytes do
      {:error, {@mcp_invalid_request, "request line exceeds #{@mcp_max_line_bytes} bytes"}}
    else
      :ok
    end
  end

  @doc """
  Validates an MCP `tools/call` invocation against the `cgap-mcp` static registry
  (`echo`) and `wire-shm` `MAX_PAYLOAD` (4080 bytes) ceiling.
  """
  @spec validate_mcp_tool_call(String.t() | nil, map()) ::
          {:ok, %{tool: String.t(), message: String.t(), payload_bytes: non_neg_integer()}}
          | {:error, {integer(), String.t()}}
  def validate_mcp_tool_call(name, _arguments) when is_nil(name) or name == "" do
    {:error, {@mcp_invalid_params, "missing tool name"}}
  end

  def validate_mcp_tool_call(name, _arguments) when is_binary(name) and name != "echo" do
    {:error, {@mcp_method_not_found, "unknown tool: #{name}"}}
  end

  def validate_mcp_tool_call("echo", %{"message" => message}) when is_binary(message) do
    len = byte_size(message)

    if len > @wire_max_payload do
      {:error,
       {@mcp_invalid_params,
        "echo message is #{len} bytes; wire MAX_PAYLOAD is #{@wire_max_payload}"}}
    else
      {:ok, %{tool: "echo", message: message, payload_bytes: len}}
    end
  end

  def validate_mcp_tool_call("echo", _arguments) do
    {:error, {@mcp_invalid_params, "echo requires arguments.message (string)"}}
  end

  @doc """
  Encodes a payload into a `cgap-mcp::wire` / `wire-shm` `WIR0` frame:
  16-byte big-endian header (`"WIR0"`, IEEE CRC-32, payload_len, frame_ordinal) + payload.
  """
  @spec encode_wire_frame(binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, :payload_too_large | :invalid_wire_frame_args}
  def encode_wire_frame(payload, frame_ordinal \\ 0)

  def encode_wire_frame(payload, frame_ordinal)
      when is_binary(payload) and is_integer(frame_ordinal) and
             frame_ordinal >= 0 and frame_ordinal <= 0xFFFF_FFFF do
    len = byte_size(payload)

    if len > @wire_max_payload do
      {:error, :payload_too_large}
    else
      crc = :erlang.crc32(payload)

      {:ok,
       <<@wire_magic::binary, crc::big-unsigned-integer-size(32),
         len::big-unsigned-integer-size(32), frame_ordinal::big-unsigned-integer-size(32),
         payload::binary>>}
    end
  end

  def encode_wire_frame(_, _), do: {:error, :invalid_wire_frame_args}

  @doc """
  Decodes and CRC-verifies a `WIR0` wire-shm frame.
  """
  @spec decode_wire_frame(binary()) ::
          {:ok, %{frame_ordinal: non_neg_integer(), crc32: non_neg_integer(), payload: binary()}}
          | {:error,
             :bad_magic | :truncated_frame | :trailing_bytes | :payload_too_large | :crc_mismatch}
  def decode_wire_frame(
        <<@wire_magic::binary, crc::big-unsigned-integer-size(32),
          len::big-unsigned-integer-size(32), frame_ordinal::big-unsigned-integer-size(32),
          rest::binary>>
      ) do
    cond do
      len > @wire_max_payload ->
        {:error, :payload_too_large}

      byte_size(rest) < len ->
        {:error, :truncated_frame}

      byte_size(rest) > len ->
        {:error, :trailing_bytes}

      true ->
        <<payload::binary-size(^len)>> = rest

        if :erlang.crc32(payload) == crc do
          {:ok, %{frame_ordinal: frame_ordinal, crc32: crc, payload: payload}}
        else
          {:error, :crc_mismatch}
        end
    end
  end

  def decode_wire_frame(bytes) when is_binary(bytes) and byte_size(bytes) < @wire_header_len do
    {:error, :truncated_frame}
  end

  def decode_wire_frame(_), do: {:error, :bad_magic}

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp parse_receipt_lines([
         "plane: " <> plane,
         "git-sha: " <> git_sha,
         "target-binary: " <> target_binary,
         "build-profile: " <> build_profile,
         "cores: " <> cores_str | rest
       ]) do
    {alloc_sig, tail} =
      case rest do
        ["alloc-signature: " <> sig | t] -> {sig, t}
        t -> {nil, t}
      end

    case tail do
      ["load-avg: " <> load_str, "utc: " <> utc] ->
        with {cores, ""} <- Integer.parse(cores_str),
             [l1, l5, l15] <- String.split(load_str, " "),
             header = %{
               plane: plane,
               git_sha: git_sha,
               target_binary: target_binary,
               build_profile: build_profile,
               cores: cores,
               alloc_signature: alloc_sig,
               load_avg: {l1, l5, l15},
               utc: utc
             },
             {:ok, _rendered} <- render_receipt_header(header) do
          {:ok, header}
        else
          {:error, reason} ->
            {:error, reason}

          :error ->
            {:error, :malformed_receipt_header}

          {cores, remainder} when is_integer(cores) and is_binary(remainder) ->
            {:error, :malformed_receipt_header}

          load_parts when is_list(load_parts) ->
            {:error, :malformed_receipt_header}
        end

      _ ->
        {:error, :malformed_receipt_header}
    end
  end

  defp parse_receipt_lines(_), do: {:error, :malformed_receipt_header}

  defp valid_header_field?(val) when is_binary(val) and val != "" do
    not String.contains?(val, ["\r", "\n", <<0>>])
  end

  defp valid_header_field?(_), do: false

  defp valid_git_sha?(sha) when is_binary(sha) and byte_size(sha) == 40 do
    Regex.match?(~r/\A[0-9a-fA-F]{40}\z/, sha)
  end

  defp valid_git_sha?(_), do: false

  defp valid_load_axis?("UNKNOWN"), do: true

  defp valid_load_axis?(v) when is_binary(v) and v != "" do
    Regex.match?(~r/\A[0-9]+(\.[0-9]+)?\z/, v)
  end

  defp valid_load_axis?(_), do: false

  defp valid_utc?(utc) when is_binary(utc) do
    Regex.match?(~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/, utc)
  end

  defp valid_utc?(_), do: false
end
