defmodule AshA2A.Cgap.BridgeTest do
  use ExUnit.Case, async: true

  alias AshA2A.Cgap.Bridge

  describe "pccf-verifier-wasm (736B envelope)" do
    test "exposes exact pinned PCCf wire constants" do
      c = Bridge.pccf_constants()
      assert c.pccf_len == 736
      assert c.pccf_header_len == 64
      assert c.pccf_bulletproof_len == 672
      assert c.pccf_header_len + c.pccf_bulletproof_len == c.pccf_len
      assert c.off_marking == 0
      assert c.off_aid == 8
      assert c.off_epoch_digest == 24
      assert c.off_epoch_gamma == 56
      assert c.off_bulletproof == 64
    end

    test "round-trips and verifies exact 736-byte envelope" do
      input = %{
        marking_le: 0x0102_0304_0506_0708,
        aid_slot: :binary.copy(<<0xAA>>, 16),
        epoch_anchor_digest: :binary.copy(<<0xBB>>, 32),
        epoch_gamma: :binary.copy(<<0xCC>>, 8),
        bulletproof: :binary.copy(<<0xDD>>, 672)
      }

      assert {:ok, frame} = Bridge.encode_pccf_envelope(input)
      assert byte_size(frame) == 736
      assert {:ok, view} = Bridge.verify_pccf_envelope(frame)
      assert view == input
    end

    test "refuses non-736-byte frames with PCCF-R01 BadLength" do
      assert {:error, {:pccf_r01_bad_length, 735, "PCCF-R01 BadLength got=735 want=736"}} =
               Bridge.verify_pccf_envelope(:binary.copy(<<0>>, 735))

      assert {:error, {:pccf_r01_bad_length, 737, "PCCF-R01 BadLength got=737 want=736"}} =
               Bridge.verify_pccf_envelope(:binary.copy(<<0>>, 737))
    end

    test "loads vendored pccf_verifier_wasm.wasm from :code.priv_dir(:ash_a2a)" do
      path = Bridge.pccf_wasm_path()
      assert String.ends_with?(path, "/priv/pccf_verifier_wasm.wasm")
      assert File.exists?(path)
      assert {:ok, pid} = Bridge.load_pccf_wasm()
      assert Process.alive?(pid)
      GenServer.stop(pid)
      assert {:ok, 736} = Bridge.pccf_wasm_len()
    end

    test "verifies 736B PCCf golden vector: sealed ALIVE vs [0u8; 736] REFUSED vs 1-bit flip REFUSED" do
      # Canonical 736B golden vector matching Rust pccf-verifier-wasm::envelope::courts::make_sealed_frame(42)
      unsealed =
        <<42::little-unsigned-integer-size(64), :binary.copy(<<0xA1>>, 16)::binary,
          :binary.copy(<<0>>, 40)::binary, :binary.copy(<<0xB3>>, 672)::binary>>

      assert {:ok, sealed} = Bridge.seal_pccf_wasm(unsealed)
      assert byte_size(sealed) == 736
      assert binary_part(sealed, 56, 8) == "PCCF0001"

      # 1. Valid sealed 736B golden vector -> ALIVE
      assert :ok == Bridge.verify_pccf_wasm(sealed)

      # 2. All-zero [0u8; 736] -> REFUSED (PCCF-R02 BadMagic)
      assert {:error, :refused} == Bridge.verify_pccf_wasm(:binary.copy(<<0>>, 736))

      # 3. 1-bit flip across header, digest, magic, and bulletproof -> REFUSED
      for idx <- [0, 7, 8, 24, 55, 56, 63, 64, 400, 735] do
        <<prefix::binary-size(^idx), byte, suffix::binary>> = sealed
        flipped = <<prefix::binary, Bitwise.bxor(byte, 0x01), suffix::binary>>

        assert {:error, :refused} == Bridge.verify_pccf_wasm(flipped),
               "expected REFUSED for 1-bit flip at byte #{idx}"
      end
    end
  end

  describe "cgap-p28 (80B license attestation)" do
    defp root_attestation do
      %{
        license_magic: "P28S",
        version: 1,
        attestation_flags: 1,
        safe_harbor_ceiling_cents: 5_000_000_000,
        origin_authority_digest: :binary.copy(<<0x11>>, 32),
        upstream_receipt: :binary.copy(<<0x00>>, 32)
      }
    end

    test "exposes exact pinned P28 constants" do
      c = Bridge.p28_constants()
      assert c.license_magic == "P28S"
      assert c.attestation_version == 1
      assert c.attestation_len == 80
      assert c.flag_root == 1
      assert c.flag_derivative == 2
      assert c.flag_transpiled == 4
      assert c.flag_lineage_mask == 0b111
      assert c.flag_reserved_mask == 0xFFF8
      assert c.safe_harbor_ceiling_max_cents == 5_000_000_000
      assert c.err_p28_spoliation == 0x5032_38FF
    end

    test "round-trips and validates root attestation and transpile transform" do
      root = root_attestation()
      assert {:ok, bin} = Bridge.encode_p28_attestation(root)
      assert byte_size(bin) == 80
      assert {:ok, ^root} = Bridge.verify_p28_intrinsic(bin)

      receipt = :binary.copy(<<0x22>>, 32)
      assert {:ok, child} = Bridge.transpile_p28_attestation(root, receipt)
      assert child.attestation_flags == 4
      assert child.upstream_receipt == receipt
      assert child.origin_authority_digest == root.origin_authority_digest
    end

    test "maps every spoliation violation to opaque ERR_P28_SPOLIATION" do
      root = root_attestation()
      err = {:error, {:p28_spoliation, 0x5032_38FF}}

      assert ^err = Bridge.verify_p28_intrinsic(:binary.copy(<<0>>, 79))
      assert ^err = Bridge.verify_p28_intrinsic(%{root | license_magic: "NOPE"})
      assert ^err = Bridge.verify_p28_intrinsic(%{root | version: 2})
      assert ^err = Bridge.verify_p28_intrinsic(%{root | attestation_flags: 0})
      assert ^err = Bridge.verify_p28_intrinsic(%{root | attestation_flags: 3})
      assert ^err = Bridge.verify_p28_intrinsic(%{root | attestation_flags: 1 + 8})

      assert ^err =
               Bridge.verify_p28_intrinsic(%{root | upstream_receipt: :binary.copy(<<1>>, 32)})

      assert ^err =
               Bridge.verify_p28_intrinsic(%{root | safe_harbor_ceiling_cents: 5_000_000_001})
    end
  end

  describe "cgap-receipt (forensic receipt header)" do
    defp valid_header do
      %{
        plane: "ash-a2a-cgap",
        git_sha: String.duplicate("a", 40),
        target_binary: "ash_a2a_bridge",
        build_profile: "release",
        cores: 8,
        alloc_signature: "allocs=0/1k",
        load_avg: {"1.25", "1.10", "0.95"},
        utc: "2026-11-26T10:38:00Z"
      }
    end

    test "renders and verifies release receipt header with stable field order" do
      header = valid_header()
      assert {:ok, rendered} = Bridge.render_receipt_header(header)
      assert String.starts_with?(rendered, "plane: ash-a2a-cgap\n")
      assert String.contains?(rendered, "alloc-signature: allocs=0/1k\n")
      assert {:ok, parsed} = Bridge.verify_receipt_header(rendered)
      assert parsed == header
    end

    test "fails closed on non-release profile and formats ledger line" do
      debug_header = %{valid_header() | build_profile: "debug"}

      assert {:error, {:disqualified_profile, "debug"}} =
               Bridge.render_receipt_header(debug_header)

      line = Bridge.receipt_ledger_line("non-release profile: debug_assertions=true")
      assert line == "LEDGER [DISQUALIFIED_PROFILE] non-release profile: debug_assertions=true"

      assert {:error, {:disqualified_profile, "DISQUALIFIED_PROFILE"}} =
               Bridge.verify_receipt_header(line)
    end
  end

  describe "cgap-mcp (JSON-RPC 2.0 & wire-shm echo contract)" do
    test "enforces MAX_LINE_BYTES cap with CRLF tolerance" do
      cap = Bridge.mcp_constants().max_line_bytes
      assert :ok == Bridge.validate_mcp_line(String.duplicate("a", cap) <> "\r\n")

      assert {:error, {-32600, "request line exceeds 1048576 bytes"}} =
               Bridge.validate_mcp_line(String.duplicate("a", cap + 1) <> "\n")
    end

    test "validates echo tool name, message presence, and MAX_PAYLOAD=4080" do
      assert {:ok, %{tool: "echo", message: "hello", payload_bytes: 5}} =
               Bridge.validate_mcp_tool_call("echo", %{"message" => "hello"})

      assert {:error, {-32602, "missing tool name"}} =
               Bridge.validate_mcp_tool_call("", %{})

      assert {:error, {-32601, "unknown tool: ping"}} =
               Bridge.validate_mcp_tool_call("ping", %{})

      assert {:error, {-32602, "echo requires arguments.message (string)"}} =
               Bridge.validate_mcp_tool_call("echo", %{})

      assert {:error, {-32602, "echo message is 4081 bytes; wire MAX_PAYLOAD is 4080"}} =
               Bridge.validate_mcp_tool_call("echo", %{"message" => String.duplicate("y", 4081)})
    end

    test "round-trips WIR0 wire-shm framing and rejects bad CRC or oversized payload" do
      c = Bridge.mcp_constants()
      assert c.wire_magic == "WIR0"
      assert c.wire_header_len == 16

      assert {:ok, frame} = Bridge.encode_wire_frame("hello", 7)
      assert byte_size(frame) == 16 + 5
      assert {:ok, %{frame_ordinal: 7, payload: "hello"}} = Bridge.decode_wire_frame(frame)

      <<head::binary-size(16), _::binary>> = frame
      assert {:error, :crc_mismatch} = Bridge.decode_wire_frame(head <> "hellX")

      assert {:error, :payload_too_large} =
               Bridge.encode_wire_frame(String.duplicate("z", 4081), 0)
    end
  end
end
