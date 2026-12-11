# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Courts.Fixtures.C08.SiemReceiver do
  @moduledoc """
  Real Plug standing in for the three SIEM platforms (served over a real
  Bandit listener by the court). Stateless: the response status is a pure
  function of the request, and every request is forwarded to the test pid
  as `{:siem_req, path, authorization, body}`.

    * authorization `"Splunk deny"` answers 403 (non-retryable);
    * authorization `"Splunk flaky"` answers 500 (retryable);
    * `/api/v2/logs` answers 202; everything else 200.
  """

  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    auth = conn |> Plug.Conn.get_req_header("authorization") |> List.first()
    send(Keyword.fetch!(opts, :test_pid), {:siem_req, conn.request_path, auth, body})

    status =
      cond do
        auth == "Splunk deny" -> 403
        auth == "Splunk flaky" -> 500
        conn.request_path == "/api/v2/logs" -> 202
        true -> 200
      end

    Plug.Conn.send_resp(conn, status, "{}")
  end
end

defmodule AshA2A.Courts.Fixtures.C08.OkSink do
  @moduledoc "Real SIEM behaviour implementation that accepts every batch."

  @behaviour AshA2A.Telemetry.SIEM

  @impl true
  def platform, do: :c08_ok_sink

  @impl true
  def validate_config(config), do: {:ok, config}

  @impl true
  def send_events(_events, _config), do: {:ok, 200}
end

defmodule AshA2A.Courts.Fixtures.C08.RaisingSink do
  @moduledoc "Real SIEM behaviour implementation whose transport raises."

  @behaviour AshA2A.Telemetry.SIEM

  @impl true
  def platform, do: :c08_raising_sink

  @impl true
  def validate_config(config), do: {:ok, config}

  @impl true
  def send_events(_events, _config), do: raise("c08 worker boom")
end

defmodule AshA2A.Courts.Fixtures.C08.TelemetryRelay do
  @moduledoc "Telemetry handler target: forwards every event to the pid in its config."

  @doc false
  def handle(event, measurements, metadata, pid) when is_pid(pid) do
    send(pid, {:c08_telemetry, event, measurements, metadata})
    :ok
  end
end
