# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ArrowBlackboardTest do
  @moduledoc """
  ExUnit court for `AshA2A.ArrowBlackboard` canonical 64-byte little-endian
  `AOSL` Arrow Blackboard header encoding, decoding, and `0xEB10` refusal law.

  Vectors are fixed hex literals pinned to `affidavit.arrow_blackboard.aosl.v1`
  (`valid_min`, `valid_4k`, and all 8 `0xEB10` negative cases) plus short/long
  buffer boundary checks and round-trip encode/decode verification.
  """

  use ExUnit.Case, async: true

  alias AshA2A.ArrowBlackboard

  @refusal_code 0xEB10
  @u64_max 0xFFFF_FFFF_FFFF_FFFF

  # Fixed canonical vectors from `affidavit.arrow_blackboard.aosl.v1`.
  @valid_min_hex "414f534c010000000000000000000000010000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"
  @valid_4k_hex "414f534c01000000c000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"

  @negative_vectors [
    {:bad_magic,
     "5858585801000000c000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:flags_zero,
     "414f534c00000000c000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:flags_extra_bit,
     "414f534c03000000c000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:unaligned_offset,
     "414f534c010000002000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:bad_alignment,
     "414f534c01000000c000000000000000001000000000000020000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:zero_payload,
     "414f534c01000000c000000000000000000000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:offset_len_overflow,
     "414f534c01000000c0ffffffffffffff400000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000000"},
    {:nonzero_reserved,
     "414f534c01000000c000000000000000001000000000000040000000000000000000000000000000000000000000000000000000000000000000000000000001"}
  ]

  defp decode_hex!(hex), do: Base.decode16!(hex, case: :lower)

  describe "canonical constants and standing metadata" do
    test "pins 64-byte AOSL constants, 0xEB10 refusal code, and companion frame sizes" do
      assert ArrowBlackboard.magic() == "AOSL"
      assert ArrowBlackboard.magic() == <<0x41, 0x4F, 0x53, 0x4C>>
      assert ArrowBlackboard.header_size() == 64
      assert ArrowBlackboard.alignment_bytes() == 64
      assert ArrowBlackboard.flag_arrow_slab() == 1
      assert ArrowBlackboard.refusal_code() == @refusal_code
      assert ArrowBlackboard.refusal_code() == 60_176

      assert ArrowBlackboard.companion_frame_sizes() == %{
               aoq1_v4_header: 192,
               pccf_v2: 768,
               aod2_footer: 4800
             }

      assert rem(192, 64) == 0
      assert rem(768, 64) == 0
      assert rem(4800, 64) == 0

      assert ArrowBlackboard.standing_metadata() == %{
               ga_eligible: false,
               standing: :partial_alive,
               wasm_strip_role: :density_only
             }
    end

    test "aligned_64?/1 and align_up_64/1 enforce 64-byte multiples and u64 bounds" do
      assert ArrowBlackboard.aligned_64?(0)
      assert ArrowBlackboard.aligned_64?(64)
      assert ArrowBlackboard.aligned_64?(192)
      refute ArrowBlackboard.aligned_64?(1)
      refute ArrowBlackboard.aligned_64?(32)
      refute ArrowBlackboard.aligned_64?(-64)
      refute ArrowBlackboard.aligned_64?("64")

      assert ArrowBlackboard.align_up_64(0) == {:ok, 0}
      assert ArrowBlackboard.align_up_64(1) == {:ok, 64}
      assert ArrowBlackboard.align_up_64(64) == {:ok, 64}
      assert ArrowBlackboard.align_up_64(65) == {:ok, 128}
      assert ArrowBlackboard.align_up_64(@u64_max) == {:error, @refusal_code}
      assert ArrowBlackboard.align_up_64(-1) == {:error, @refusal_code}
      assert ArrowBlackboard.align_up_64(:invalid) == {:error, @refusal_code}
    end
  end

  describe "valid_min and valid_4k vectors" do
    test "valid_min decodes cleanly from pinned 64-byte wire bytes" do
      raw = decode_hex!(@valid_min_hex)
      assert byte_size(raw) == 64
      assert ArrowBlackboard.valid_header?(raw)

      assert {:ok,
              %ArrowBlackboard{
                magic: "AOSL",
                flags: 1,
                offset_bytes: 0,
                payload_len: 1,
                alignment_bytes: 64
              }} = ArrowBlackboard.decode_header(raw)
    end

    test "valid_4k decodes cleanly from pinned 64-byte wire bytes" do
      raw = decode_hex!(@valid_4k_hex)
      assert byte_size(raw) == 64
      assert ArrowBlackboard.valid_header?(raw)

      assert {:ok,
              %ArrowBlackboard{
                magic: "AOSL",
                flags: 1,
                offset_bytes: 192,
                payload_len: 4096,
                alignment_bytes: 64
              }} = ArrowBlackboard.decode_header(raw)
    end

    test "admits exact u64_max boundary when offset_bytes + payload_len == 2^64 - 1" do
      offset = @u64_max - 63
      assert rem(offset, 64) == 0
      assert {:ok, raw} = ArrowBlackboard.encode_header(offset, 63)
      assert byte_size(raw) == 64

      assert {:ok, %ArrowBlackboard{offset_bytes: ^offset, payload_len: 63}} =
               ArrowBlackboard.decode_header(raw)
    end
  end

  describe "round-trip encode/decode" do
    test "encode_header/2 reproduces exact valid_min and valid_4k wire bytes and round-trips" do
      valid_min_raw = decode_hex!(@valid_min_hex)
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      assert {:ok, ^valid_min_raw} = ArrowBlackboard.encode_header(0, 1)
      assert {:ok, ^valid_4k_raw} = ArrowBlackboard.encode_header(192, 4096)

      for wire <- [valid_min_raw, valid_4k_raw] do
        assert {:ok, struct_val} = ArrowBlackboard.decode_header(wire)
        assert {:ok, ^wire} = ArrowBlackboard.encode_header(struct_val)
      end
    end

    test "encode_header/1 accepts both %ArrowBlackboard{} structs and valid field maps" do
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      assert {:ok, ^valid_4k_raw} =
               ArrowBlackboard.encode_header(%ArrowBlackboard{
                 offset_bytes: 192,
                 payload_len: 4096
               })

      assert {:ok, ^valid_4k_raw} =
               ArrowBlackboard.encode_header(%{
                 offset_bytes: 192,
                 payload_len: 4096
               })

      assert {:ok, ^valid_4k_raw} =
               ArrowBlackboard.encode_header(%{
                 magic: "AOSL",
                 flags: 1,
                 offset_bytes: 192,
                 payload_len: 4096,
                 alignment_bytes: 64,
                 reserved: <<0::256>>
               })
    end

    test "frame_slab/2, unframe_slab/1, and extract_payload/2 round-trip aligned slabs" do
      payload = :binary.copy(<<0xAB>>, 100)

      assert {:ok, slab} = ArrowBlackboard.frame_slab(payload, offset_bytes: 192, align_tail: true)
      assert rem(byte_size(slab), 64) == 0

      assert {:ok,
              %{
                header: %ArrowBlackboard{
                  magic: "AOSL",
                  flags: 1,
                  offset_bytes: 192,
                  payload_len: 100,
                  alignment_bytes: 64
                },
                payload: ^payload,
                trailing_bytes: 28
              }} = ArrowBlackboard.unframe_slab(slab)

      valid_min_raw = decode_hex!(@valid_min_hex)
      assert {:ok, <<0x7F>>} = ArrowBlackboard.extract_payload(valid_min_raw, <<0x7F, 0x00>>)
    end
  end

  describe "all 8 0xEB10 negative cases" do
    test "every negative vector refuses with {:error, 0xEB10} and valid_header?/1 == false" do
      assert length(@negative_vectors) == 8

      for {case_id, hex} <- @negative_vectors do
        raw = decode_hex!(hex)
        assert byte_size(raw) == 64, "#{case_id} fixture must be 64 bytes"

        assert ArrowBlackboard.decode_header(raw) == {:error, @refusal_code},
               "expected 0xEB10 refusal for #{case_id}"

        refute ArrowBlackboard.valid_header?(raw),
               "expected valid_header?/1 false for #{case_id}"
      end
    end

    test "any nonzero byte across the 32-byte reserved field [32..64) refuses with 0xEB10" do
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      for idx <- [32, 47, 63] do
        prefix = binary_part(valid_4k_raw, 0, idx)
        suffix = binary_part(valid_4k_raw, idx + 1, 64 - idx - 1)
        mutated = <<prefix::binary, 0x01, suffix::binary>>
        assert byte_size(mutated) == 64
        assert ArrowBlackboard.decode_header(mutated) == {:error, @refusal_code}
      end
    end

    test "encode_header refuses all negative field violations with {:error, 0xEB10}" do
      bad_maps = [
        %{magic: "XXXX", offset_bytes: 192, payload_len: 4096},
        %{flags: 0, offset_bytes: 192, payload_len: 4096},
        %{flags: 3, offset_bytes: 192, payload_len: 4096},
        %{offset_bytes: 32, payload_len: 4096},
        %{alignment_bytes: 32, offset_bytes: 192, payload_len: 4096},
        %{offset_bytes: 192, payload_len: 0},
        %{offset_bytes: @u64_max - 63, payload_len: 64},
        %{offset_bytes: 192, payload_len: 4096, reserved: <<0::248, 1>>}
      ]

      for bad_map <- bad_maps do
        assert ArrowBlackboard.encode_header(bad_map) == {:error, @refusal_code}
      end

      assert ArrowBlackboard.encode_header(32, 4096) == {:error, @refusal_code}
      assert ArrowBlackboard.encode_header(-64, 4096) == {:error, @refusal_code}
      assert ArrowBlackboard.encode_header(192, 0) == {:error, @refusal_code}
      assert ArrowBlackboard.encode_header(192, -1) == {:error, @refusal_code}
      assert ArrowBlackboard.encode_header(@u64_max - 63, 64) == {:error, @refusal_code}
      assert ArrowBlackboard.encode_header("192", 4096) == {:error, @refusal_code}
    end
  end

  describe "short, long, and malformed buffers" do
    test "short buffers (< 64 bytes) refuse with {:error, 0xEB10}" do
      valid_min_raw = decode_hex!(@valid_min_hex)

      short_buffers = [
        <<>>,
        <<0x41>>,
        "AOSL",
        binary_part(valid_min_raw, 0, 32),
        binary_part(valid_min_raw, 0, 63)
      ]

      for buf <- short_buffers do
        assert byte_size(buf) < 64
        assert ArrowBlackboard.decode_header(buf) == {:error, @refusal_code}
        refute ArrowBlackboard.valid_header?(buf)
      end
    end

    test "long buffers (> 64 bytes) refuse with {:error, 0xEB10}" do
      valid_min_raw = decode_hex!(@valid_min_hex)
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      long_buffers = [
        valid_min_raw <> <<0>>,
        valid_4k_raw <> <<0x01>>,
        valid_4k_raw <> :binary.copy(<<0>>, 64)
      ]

      for buf <- long_buffers do
        assert byte_size(buf) > 64
        assert ArrowBlackboard.decode_header(buf) == {:error, @refusal_code}
        refute ArrowBlackboard.valid_header?(buf)
      end
    end

    test "non-binary inputs refuse with {:error, 0xEB10} without raising" do
      for term <- [nil, 0, 64, :aosl, %{}, []] do
        assert ArrowBlackboard.decode_header(term) == {:error, @refusal_code}
        assert ArrowBlackboard.encode_header(term) == {:error, @refusal_code}
        refute ArrowBlackboard.valid_header?(term)
      end
    end

    test "unframe_slab/1 and extract_payload/2 refuse truncated or misaligned slabs with 0xEB10" do
      valid_min_raw = decode_hex!(@valid_min_hex)
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      # offset_bytes = 0 is invalid for a contiguous slab (must be >= 64)
      assert ArrowBlackboard.unframe_slab(valid_min_raw <> <<0xAA>>) == {:error, @refusal_code}
      # declared payload_len = 4096 exceeds actual slab bytes
      assert ArrowBlackboard.unframe_slab(valid_4k_raw <> :binary.copy(<<0>>, 200)) ==
               {:error, @refusal_code}

      # extract_payload/2 refuses truncated data slab or invalid header
      assert ArrowBlackboard.extract_payload(valid_min_raw, <<>>) == {:error, @refusal_code}
      assert ArrowBlackboard.extract_payload(<<0::512>>, <<1, 2, 3>>) == {:error, @refusal_code}
      assert ArrowBlackboard.frame_slab(<<>>, offset_bytes: 64) == {:error, @refusal_code}
      assert ArrowBlackboard.frame_slab(<<1>>, offset_bytes: 0) == {:error, @refusal_code}
      assert ArrowBlackboard.frame_slab(<<1>>, [:not_a_keyword]) == {:error, @refusal_code}
      assert ArrowBlackboard.frame_slab(<<1>>, align_tail: :yes) == {:error, @refusal_code}
    end

    test "frame_slab/2 bounds offset_bytes allocation and encode_header/1 checks tampered struct reserved bytes" do
      max_offset = ArrowBlackboard.max_slab_offset_bytes()
      assert max_offset > 64
      assert ArrowBlackboard.aligned_64?(max_offset)

      assert ArrowBlackboard.frame_slab(<<1>>, offset_bytes: max_offset + 64) ==
               {:error, @refusal_code}

      assert ArrowBlackboard.frame_slab(<<1>>, offset_bytes: @u64_max - 63) ==
               {:error, @refusal_code}

      tampered_struct = Map.put(%ArrowBlackboard{offset_bytes: 192, payload_len: 4096}, :reserved, <<0::248, 1>>)
      assert ArrowBlackboard.encode_header(tampered_struct) == {:error, @refusal_code}
    end

    test "AshPPlan parity aliases header_bytes/0, new/2, validate/1, encode/1, and decode/1" do
      valid_4k_raw = decode_hex!(@valid_4k_hex)

      assert ArrowBlackboard.header_bytes() == 64
      assert {:ok, struct_val} = ArrowBlackboard.new(192, 4096)
      assert {:ok, ^struct_val} = ArrowBlackboard.validate(struct_val)
      assert {:ok, ^struct_val} = ArrowBlackboard.validate(%{offset_bytes: 192, payload_len: 4096})
      assert {:ok, ^struct_val} = ArrowBlackboard.validate(valid_4k_raw)
      assert {:ok, ^valid_4k_raw} = ArrowBlackboard.encode(struct_val)
      assert {:ok, ^struct_val} = ArrowBlackboard.decode(valid_4k_raw)

      assert ArrowBlackboard.new(32, 4096) == {:error, @refusal_code}
      assert ArrowBlackboard.validate(%{payload_len: 1}) == {:error, @refusal_code}
      assert ArrowBlackboard.validate(:invalid) == {:error, @refusal_code}
    end
  end
end
