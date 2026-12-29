# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Cluster.HealthPlug do
  @moduledoc """
  Drain-aware `/healthz` surface for `AshA2A.Cluster.DrainManager`.

  Phase 1 (Cordon) of FR-04: once the drain manager is cordoned (SIGTERM
  received), every `GET <mount>/healthz` returns `503` with a
  `retry-after` header (default `30`) so load balancers evict the node
  while in-flight work continues. Before cordon the same path answers
  `200`. Bodies are JSON status only; any other path or method passes
  through untouched so the plug composes in a pipeline without shadowing
  routes.

  The drain manager is resolved per request from, in order: the
  `:drain_manager` plug option (a name or pid), then
  `config :ash_a2a, :cluster_drain_manager`, then the default
  `AshA2A.Cluster.DrainManager` name.
  """

  @behaviour Plug

  import Plug.Conn

  @default_retry_after_s 30

  @impl Plug
  def init(opts) do
    validated = Keyword.validate!(opts, [:drain_manager, retry_after_s: @default_retry_after_s])
    retry_after_s = Keyword.fetch!(validated, :retry_after_s)

    unless is_integer(retry_after_s) and retry_after_s >= 0 do
      raise ArgumentError,
            ":retry_after_s must be a non-negative integer, got: #{inspect(retry_after_s)}"
    end

    validated
  end

  @impl Plug
  def call(%Plug.Conn{method: "GET", path_info: ["healthz"]} = conn, opts) do
    drain_manager = Keyword.get(opts, :drain_manager) || default_drain_manager()
    retry_after_s = Keyword.fetch!(opts, :retry_after_s)

    case health_state(drain_manager) do
      :ok ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, Jason.encode!(%{"status" => "ok"}))
        |> halt()

      :draining ->
        send_503(conn, retry_after_s, %{
          "status" => "draining",
          "detail" => "node cordoned for drain; retry elsewhere"
        })

      :unavailable ->
        # Manager not running (crashed and restarting, never started, or
        # already stopped after a completed drain): still 503, but honestly
        # typed -- not claimed to be a drain in progress.
        send_503(conn, retry_after_s, %{
          "status" => "unavailable",
          "detail" => "drain manager not running; retry elsewhere"
        })
    end
  end

  def call(conn, _opts), do: conn

  defp send_503(conn, retry_after_s, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("retry-after", Integer.to_string(retry_after_s))
    |> send_resp(503, Jason.encode!(payload))
    |> halt()
  end

  defp default_drain_manager,
    do: Application.get_env(:ash_a2a, :cluster_drain_manager, AshA2A.Cluster.DrainManager)

  defp health_state(drain_manager) do
    case AshA2A.Cluster.DrainManager.cordoned?(drain_manager) do
      {:ok, true} -> :draining
      {:ok, false} -> :ok
      {:error, _unavailable} -> :unavailable
    end
  end
end
