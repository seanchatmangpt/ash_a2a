# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ActuatorClient.Framed do
  @moduledoc """
  Control-plane client for the separate `actuator` release (docs/reference/c2-wire-interop.md).

  Speaks the actuator's UDS wire: one 4-byte-length-prefixed JSON frame per request
  (`{"op":"execute","effect":<b64url canonical bytes>,"certificate":<b64url cert JSON>}`).
  The effect bytes are re-derived from the `PreparedEffect` (`AshA2A.C2.ActuatorProfile`) and
  the certificate must bind exactly their digest, else nothing is sent
  (`{:error, :effect_digest_mismatch}`). The control plane holds no key, so the actuator's
  verdict is the only admission.

  `ctx` keys: `:actuator_socket` (path, required), `:policy_epoch` (the epoch the effect
  is bound to), `:c2_receive_timeout` (ms, default 5000),
  `:c2_tls` (optional mutual-TLS map, see `AshA2A.C2.L07Tls.Transport`; when present the unix
  socket is never used).

  Result mapping: `status` `"performed"`/`"replayed"` -> `{:ok, %{"state" => "executed", ...}}`;
  a refusal -> `{:error, {:actuator_refused, code}}`.
  """
  @behaviour AshA2A.C2.ActuatorClient

  alias AshA2A.C2.ActuatorProfile
  alias AshA2A.C2.L07Tls.Transport

  @impl true
  def execute(effect, cert, ctx) do
    with {:ok, path} <- socket(ctx),
         {:ok, eff} <- ActuatorProfile.effect(effect, Map.get(ctx, :policy_epoch, -1)),
         true <- cert.effect_digest == eff.digest or {:error, :effect_digest_mismatch},
         {:ok, cert_json} <- ActuatorProfile.certificate_json(cert),
         {:ok, frame} <-
           Jason.encode(%{
             "op" => "execute",
             "effect" => Base.url_encode64(eff.bytes, padding: false),
             "certificate" => Base.url_encode64(cert_json, padding: false)
           }),
         {:ok, reply} <- call(path, ctx, frame, Map.get(ctx, :c2_receive_timeout, 5_000)) do
      decode(reply, eff.digest)
    end
  end

  defp decode(%{"ok" => true, "status" => status, "evidence" => ev}, digest)
       when status in ["performed", "replayed"],
       do:
         {:ok,
          %{
            "state" => "executed",
            "status" => status,
            "effect_digest" => digest,
            "evidence" => ev
          }}

  defp decode(%{"ok" => false, "refusal" => code}, _) when is_binary(code),
    do: {:error, {:actuator_refused, code}}

  defp decode(_, _), do: {:error, :actuator_transport_refused}

  # With `ctx.c2_tls` set the socket path is ignored and never used as a fallback.
  defp socket(%{c2_tls: _}), do: {:ok, nil}

  defp socket(ctx) do
    case Map.get(ctx, :actuator_socket) do
      p when is_binary(p) and p != "" -> {:ok, p}
      _ -> {:error, {:missing_c2_endpoint, :actuator_socket}}
    end
  end

  defp call(path, ctx, frame, timeout) do
    case Transport.connect(
           path,
           ctx,
           [:binary, packet: 4, packet_size: 1_048_576, active: false],
           timeout
         ) do
      {:ok, s} ->
        try do
          case Transport.send(s, frame) do
            :ok ->
              recv_and_decode(s, timeout)

            {:error, _reason} ->
              {:error, :actuator_transport_refused}
          end
        after
          Transport.close(s)
        end

      {:error, _reason} ->
        {:error, :actuator_transport_refused}
    end
  end

  defp recv_and_decode(s, timeout) do
    case Transport.recv(s, 0, timeout) do
      {:ok, resp} ->
        case Jason.decode(resp) do
          {:ok, %{} = m} -> {:ok, m}
          {:ok, _non_map} -> {:error, :actuator_transport_refused}
          {:error, _reason} -> {:error, :actuator_transport_refused}
        end

      {:error, _reason} ->
        {:error, :actuator_transport_refused}
    end
  end
end
