# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.RemoteOptionsTest do
  use ExUnit.Case, async: true

  alias AshA2A.C2.RemoteOptions

  doctest AshA2A.C2.RemoteOptions

  @base [
    method: :post,
    url: "https://c2.example/",
    redirect: false,
    retry: false,
    receive_timeout: 5_000
  ]

  test "caller connect_options/receive_timeout/url/redirect/retry never reach opts" do
    ctx = %{
      c2_req_options: [
        connect_options: [transport_opts: [verify: :verify_none]],
        receive_timeout: 1,
        url: "http://evil.example/",
        redirect: true,
        retry: :transient
      ]
    }

    assert RemoteOptions.build(@base, ctx) == @base
  end

  test "base wins over any allowed option and allow-list is disjoint from base keys" do
    assert Keyword.keys(@base) |> Enum.all?(&(&1 not in RemoteOptions.allowed()))
    assert RemoteOptions.allowed() -- [:plug] == []
  end

  test "missing c2_req_options yields base unchanged" do
    assert RemoteOptions.build(@base, %{}) == @base
  end

  test "plug passes through only under the test flag (set in config/test.exs)" do
    assert RemoteOptions.allowed() == [:plug]
    opts = RemoteOptions.build(@base, %{c2_req_options: [plug: {Plug, []}]})
    assert Keyword.fetch!(opts, :plug) == {Plug, []}
  end
end
