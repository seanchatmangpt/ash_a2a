# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Errc25DlpFilterTest do
  @moduledoc """
  ERRC-25 court for `AshA2A.Security.DLPFilter` chunked inspection (4096-byte
  owned windows, 1024-byte overlap):

    * a 30-char high-entropy key straddling the 4096 boundary in a >= 8 KB
      payload is redacted without raising and no raw key survives;
    * a 6 KB single high-entropy run (longer than the overlap) is redacted
      without raising and no raw fragment survives;
    * positive control: the same key in a small single-window payload is
      redacted (proves the detector fires at all);
    * falsifier: a 6 KB low-entropy run is NOT redacted (proves redaction is
      entropy-driven, not unconditional).
  """

  use ExUnit.Case, async: true

  alias AshA2A.Security.DLPFilter

  @dlp_key String.duplicate("k", 32)
  @secret "Zq8Xv3Lm9Kp2Wj7Rt5Yb4Nh6Gd1FcX"
  @boundary 4096

  defp opts, do: [key: @dlp_key]

  # Payload of `size` bytes of spaces with `secret` placed so it straddles
  # the 4096 boundary (starts 15 bytes before it).
  defp straddling_payload(size) do
    start = @boundary - div(byte_size(@secret), 2)
    head = String.duplicate(" ", start)
    tail = String.duplicate(" ", size - start - byte_size(@secret))
    head <> @secret <> tail
  end

  defp high_entropy_run(len) do
    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    n = length(alphabet)

    body =
      for i <- 1..(len - 1)//1, into: "" do
        <<Enum.at(alphabet, rem(i * 7919 + div(i, n) * 13, n))>>
      end

    "A" <> body
  end

  test "payload geometry: secret straddles the 4096 boundary and payload >= 8 KB" do
    payload = straddling_payload(8192)
    {pos, len} = :binary.match(payload, @secret)
    assert byte_size(payload) >= 8192
    assert byte_size(@secret) == 30
    assert pos < @boundary and pos + len > @boundary
  end

  test "positive control: small payload key is redacted and restorable" do
    payload = "token " <> @secret <> " end"
    {redacted, findings} = DLPFilter.redact_string(payload, opts())

    refute redacted =~ @secret
    assert Enum.any?(findings, &(&1.type == :api_key))
    assert DLPFilter.restore_string(redacted, opts()) == payload
  end

  test "boundary-straddling key in 8 KB payload is redacted, no raw key, no raise" do
    payload = straddling_payload(8192)
    {redacted, findings} = DLPFilter.redact_string(payload, opts())

    refute redacted =~ @secret
    assert Enum.any?(findings, &(&1.type == :api_key))
    refute redacted == "[dlp_scan_failed]"
    assert DLPFilter.restore_string(redacted, opts()) == payload
  end

  test "boundary-straddling key in larger payload via redact/2 tree walk" do
    payload = straddling_payload(12_288)

    {%{"params" => %{"text" => out}}, findings} =
      DLPFilter.redact(%{"params" => %{"text" => payload}}, opts())

    refute out =~ @secret
    assert Enum.any?(findings, &(&1.type == :api_key))
    refute inspect(findings) =~ @secret
  end

  test "6 KB single high-entropy run is redacted, no raw fragment, no raise" do
    run = high_entropy_run(6000)
    assert byte_size(run) == 6000
    payload = "prefix " <> run <> " suffix"

    {redacted, findings} = DLPFilter.redact_string(payload, opts())

    refute redacted == "[dlp_scan_failed]"
    assert Enum.any?(findings, &(&1.type == :api_key))

    for from <- [0, 1500, 3000, 4090, 5000, 5960] do
      refute redacted =~ binary_part(run, from, 40)
    end

    assert DLPFilter.restore_string(redacted, opts()) == payload
  end

  test "falsifier: 6 KB low-entropy run is left intact" do
    run = String.duplicate("a", 6000)
    payload = "prefix " <> run <> " suffix"

    {redacted, findings} = DLPFilter.redact_string(payload, opts())

    assert redacted == payload
    assert findings == []
  end
end
