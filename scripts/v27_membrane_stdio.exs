# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

# Newline-delimited JSON stdio runner for `AshA2A.V27Membrane.admit_v27_envelope/2`.
#
# Run against compiled BEAM artifacts (fail-closed, zero mocks):
#   MIX_ENV=test ASH_A2A_LOCAL_DEPS=1 mix run --no-compile --no-start scripts/v27_membrane_stdio.exs

require Logger
Logger.configure(level: :none)

alias AshA2A.V27Membrane

defmodule V27MembraneStdioLoop do
  @moduledoc false

  def run(state \\ %{}) do
    case IO.gets(:stdio, "") do
      :eof ->
        :ok

      {:error, _reason} ->
        :ok

      line when is_binary(line) ->
        trimmed = String.trim(line)

        next_state =
          if trimmed == "" do
            state
          else
            {response, next} = handle_line(trimmed, state)
            IO.puts(Jason.encode!(response))
            next
          end

        run(next_state)
    end
  end

  defp handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, envelope} when is_map(envelope) ->
        case V27Membrane.admit_v27_envelope(envelope, state) do
          {:ok, receipt, next_state} ->
            {%{
               "admissible" => true,
               "code" => receipt.code,
               "reason" => receipt.reason,
               "sha512" => receipt.sha512,
               "lease_id" => receipt.lease_id,
               "lease_epoch" => receipt.lease_epoch,
               "idempotency_key" => receipt.idempotency_key,
               "payload_digest_ni" => receipt.payload_digest_ni
             }, next_state}

          {:error, refusal} ->
            {%{
               "admissible" => false,
               "code" => to_string(refusal.code),
               "reason" => to_string(refusal.reason),
               "stage" => to_string(refusal.stage),
               "sha512" => refusal.sha512
             }, state}
        end

      {:ok, _non_map} ->
        {error_response("0xE898", "0xE898: JSON envelope must be an object"), state}

      {:error, _reason} ->
        {error_response("0xE898", "0xE898: malformed JSON envelope"), state}
    end
  end

  defp error_response(code, reason) do
    digest =
      :crypto.hash(:sha512, :erlang.term_to_binary({false, code, reason}, [:deterministic]))
      |> Base.encode16(case: :lower)

    %{
      "admissible" => false,
      "code" => code,
      "reason" => reason,
      "stage" => "json_decode",
      "sha512" => "sha512:" <> digest
    }
  end
end

V27MembraneStdioLoop.run(%{})
