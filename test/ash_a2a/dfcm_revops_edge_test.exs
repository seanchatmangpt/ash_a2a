# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.DfCM.RevopsEdgeTest do
  use ExUnit.Case, async: false

  alias AshA2A.DfCM.RevopsEdge

  @default_bin "/Users/sac/dfcm-conformance-edge/target/release/dfcm-edge-mcp"

  describe "cli_path/1 and fail-closed binary/output handling" do
    test "defaults to the release dfcm-edge-mcp binary and respects env and option overrides" do
      prev_env = System.get_env("DFCM_EDGE_MCP_BIN")

      on_exit(fn ->
        case prev_env do
          nil -> System.delete_env("DFCM_EDGE_MCP_BIN")
          val -> System.put_env("DFCM_EDGE_MCP_BIN", val)
        end
      end)

      System.delete_env("DFCM_EDGE_MCP_BIN")
      assert RevopsEdge.cli_path() == @default_bin

      System.put_env("DFCM_EDGE_MCP_BIN", "/tmp/custom-dfcm-edge-mcp")
      assert RevopsEdge.cli_path() == "/tmp/custom-dfcm-edge-mcp"
      assert RevopsEdge.cli_path(cli_path: @default_bin) == @default_bin
    end

    test "fails closed with :dfcm_edge_not_built when cli_path is missing" do
      missing = "/nonexistent/path/to/dfcm-edge-mcp"

      assert {:error, %{code: :dfcm_edge_not_built, cli_path: ^missing}} =
               RevopsEdge.vito_triage(6999, cli_path: missing)

      assert {:error, %{code: :dfcm_edge_not_built, cli_path: ^missing}} =
               RevopsEdge.pii_check("Clean brief.", cli_path: missing)

      assert {:error, %{code: :dfcm_edge_not_built, cli_path: ^missing}} =
               RevopsEdge.mttw1(120, 45, cli_path: missing)
    end

    test "fails closed with :non_json_stdout and :nonzero_exit on non-conforming real executables" do
      assert {:error, %{code: :non_json_stdout}} =
               RevopsEdge.vito_triage(6999, cli_path: "/usr/bin/true")

      assert {:error, %{code: :nonzero_exit, exit_code: 1}} =
               RevopsEdge.vito_triage(6999, cli_path: "/usr/bin/false")
    end
  end

  describe "vito-triage positive control and Red Witnesses" do
    test "admits Sovereign_VITO (< 7000 bps)" do
      assert {:ok, %{"ok" => true, "class" => "Sovereign_VITO", "eta_bps" => 0}} =
               RevopsEdge.vito_triage(0)

      assert {:ok, %{"ok" => true, "class" => "Sovereign_VITO", "eta_bps" => 6999}} =
               RevopsEdge.vito_triage(6999)
    end

    test "refuses Transitional band (7000..9999 bps) with 0xE210" do
      assert {:error, %{code: :"0xE210", exit_code: 1}} = RevopsEdge.vito_triage(7000)
      assert {:error, %{code: :"0xE210", exit_code: 1}} = RevopsEdge.vito_triage(9999)
    end

    test "refuses Horizon_Trapped_VITO (>= 10_000 bps) with 0xE564" do
      assert {:error, %{code: :"0xE564", exit_code: 1}} = RevopsEdge.vito_triage(10_000)
      assert {:error, %{code: :"0xE564", exit_code: 1}} = RevopsEdge.vito_triage(15_000)
    end

    test "refuses invalid eta_bps before spawning with :invalid_args" do
      missing = "/nonexistent/path/to/dfcm-edge-mcp"

      for bad <- [-1, 6999.5, "6999", nil, :bad, 4_294_967_296] do
        assert {:error, %{code: :invalid_args}} =
                 RevopsEdge.vito_triage(bad, cli_path: missing)
      end
    end
  end

  describe "pii-check positive control and Red Witnesses" do
    test "admits clean RevOps-STE brief text" do
      assert {:ok, %{"ok" => true}} =
               RevopsEdge.pii_check("Sandbox preview ready. Estimate tagged with 6 of 7 checks.")
    end

    test "refuses bank routing, email, and SSN leaks with 0xE84B" do
      assert {:error, %{code: :"0xE84B", exit_code: 1}} =
               RevopsEdge.pii_check("Send funds to routing number 021000021.")

      assert {:error, %{code: :"0xE84B", exit_code: 1}} =
               RevopsEdge.pii_check("Reply to ops@example.com")

      assert {:error, %{code: :"0xE84B", exit_code: 1}} =
               RevopsEdge.pii_check("SSN 123-45-6789")
    end

    test "refuses empty, non-UTF-8, NUL-containing, or non-binary text before spawning with :invalid_args" do
      missing = "/nonexistent/path/to/dfcm-edge-mcp"

      for bad <- ["", nil, 123, <<0xFF, 0xFE>>, "bad" <> <<0>> <> "nul"] do
        assert {:error, %{code: :invalid_args}} =
                 RevopsEdge.pii_check(bad, cli_path: missing)
      end
    end
  end

  describe "mttw1 positive control and Red Witnesses" do
    test "computes tropical-max compression on valid non-negative integers" do
      assert {:ok, %{"ok" => true, "tropical_max" => 120, "naive_sum" => 165, "saved" => 45}} =
               RevopsEdge.mttw1(120, 45)

      assert {:ok, %{"ok" => true, "tropical_max" => 0, "naive_sum" => 0, "saved" => 0}} =
               RevopsEdge.mttw1(0, 0)

      assert {:ok,
              %{
                "ok" => true,
                "tropical_max" => 9_223_372_036_854_775_807,
                "naive_sum" => 9_223_372_036_854_775_807,
                "saved" => 0
              }} = RevopsEdge.mttw1(9_223_372_036_854_775_807, 0)
    end

    test "refuses i64::MAX overflow in dfcm-edge-mcp without wrapping negative" do
      assert {:error,
              %{
                code: :nonzero_exit,
                exit_code: 2,
                stderr: "mttw1 naive_sum exceeds i64::MAX"
              }} = RevopsEdge.mttw1(9_223_372_036_854_775_807, 1)

      assert {:error,
              %{
                code: :nonzero_exit,
                exit_code: 2,
                stderr: "mttw1 tropical_max exceeds i64::MAX"
              }} = RevopsEdge.mttw1(18_446_744_073_709_551_615, 0)
    end

    test "refuses negative or non-integer durations before spawning with :invalid_args" do
      missing = "/nonexistent/path/to/dfcm-edge-mcp"

      for {d_prin, d_cos} <- [
            {-1, 45},
            {120, -1},
            {120.0, 45},
            {120, 45.0},
            {"120", 45},
            {120, nil},
            {18_446_744_073_709_551_616, 1}
          ] do
        assert {:error, %{code: :invalid_args}} =
                 RevopsEdge.mttw1(d_prin, d_cos, cli_path: missing)
      end
    end
  end
end
