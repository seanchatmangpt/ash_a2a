# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Protocol.DowngradeWire do
  @moduledoc """
  Conn-side glue for `AshA2A.Protocol.Downgrade` at the final-encoding choke
  points. Draft 1.1 fields reach ONLY callers that explicitly negotiated
  `A2A-Version` 1.1. An absent/blank version is `"0.3"` (spec §3.6.2) and is
  downgraded like any pre-1.1 version.

  Precedence (see `AshA2A.Protocol.Version.from_conn/1`): first non-blank
  `a2a-version` header, else the exact `A2A-Version` query key (non-blank),
  else `"0.3"`. A blank header never shadows a valid query value, and keys
  that merely contain the text (`x_A2A-Version`) are ignored.
  """

  alias AshA2A.Protocol.{Downgrade, Version}

  @doc "The negotiated version of `conn` (`\"0.3\"` when none was sent)."
  @spec version(term()) :: String.t()
  def version(%Plug.Conn{} = conn), do: Version.from_conn(conn)
  def version(_), do: "0.3"

  @doc "Strips v1.1-only keys from a response body unless 1.1 was negotiated."
  @spec body(Plug.Conn.t(), term()) :: term()
  def body(conn, term), do: Downgrade.to_wire(term, version(conn))

  @doc """
  Downgrades one SSE payload (a bare stream response or a JSON-RPC envelope).
  Returns `:drop` for v1.1-only frames on a pre-1.1 consumer.
  """
  @spec frame(Plug.Conn.t(), term()) :: {:ok, term()} | :drop
  def frame(conn, payload) do
    v = version(conn)
    if drop?(payload, v), do: :drop, else: {:ok, Downgrade.to_wire(payload, v)}
  end

  defp drop?(%{"result" => %{} = result} = envelope, v),
    do: Downgrade.drop_frame?(envelope, v) or Downgrade.drop_frame?(result, v)

  defp drop?(%{} = frame, v), do: Downgrade.drop_frame?(frame, v)
  defp drop?(_, _), do: false
end
