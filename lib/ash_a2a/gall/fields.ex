# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Gall.Fields do
  @moduledoc """
  Shared field-level predicates for the GALL Semantic Work Fabric message
  shapes (`AshA2A.Gall.Message` and the `gall:*` typed structs).

  These are shape checks, deliberately minimal and dependency-free:

    * `iri?/1` -- the value is a binary carrying an IRI-style scheme prefix
      followed by a non-empty, non-whitespace body (`urn:...`, `https://...`, ...).
      It does NOT dereference or resolve the IRI; transport never does.
    * `hex40?/1` -- a 40-character hexadecimal string (a git object SHA-1).
    * `sha256_digest?/1` -- legacy `"sha256:<64-hex>"` digest check retained
      for existing callers.
    * `sha512_digest?/1` -- non-all-zero `"sha512:<128-hex>"` digest check.
    * `digest?/1` -- canonical SHA-512 digest check accepting valid `sha512:`
      or `ni:///sha-512;...` digests.
    * `non_empty_binary?/1` -- exactly that.
    * `fetch/3` -- atom-or-string key lookup, so constructors accept both
      Elixir-side atom-keyed maps and decoded JSON string-keyed maps.
  """

  @zero_sha512 "sha512:" <> String.duplicate("0", 128)
  @ni_sha512_prefix "ni:///sha-512;"
  @zero_raw_sha512 <<0::size(512)>>

  @doc """
  Looks `atom_key`/`string_key` up in a map that may use either key style.

      iex> AshA2A.Gall.Fields.fetch(%{"graphDigest" => "sha256:x"}, :graph_digest, "graphDigest")
      "sha256:x"
      iex> AshA2A.Gall.Fields.fetch(%{graph_digest: "sha256:y"}, :graph_digest, "graphDigest")
      "sha256:y"
      iex> AshA2A.Gall.Fields.fetch(%{}, :graph_digest, "graphDigest")
      nil
  """
  @spec fetch(map(), atom(), String.t()) :: term()
  def fetch(map, atom_key, string_key) when is_map(map) do
    case Map.fetch(map, atom_key) do
      {:ok, value} -> value
      :error -> Map.get(map, string_key)
    end
  end

  @doc """
  Key-presence lookup of `key` (atom) then `to_string(key)` in a map. A key that
  is present with a `nil`/`false` value is returned as `{:ok, value}`; it is never
  skipped in favour of the other key style (unlike `Map.get(m, k) || Map.get(m, s)`).
  """
  @spec fetch(term(), atom() | String.t()) :: {:ok, term()} | :error
  def fetch(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, _} = ok ->
        ok

      :error when is_atom(key) ->
        Map.fetch(map, Atom.to_string(key))

      :error ->
        :error
    end
  end

  def fetch(_other, _key), do: :error

  @doc """
  Like `fetch/2` but returns the value, or `nil` when neither key is present.

  Preserves deterministic explicit lookup: when the atom key is present with
  `nil` or `false`, that explicit value is returned (it masks any string key,
  and explicit `false` is never coerced to `nil`/missing).
  """
  @spec get(term(), atom() | String.t()) :: term()
  def get(map, key) do
    case fetch(map, key) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  @doc "True when the value is a binary with an IRI-style scheme prefix and non-whitespace body."
  @spec iri?(term()) :: boolean()
  def iri?(value) when is_binary(value) do
    Regex.match?(~r/\A[A-Za-z][A-Za-z0-9+.\-]*:\S+\z/, value)
  end

  def iri?(_other), do: false

  @doc "True when the value is exactly 40 hexadecimal characters."
  @spec hex40?(term()) :: boolean()
  def hex40?(value) when is_binary(value) do
    Regex.match?(~r/\A[0-9a-fA-F]{40}\z/, value)
  end

  def hex40?(_other), do: false

  @doc "True when the value is the typed `\"sha256:<64-lowercase-hex>\"` digest form."
  @spec sha256_digest?(term()) :: boolean()
  def sha256_digest?(value) when is_binary(value) do
    Regex.match?(~r/\Asha256:[0-9a-f]{64}\z/, value)
  end

  def sha256_digest?(_other), do: false

  @doc "True when the value is a non-all-zero `\"sha512:<128-lowercase-hex>\"` digest."
  @spec sha512_digest?(term()) :: boolean()
  def sha512_digest?(value) when is_binary(value) do
    Regex.match?(~r/\Asha512:[0-9a-f]{128}\z/, value) and value != @zero_sha512
  end

  def sha512_digest?(_other), do: false

  @doc "True when the value is a valid SHA-512 digest (`sha512:` or canonical `ni:///sha-512;...`)."
  @spec digest?(term()) :: boolean()
  def digest?(value) when is_binary(value) do
    sha512_digest?(value) or ni_sha512_digest?(value)
  end

  def digest?(_other), do: false

  defp ni_sha512_digest?(<<@ni_sha512_prefix::binary, b64::binary-size(86)>>) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{86}\z/, b64) do
      case Base.url_decode64(b64, padding: false) do
        {:ok, raw} when byte_size(raw) == 64 and raw != @zero_raw_sha512 ->
          Base.url_encode64(raw, padding: false) == b64

        _other ->
          false
      end
    else
      false
    end
  end

  defp ni_sha512_digest?(_other), do: false

  @doc "True when the value is a binary with at least one non-whitespace character."
  @spec non_empty_binary?(term()) :: boolean()
  def non_empty_binary?(value) when is_binary(value), do: String.trim(value) != ""

  def non_empty_binary?(_other), do: false
end
