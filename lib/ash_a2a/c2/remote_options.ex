# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.RemoteOptions do
  @moduledoc """
  Builds the `Req` options for the remote C2 clients.

  `base` (url, method, redirect, retry, receive_timeout) always wins. The only
  caller-supplied option ever honoured is `:plug`, and only when
  `config :ash_a2a, c2_allow_test_plug: true` (test config). Timeouts come only
  from `ctx[:c2_receive_timeout]`, which the clients place in `base`.

  ## Examples

      iex> AshA2A.C2.RemoteOptions.build([url: "https://x"], %{c2_req_options: [url: "http://evil"]})
      [url: "https://x"]
  """

  @doc "Merge allow-listed `ctx[:c2_req_options]` under `base`."
  @spec build(keyword(), map()) :: keyword()
  def build(base, ctx) when is_map(ctx) do
    opts = Map.get(ctx, :c2_req_options, [])

    if Keyword.keyword?(opts) do
      opts
      |> Keyword.take(allowed())
      |> Enum.filter(&valid_option?/1)
      |> Keyword.merge(base)
    else
      base
    end
  end

  def build(base, _ctx), do: base

  @doc "Option keys a caller may inject."
  @spec allowed() :: [atom()]
  def allowed do
    if Application.get_env(:ash_a2a, :c2_allow_test_plug, false) === true, do: [:plug], else: []
  end

  defp valid_option?({:plug, v}), do: valid_plug?(v)
  defp valid_option?(_), do: false

  defp valid_plug?(v) when is_function(v, 1), do: true
  defp valid_plug?({mod, _}) when is_atom(mod) and not is_nil(mod), do: true
  defp valid_plug?(v) when is_atom(v) and not is_nil(v), do: true
  defp valid_plug?(_), do: false
end
