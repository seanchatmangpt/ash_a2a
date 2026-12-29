# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ArrowBlackboard do
  @moduledoc """
  Canonical 64-byte little-endian Arrow Blackboard header (`AOSL`) codec and
  A2A/MCP payload slab framer with zero external dependencies.

  ## Wire Layout (64 bytes, 64-byte aligned)

    * `[0..4)`   — `magic`: `"AOSL"` (`<<0x41, 0x4F, 0x53, 0x4C>>`)
    * `[4..8)`   — `flags`: `u32` LE (must equal `1`, `FLAG_ARROW_SLAB = 1 <<< 0`)
    * `[8..16)`  — `offset_bytes`: `u64` LE (must be a multiple of `64`)
    * `[16..24)` — `payload_len`: `u64` LE (must be `> 0`, and `offset_bytes + payload_len <= 2^64 - 1`)
    * `[24..32)` — `alignment_bytes`: `u64` LE (must equal `64`)
    * `[32..64)` — `reserved`: `[u8; 32]` (must be all `0x00`)

  Any violation of these invariants returns `{:error, 0xEB10}` (`60176`).

  ## Companion Frame Sizes & Standing Notes

    * `AoQ1` v4 header: `192` bytes (`3 * 64`)
    * `PccfV2` envelope: `768` bytes (`12 * 64`)
    * `AOD2` footer: `4800` bytes (`75 * 64`)
    * `wasm-strip` is density-only (never secrecy); `ga_eligible = false`, `PARTIAL_ALIVE`.
  """

  @magic "AOSL"
  @header_bytes 64
  @flag_arrow_slab 1
  @alignment_bytes 64
  @reserved_bits 256
  @u64_max 0xFFFF_FFFF_FFFF_FFFF
  @max_slab_offset_bytes 16 * 1024 * 1024
  @refusal_code 0xEB10

  @aoq1_v4_header_bytes 192
  @pccf_v2_bytes 768
  @aod2_footer_bytes 4800

  @type refusal_code :: 0xEB10

  @type t :: %__MODULE__{
          magic: <<_::32>>,
          flags: 1,
          offset_bytes: non_neg_integer(),
          payload_len: pos_integer(),
          alignment_bytes: 64
        }

  @enforce_keys [:offset_bytes, :payload_len]
  defstruct magic: @magic,
            flags: @flag_arrow_slab,
            offset_bytes: @header_bytes,
            payload_len: 1,
            alignment_bytes: @alignment_bytes

  @doc "Canonical 4-byte `AOSL` magic (`<<0x41, 0x4F, 0x53, 0x4C>>`)."
  @spec magic() :: <<_::32>>
  def magic, do: @magic

  @doc "Exact canonical `AOSL` header size in bytes (`64`)."
  @spec header_size() :: 64
  def header_size, do: @header_bytes

  @doc "Alias of `header_size/0` for parity with `AshPPlan.ArrowBlackboard`."
  @spec header_bytes() :: 64
  def header_bytes, do: @header_bytes

  @doc "Maximum `offset_bytes` allowed when allocating contiguous slabs in `frame_slab/2` (16 MiB)."
  @spec max_slab_offset_bytes() :: pos_integer()
  def max_slab_offset_bytes, do: @max_slab_offset_bytes

  @doc "Required blackboard alignment in bytes (`64`)."
  @spec alignment_bytes() :: 64
  def alignment_bytes, do: @alignment_bytes

  @doc "Canonical `FLAG_ARROW_SLAB` flag bit (`1 <<< 0`)."
  @spec flag_arrow_slab() :: 1
  def flag_arrow_slab, do: @flag_arrow_slab

  @doc "Canonical refusal code on any `AOSL` header or slab violation (`0xEB10` / `60176`)."
  @spec refusal_code() :: refusal_code()
  def refusal_code, do: @refusal_code

  @doc "Companion frame sizes in bytes (each a multiple of 64)."
  @spec companion_frame_sizes() :: %{
          aoq1_v4_header: 192,
          pccf_v2: 768,
          aod2_footer: 4800
        }
  def companion_frame_sizes do
    %{
      aoq1_v4_header: @aoq1_v4_header_bytes,
      pccf_v2: @pccf_v2_bytes,
      aod2_footer: @aod2_footer_bytes
    }
  end

  @doc "Standing and release-eligibility metadata for this adapter."
  @spec standing_metadata() :: %{
          ga_eligible: false,
          standing: :partial_alive,
          wasm_strip_role: :density_only
        }
  def standing_metadata do
    %{
      ga_eligible: false,
      standing: :partial_alive,
      wasm_strip_role: :density_only
    }
  end

  @doc "Returns `true` if `value` is a non-negative integer multiple of 64."
  @spec aligned_64?(term()) :: boolean()
  def aligned_64?(value) when is_integer(value) and value >= 0,
    do: rem(value, @alignment_bytes) == 0

  def aligned_64?(_), do: false

  @doc """
  Rounds a non-negative integer up to the nearest multiple of 64 within `u64` bounds.
  Returns `{:error, 0xEB10}` on invalid input or `u64` overflow.
  """
  @spec align_up_64(term()) :: {:ok, non_neg_integer()} | {:error, refusal_code()}
  def align_up_64(value) when is_integer(value) and value >= 0 do
    aligned =
      case rem(value, @alignment_bytes) do
        0 -> value
        remainder -> value + (@alignment_bytes - remainder)
      end

    if aligned <= @u64_max, do: {:ok, aligned}, else: {:error, @refusal_code}
  end

  def align_up_64(_), do: {:error, @refusal_code}

  @doc """
  Decodes and validates an exact 64-byte little-endian `AOSL` header using
  binary pattern matching. Returns `{:error, 0xEB10}` on any violation.
  """
  @spec decode_header(term()) :: {:ok, t()} | {:error, refusal_code()}
  def decode_header(
        <<@magic, @flag_arrow_slab::little-unsigned-32, offset_bytes::little-unsigned-64,
          payload_len::little-unsigned-64, @alignment_bytes::little-unsigned-64,
          0::size(@reserved_bits)>>
      )
      when rem(offset_bytes, @alignment_bytes) == 0 and payload_len > 0 and
             offset_bytes + payload_len <= @u64_max do
    {:ok,
     %__MODULE__{
       magic: @magic,
       flags: @flag_arrow_slab,
       offset_bytes: offset_bytes,
       payload_len: payload_len,
       alignment_bytes: @alignment_bytes
     }}
  end

  def decode_header(_), do: {:error, @refusal_code}

  @doc "Returns `true` if `term` is an exact, valid 64-byte `AOSL` header."
  @spec valid_header?(term()) :: boolean()
  def valid_header?(term), do: match?({:ok, _}, decode_header(term))

  @doc "Alias of `decode_header/1` for parity with `AshPPlan.ArrowBlackboard`."
  @spec decode(term()) :: {:ok, t()} | {:error, refusal_code()}
  def decode(term), do: decode_header(term)

  @doc "Alias of `encode_header/1` for parity with `AshPPlan.ArrowBlackboard`."
  @spec encode(t() | map()) :: {:ok, <<_::512>>} | {:error, refusal_code()}
  def encode(header), do: encode_header(header)

  @doc """
  Constructs and validates an `%AshA2A.ArrowBlackboard{}` struct from
  `offset_bytes` and `payload_len` (parity with `AshPPlan.ArrowBlackboard.new/2`).
  """
  @spec new(term(), term()) :: {:ok, t()} | {:error, refusal_code()}
  def new(offset_bytes, payload_len) do
    with {:ok, _header} <- encode_header(offset_bytes, payload_len) do
      {:ok,
       %__MODULE__{
         magic: @magic,
         flags: @flag_arrow_slab,
         offset_bytes: offset_bytes,
         payload_len: payload_len,
         alignment_bytes: @alignment_bytes
       }}
    end
  end

  @doc """
  Validates an `AOSL` header struct, field map, or 64-byte binary
  (parity with `AshPPlan.ArrowBlackboard.validate/1`).
  """
  @spec validate(term()) :: {:ok, t()} | {:error, refusal_code()}
  def validate(bin) when is_binary(bin), do: decode_header(bin)

  def validate(term) when is_map(term) do
    with {:ok, wire} <- encode_header(term) do
      decode_header(wire)
    end
  end

  def validate(_), do: {:error, @refusal_code}

  @doc """
  Encodes a canonical 64-byte little-endian `AOSL` header from an
  `%AshA2A.ArrowBlackboard{}` struct or field map.
  """
  @spec encode_header(t() | map()) :: {:ok, <<_::512>>} | {:error, refusal_code()}
  def encode_header(
        %__MODULE__{
          magic: @magic,
          flags: @flag_arrow_slab,
          offset_bytes: offset_bytes,
          payload_len: payload_len,
          alignment_bytes: @alignment_bytes
        } = header
      ) do
    if zero_reserved?(header) do
      encode_header(offset_bytes, payload_len)
    else
      {:error, @refusal_code}
    end
  end

  def encode_header(%{} = fields) when not is_struct(fields) do
    magic = Map.get(fields, :magic, @magic)
    flags = Map.get(fields, :flags, @flag_arrow_slab)
    alignment_bytes = Map.get(fields, :alignment_bytes, @alignment_bytes)
    reserved = Map.get(fields, :reserved, <<0::size(@reserved_bits)>>)
    offset_bytes = Map.get(fields, :offset_bytes)
    payload_len = Map.get(fields, :payload_len)

    if magic === @magic and flags === @flag_arrow_slab and alignment_bytes === @alignment_bytes and
         reserved === <<0::size(@reserved_bits)>> do
      encode_header(offset_bytes, payload_len)
    else
      {:error, @refusal_code}
    end
  end

  def encode_header(_), do: {:error, @refusal_code}

  @doc """
  Encodes a canonical 64-byte little-endian `AOSL` header from `offset_bytes`
  and `payload_len`. Returns `{:error, 0xEB10}` on any constraint violation.
  """
  @spec encode_header(term(), term()) :: {:ok, <<_::512>>} | {:error, refusal_code()}
  def encode_header(offset_bytes, payload_len)
      when is_integer(offset_bytes) and offset_bytes >= 0 and
             rem(offset_bytes, @alignment_bytes) == 0 and
             is_integer(payload_len) and payload_len > 0 and
             offset_bytes + payload_len <= @u64_max do
    {:ok,
     <<@magic, @flag_arrow_slab::little-unsigned-32, offset_bytes::little-unsigned-64,
       payload_len::little-unsigned-64, @alignment_bytes::little-unsigned-64,
       0::size(@reserved_bits)>>}
  end

  def encode_header(_, _), do: {:error, @refusal_code}

  @doc """
  Frames a non-empty A2A/MCP binary `payload` into a contiguous 64-byte aligned
  `AOSL` slab: 64-byte header + optional zero prefix padding to `offset_bytes` +
  `payload` + optional 64-byte tail alignment padding.

  Options:
    * `:offset_bytes` — payload start offset in bytes from slab start (default `64`;
      must be `>= 64`, `<= max_slab_offset_bytes/0`, and a multiple of `64`).
    * `:align_tail` — when `true`, zero-pads the tail to a 64-byte boundary
      (default `false`).
  """
  @spec frame_slab(term(), keyword()) :: {:ok, binary()} | {:error, refusal_code()}
  def frame_slab(payload, opts \\ [])

  def frame_slab(payload, opts)
      when is_binary(payload) and byte_size(payload) > 0 and is_list(opts) do
    if Keyword.keyword?(opts) do
      offset_bytes = Keyword.get(opts, :offset_bytes, @header_bytes)
      align_tail? = Keyword.get(opts, :align_tail, false)
      payload_len = byte_size(payload)

      with true <- is_boolean(align_tail?),
           true <-
             is_integer(offset_bytes) and offset_bytes >= @header_bytes and
               offset_bytes <= @max_slab_offset_bytes,
           {:ok, header} <- encode_header(offset_bytes, payload_len) do
        prefix_pad_len = offset_bytes - @header_bytes
        tail_pad_len = if align_tail?, do: tail_padding_len(offset_bytes + payload_len), else: 0

        if offset_bytes + payload_len + tail_pad_len <= @u64_max do
          {:ok,
           <<header::binary-size(@header_bytes), zero_bytes(prefix_pad_len)::binary,
             payload::binary, zero_bytes(tail_pad_len)::binary>>}
        else
          {:error, @refusal_code}
        end
      else
        false -> {:error, @refusal_code}
        {:error, @refusal_code} -> {:error, @refusal_code}
      end
    else
      {:error, @refusal_code}
    end
  end

  def frame_slab(_, _), do: {:error, @refusal_code}

  @doc """
  Unframes a contiguous `AOSL` slab binary, validating the 64-byte header,
  checking `offset_bytes >= 64` and `offset_bytes + payload_len <= byte_size(slab)`,
  and slicing `payload` via binary pattern matching.
  """
  @spec unframe_slab(term()) ::
          {:ok, %{header: t(), payload: binary(), trailing_bytes: non_neg_integer()}}
          | {:error, refusal_code()}
  def unframe_slab(<<header_bin::binary-size(@header_bytes), _rest::binary>> = slab) do
    with {:ok, %__MODULE__{offset_bytes: offset_bytes, payload_len: payload_len} = header} <-
           decode_header(header_bin),
         true <- offset_bytes >= @header_bytes,
         true <- offset_bytes + payload_len <= byte_size(slab) do
      <<_prefix::binary-size(^offset_bytes), payload::binary-size(^payload_len), tail::binary>> =
        slab

      {:ok, %{header: header, payload: payload, trailing_bytes: byte_size(tail)}}
    else
      false -> {:error, @refusal_code}
      {:error, @refusal_code} -> {:error, @refusal_code}
    end
  end

  def unframe_slab(_), do: {:error, @refusal_code}

  @doc """
  Validates a detached 64-byte `AOSL` `header_bin` and extracts the payload slice
  from a separate `data_slab` binary (allowing `offset_bytes == 0` relative to `data_slab`).
  """
  @spec extract_payload(term(), term()) :: {:ok, binary()} | {:error, refusal_code()}
  def extract_payload(header_bin, data_slab) when is_binary(data_slab) do
    with {:ok, %__MODULE__{offset_bytes: offset_bytes, payload_len: payload_len}} <-
           decode_header(header_bin),
         true <- offset_bytes + payload_len <= byte_size(data_slab) do
      <<_prefix::binary-size(^offset_bytes), payload::binary-size(^payload_len), _tail::binary>> =
        data_slab

      {:ok, payload}
    else
      false -> {:error, @refusal_code}
      {:error, @refusal_code} -> {:error, @refusal_code}
    end
  end

  def extract_payload(_, _), do: {:error, @refusal_code}

  defp zero_reserved?(map) when is_map(map) do
    case :maps.find(:reserved, map) do
      :error -> true
      {:ok, value} -> value === <<0::size(@reserved_bits)>>
    end
  end

  defp tail_padding_len(size) do
    case rem(size, @alignment_bytes) do
      0 -> 0
      remainder -> @alignment_bytes - remainder
    end
  end

  defp zero_bytes(0), do: <<>>
  defp zero_bytes(len) when is_integer(len) and len > 0, do: :binary.copy(<<0>>, len)
end
