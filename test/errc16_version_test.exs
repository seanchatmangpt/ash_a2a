defmodule AshA2A.Errc16VersionTest do
  use ExUnit.Case, async: true

  alias AshA2A.Protocol.Version

  test "normalize strips patch, trims, defaults empty/nil, passes through junk trimmed" do
    assert Version.normalize("1.0.3") == "1.0"
    assert Version.normalize("  0.3  ") == "0.3"
    assert Version.normalize("   ") == "0.3"
    assert Version.normalize("") == "0.3"
    assert Version.normalize(nil) == "0.3"
    assert Version.normalize(" abc ") == "abc"
    # five-digit major exceeds \d{1,4}: returned unchanged
    assert Version.normalize("12345.1") == "12345.1"
  end

  test "parse_header handles nil, empty list, string and list head" do
    assert Version.parse_header(nil) == "0.3"
    assert Version.parse_header([]) == "0.3"
    assert Version.parse_header("1.1.2") == "1.1"
    assert Version.parse_header(["1.0", "1.1"]) == "1.0"
  end

  test "at_least? boundaries and unparseable input" do
    assert Version.at_least?("1.1", "1.1")
    refute Version.at_least?("1.0.9", "1.1")
    assert Version.at_least?("2.0", "1.1")
    refute Version.at_least?(nil, "1.0")
    refute Version.at_least?("garbage", "1.0")
    refute Version.at_least?("1.0", "garbage")
    refute Version.at_least?("1.0.1.1", "1.0")
    # numeric (not lexical) comparison
    assert Version.at_least?("1.10", "1.9")
  end

  test "validate returns the rejected value" do
    assert Version.validate("1.0", Version.supported_default()) == :ok
    assert Version.validate("9.9", Version.supported_default()) == {:error, "9.9"}
  end

  test "safe_echo accepts short tokens and masks hostile values" do
    assert Version.safe_echo("1.0") == "1.0"
    assert Version.safe_echo("1.0\r\nX-Evil: 1") == "invalid"
    assert Version.safe_echo("") == "invalid"
    assert Version.safe_echo(String.duplicate("a", 32)) == String.duplicate("a", 32)
    assert Version.safe_echo(String.duplicate("a", 33)) == "invalid"
  end

  test "from_conn: header wins over query, query used as fallback, default 0.3" do
    assert Version.from_conn(%{
             req_headers: [{"a2a-version", "1.1"}],
             query_string: "A2A-Version=1.0"
           }) ==
             "1.1"

    assert Version.from_conn(%{req_headers: [], query_string: "x=1&A2A-Version=1.0.4"}) == "1.0"
    assert Version.from_conn(%{req_headers: [], query_string: "x=1"}) == "0.3"
    assert Version.from_conn(%{req_headers: [], query_string: ""}) == "0.3"
    assert Version.from_conn(%{req_headers: [], query_string: "A2A-Version=1%2E1"}) == "1.1"
  end

  test "negotiated_version dispatches on conn-shaped maps vs header values" do
    assert Version.negotiated_version(%{req_headers: [], query_string: ""}) == "0.3"
    assert Version.negotiated_version(["1.0.2"]) == "1.0"
    assert Version.negotiated_version(nil) == "0.3"
  end

  test "put_negotiated / get_negotiated round trip, preserving other a2a private keys" do
    conn = %Plug.Conn{private: %{a2a: %{keep: :me}}}
    assert Version.get_negotiated(%Plug.Conn{}) == nil

    conn = Version.put_negotiated(conn, "1.1")
    assert Version.get_negotiated(conn) == "1.1"
    assert conn.private.a2a.keep == :me
  end
end
