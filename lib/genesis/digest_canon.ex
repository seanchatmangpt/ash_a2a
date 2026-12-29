# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.DigestCanon do
  @moduledoc """
  BEAM<->sjira digest canonicalization (Genesis digest surface).

  The same SHA-512 digest travels in three textual forms across the estate:

  1. **hex form** — 128 lowercase hex characters (the BEAM pin idiom used by
     `AshA2A.Genesis.McpPin` and the `0xE840` law);
  2. **Base64url form** — 86 unpadded Base64url characters (the sjira wire
     idiom);
  3. **canonical `ni` form** — `"ni:///sha-512;"` followed by the 86-char
     unpadded Base64url body (RFC 6920 named-information URI, the sjira
     provenance idiom, e.g. `ontologies/ifr/extracted_facts.nq`).

  `decode/1` accepts any of the three forms and returns the raw 64-byte
  digest; `encode_canon/1` returns the canonical `ni` form from raw bytes.
  The canonicalization law is that the three forms of ONE digest are
  interchangeable: `encode_canon(raw(decoded(x)))` is the same canonical
  `ni` URI for every input form `x` of the same digest — a form change is
  never a digest change.

  Ill-formed input is a typed refusal, never an exception and never a silent
  pass: `{:error, {:malformed_digest, input}}` for decode, `{:error,
  {:digest_byte_size, input}}` for encode. Uppercase hex is refused (the
  canonical hex idiom is lowercase-only, matching `McpPin`); padded
  Base64url is refused (the canonical form is 86-char unpadded); a non-64
  byte input to `encode_canon/1` is refused.

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O. Directly court-testable.
  """

  @moduledoc since: "26.12.15"

  @ni_prefix "ni:///sha-512;"
  @b64_body_bytes 86
  @ni_form_bytes 14 + @b64_body_bytes

  @hex_format ~r/\A[0-9a-f]{128}\z/
  @b64url_format ~r/\A[A-Za-z0-9_-]{86}\z/
  @zero_raw <<0::size(512)>>

  @typedoc "A raw SHA-512 digest: exactly 64 bytes."
  @type raw_digest :: <<_::512>>

  @typedoc "128-character lowercase hex form (BEAM pin idiom)."
  @type hex_digest :: String.t()

  @typedoc "86-char unpadded Base64url form, with or without the ni:// prefix."
  @type b64url_digest :: String.t()

  @typedoc "Canonical RFC 6920 form: ni:///sha-512; + 86-char unpadded Base64url."
  @type ni_digest :: String.t()

  @typedoc "Typed refusal: unparseable textual digest form (offending value carried)."
  @type malformed_digest_refusal :: {:error, {:malformed_digest, term()}}

  @typedoc "Typed refusal: encode input is not exactly 64 raw bytes."
  @type digest_byte_size_refusal :: {:error, {:digest_byte_size, term()}}

  @doc """
  Decodes one textual digest form (hex, Base64url, or ni-prefixed Base64url)
  into the raw 64-byte digest.

  All three forms of the same digest decode to the same raw bytes; that
  equality is the canonicalization law this module pins.

      iex> {:ok, raw} = AshA2A.Genesis.DigestCanon.decode(
      ...>   "ni:///sha-512;" <> String.duplicate("AAAB", 21) <> "AA")
      iex> byte_size(raw)
      64

      iex> AshA2A.Genesis.DigestCanon.decode(String.duplicate("ab", 64)) ==
      ...> {:ok, :binary.copy(<<0xAB>>, 64)}
      true

      iex> {:error, {:malformed_digest, bad}} = AshA2A.Genesis.DigestCanon.decode("zz")
      iex> bad
      "zz"

  """
  @doc since: "26.12.15"
  @spec decode(term()) :: {:ok, raw_digest()} | malformed_digest_refusal()
  def decode(input) when is_binary(input) and byte_size(input) == 128 do
    if Regex.match?(@hex_format, input) do
      case Base.decode16(input, case: :lower) do
        {:ok, @zero_raw} -> {:error, {:malformed_digest, input}}
        {:ok, raw} -> {:ok, raw}
      end
    else
      {:error, {:malformed_digest, input}}
    end
  end

  def decode(input) when is_binary(input) and byte_size(input) == @b64_body_bytes do
    if Regex.match?(@b64url_format, input) do
      case Base.url_decode64(input, padding: false) do
        {:ok, @zero_raw} ->
          {:error, {:malformed_digest, input}}

        {:ok, raw} ->
          if Base.url_encode64(raw, padding: false) == input do
            {:ok, raw}
          else
            {:error, {:malformed_digest, input}}
          end

        :error ->
          {:error, {:malformed_digest, input}}
      end
    else
      {:error, {:malformed_digest, input}}
    end
  end

  def decode(input) when is_binary(input) and byte_size(input) == @ni_form_bytes do
    case input do
      <<@ni_prefix::binary, body::binary-size(@b64_body_bytes)>> ->
        case decode(body) do
          {:ok, raw} -> {:ok, raw}
          {:error, _reason} -> {:error, {:malformed_digest, input}}
        end

      _other ->
        {:error, {:malformed_digest, input}}
    end
  end

  def decode(other), do: {:error, {:malformed_digest, other}}

  @doc """
  Encodes raw 64-byte digest bytes into the canonical `ni:///sha-512;`
  86-char unpadded Base64url form.

      iex> {:ok, "ni:///sha-512;" <> body} =
      ...>   AshA2A.Genesis.DigestCanon.encode_canon(:binary.copy(<<0, 0, 1>>, 21) <> <<0>>)
      iex> String.length(body)
      86


  Returns `{:error, {:digest_byte_size, input}}` when the input is not
  exactly 64 bytes, or `{:error, {:malformed_digest, input}}` for the
  all-zero digest.
  """
  @doc since: "26.12.15"
  @spec encode_canon(term()) ::
          {:ok, ni_digest()} | digest_byte_size_refusal() | malformed_digest_refusal()
  def encode_canon(@zero_raw), do: {:error, {:malformed_digest, @zero_raw}}

  def encode_canon(raw) when is_binary(raw) and byte_size(raw) == 64 do
    {:ok, @ni_prefix <> Base.url_encode64(raw, padding: false)}
  end

  def encode_canon(other), do: {:error, {:digest_byte_size, other}}
end
