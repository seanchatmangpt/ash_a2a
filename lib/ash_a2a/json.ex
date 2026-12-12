# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Json do
  @moduledoc """
  JSON helpers: `safe/1` lowers arbitrary terms to JSON-encodable data
  (identity structs to their `:value`, other structs and opaque terms to
  `inspect/1` strings) so data can always be persisted; `canonical/1` encodes
  with recursively sorted object keys for content addressing.
  """

  @spec safe(term()) :: term()
  def safe(term) when is_binary(term) do
    if String.valid?(term), do: term, else: tagged(term)
  end

  def safe(%AshA2A.Blob{} = blob) do
    %{
      "$bin" => Base.encode64(blob.bytes),
      "sha256" => AshA2A.Blob.digest(blob),
      "media_type" => safe_text(blob.media_type),
      "name" => safe_text(blob.name)
    }
  end

  def safe(term) when is_number(term) or is_boolean(term) or is_nil(term), do: term
  def safe(term) when is_atom(term), do: Atom.to_string(term)
  def safe(%AshA2A.Identity{value: value}), do: safe(value)
  def safe(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def safe(term) when is_struct(term), do: inspect(term, limit: 50, printable_limit: 1024)
  def safe(term) when is_map(term), do: Map.new(term, fn {k, v} -> {key(k), safe(v)} end)
  def safe(term) when is_list(term), do: Enum.map(term, &safe/1)
  def safe(term) when is_tuple(term), do: term |> Tuple.to_list() |> safe()
  def safe(term), do: inspect(term)

  # Blob name/media_type: a non-UTF-8 value goes through the tagged-binary form
  # so the later JSON encode can never raise on it.
  defp safe_text(nil), do: nil
  defp safe_text(text) when is_binary(text), do: safe(text)
  defp safe_text(other), do: safe(other)

  defp tagged(bin) do
    %{"$bin" => Base.encode64(bin), "sha256" => :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)}
  end

  @doc """
  Inverse of the `%{"$bin" => base64, "sha256" => hex}` tag emitted by `safe/1`
  (recursive over maps and lists). A tag whose digest does not match raises
  `ArgumentError`. A tag without `"sha256"` returns `{:error, :missing_digest}`
  (unverified bytes are never returned) unless called with `verify: false`.
  A tag whose `"$bin"` is not valid base64 returns `{:error, :invalid_base64}`.
  A tag that carries `"media_type"` or `"name"` (a blob) decodes to an
  `%AshA2A.Blob{}`; a bare tag decodes to the binary.

      iex> AshA2A.Json.decode_tagged(AshA2A.Json.safe(<<255, 0>>))
      <<255, 0>>

      iex> AshA2A.Json.decode_tagged(%{"$bin" => Base.encode64("x")})
      {:error, :missing_digest}

      iex> AshA2A.Json.decode_tagged(%{"$bin" => Base.encode64("x")}, verify: false)
      "x"

      iex> blob = AshA2A.Blob.new!("abc", "text/plain", name: "a.txt")
      iex> AshA2A.Json.decode_tagged(AshA2A.Json.safe(blob)) == blob
      true
  """
  @spec decode_tagged(term(), keyword()) ::
          term() | {:error, :missing_digest | :invalid_base64}
  def decode_tagged(term, opts \\ []) do
    verify? = Keyword.get(opts, :verify, true) != false

    try do
      do_decode(term, verify?)
    catch
      {:json_tag_error, reason} -> {:error, reason}
    end
  end

  defp do_decode(%{"$bin" => b64} = m, verify?) when is_binary(b64) do
    bin =
      case Base.decode64(b64) do
        {:ok, decoded} -> decoded
        :error -> throw({:json_tag_error, :invalid_base64})
      end

    case m do
      %{"sha256" => hex} ->
        if :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower) == hex,
          do: finish_tag(bin, m, verify?),
          else: raise(ArgumentError, "sha256 mismatch in $bin tag")

      _ when verify? ->
        throw({:json_tag_error, :missing_digest})

      _ ->
        finish_tag(bin, m, verify?)
    end
  end

  defp do_decode(map, verify?) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {k, do_decode(v, verify?)} end)

  defp do_decode(list, verify?) when is_list(list), do: Enum.map(list, &do_decode(&1, verify?))
  defp do_decode(other, _verify?), do: other

  # A tag with media_type/name is a Blob: round-trip them (themselves possibly
  # tagged when not valid UTF-8).
  defp finish_tag(bin, m, verify?) do
    if Map.has_key?(m, "media_type") or Map.has_key?(m, "name") do
      media_type = do_decode(m["media_type"], verify?)
      name = do_decode(m["name"], verify?)

      %AshA2A.Blob{
        bytes: bin,
        media_type: if(is_binary(media_type), do: media_type, else: "application/octet-stream"),
        name: if(is_binary(name), do: name, else: nil)
      }
    else
      bin
    end
  end

  @spec canonical(term()) :: String.t()
  def canonical(term), do: term |> safe() |> encode_sorted() |> IO.iodata_to_binary()

  defp key(k) when is_binary(k), do: k
  defp key(k) when is_atom(k), do: Atom.to_string(k)
  defp key(k), do: inspect(k)

  # JSON objects with recursively sorted keys (objects stay objects).
  defp encode_sorted(map) when is_map(map) do
    pairs =
      map
      |> Enum.sort_by(fn {k, _} -> k end)
      |> Enum.map(fn {k, v} -> [JSON.encode!(k), ?:, encode_sorted(v)] end)
      |> Enum.intersperse(?,)

    [?{, pairs, ?}]
  end

  defp encode_sorted(list) when is_list(list),
    do: [?[, list |> Enum.map(&encode_sorted/1) |> Enum.intersperse(?,), ?]]

  defp encode_sorted(other), do: JSON.encode!(other)
end
