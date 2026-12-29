# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SPIFFE.Identity do
  @moduledoc """
  Parsed SPIFFE workload identity (`spiffe://trust-domain/path`), validated by `parse/1`.
  An identity claim is evidence only; it never substitutes for a C2 certificate.
  """

  @enforce_keys [:uri, :trust_domain, :path]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          uri: String.t(),
          trust_domain: String.t(),
          path: String.t()
        }

  @trust_domain_re ~r/\A[a-z0-9._-]{1,255}\z/
  @invalid_path_char_re ~r/[%\x00-\x1f\x{007f}-\x{009f}\s]/u

  def parse(raw) when is_binary(raw) do
    uri = URI.parse(raw)

    cond do
      not String.starts_with?(raw, "spiffe://") or uri.scheme != "spiffe" ->
        {:error, :invalid_spiffe_scheme}

      not is_binary(uri.host) or uri.host == "" ->
        {:error, :missing_trust_domain}

      not is_nil(uri.query) or not is_nil(uri.fragment) ->
        {:error, :spiffe_query_fragment_forbidden}

      not is_nil(uri.userinfo) or not is_nil(uri.port) or authority_has_colon?(raw) or
          not (uri.host =~ @trust_domain_re) ->
        {:error, :spiffe_authority_invalid}

      not path_valid?(uri.path || "") ->
        {:error, :spiffe_path_invalid}

      true ->
        path = uri.path || ""
        {:ok, %__MODULE__{uri: "spiffe://#{uri.host}#{path}", trust_domain: uri.host, path: path}}
    end
  end

  def parse(_), do: {:error, :invalid_spiffe_id}

  defp authority_has_colon?(raw) do
    case String.split(raw, "://", parts: 2) do
      [_, rest] ->
        rest
        |> String.split(["/", "?", "#"], parts: 2)
        |> hd()
        |> String.contains?(":")

      _ ->
        false
    end
  end

  defp path_valid?(path) do
    path_chars_valid?(path) and path_segments_valid?(path)
  end

  # SPIFFE ID spec: no percent-encoding, control, or whitespace characters in path.
  defp path_chars_valid?(path) do
    String.valid?(path) and not (path =~ @invalid_path_char_re)
  end

  # SPIFFE ID spec: no dot segments and no empty interior segments.
  defp path_segments_valid?(path) do
    not String.contains?(path, "//") and
      not Enum.any?(String.split(path, "/"), &(&1 in [".", ".."]))
  end
end
