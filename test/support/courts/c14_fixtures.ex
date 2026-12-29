# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.GraphLaw do
  @moduledoc false
  # Data and file helpers for court 14 (GraphLaw). Pure functions over real
  # files in a caller-supplied directory; no engine behaviour is simulated.

  @base_sha512 "sha512:792ad5b8d99dd3654fd0004fe06f6c05225ae4e92ae633a35f9e6f400f080ee89dcc27450ab6754c3c13bcd8788e0dbef29f50d4e0a0d98833d99071570700be"

  def base_sha512, do: @base_sha512

  def base_ttl do
    """
    @prefix ex: <http://example.org/> .
    ex:a ex:p ex:b .
    ex:b ex:p ex:c .
    """
  end

  def relabelled_reordered_ttl do
    """
    @prefix zz: <http://example.org/> .
    zz:b zz:p zz:c .
    zz:a zz:p zz:b .
    """
  end

  def different_ttl do
    """
    @prefix ex: <http://example.org/> .
    ex:a ex:p ex:b .
    ex:b ex:p ex:zzz .
    """
  end

  def shapes_ttl do
    """
    @prefix sh: <http://www.w3.org/ns/shacl#> .
    @prefix ex: <http://example.org/> .
    ex:Shape a sh:NodeShape ;
      sh:targetClass ex:Thing ;
      sh:property [ sh:path ex:name ; sh:minCount 1 ] .
    """
  end

  def conforming_ttl do
    """
    @prefix ex: <http://example.org/> .
    ex:t a ex:Thing ; ex:name "n" .
    """
  end

  def violating_ttl do
    """
    @prefix ex: <http://example.org/> .
    ex:t a ex:Thing .
    """
  end

  def denial_witness, do: "\n{ ?s ?p ?o } => false .\n"

  def event_ttl do
    """
    @prefix ex: <http://example.org/> .
    ex:ev a ex:Event .
    """
  end

  @doc "Writes `content` to `dir/name`, creating `dir`; returns the path."
  def write!(dir, name, content) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  def sha256_hex(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc "Same bytes with the last byte flipped: a real one-byte tamper."
  def flip_last_byte(bytes) when is_binary(bytes) and byte_size(bytes) > 0 do
    size = byte_size(bytes) - 1
    <<head::binary-size(^size), last>> = bytes
    <<head::binary, Bitwise.bxor(last, 0xFF)>>
  end

  @doc "A manifest map claiming exactly `bytes` for an artifact."
  def manifest_for(bytes) do
    %{
      "schema" => "ash_a2a.graphlaw.manifest/v1",
      "artifact" => %{
        "name" => "fixture.wasm",
        "bytes" => byte_size(bytes),
        "sha256" => sha256_hex(bytes),
        "sha512" => AshA2A.GraphLaw.Manifest.sha512_hex(bytes)
      }
    }
  end
end
