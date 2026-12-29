# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Evidence.Affidavit do
  @moduledoc """
  Adapter bridging SA2A receipts, process traces, and identity claims
  with the `AshAffidavit` WASM engine (authority NONE, pure evidence).
  """

  @doc "Whether AshAffidavit is available and loaded in the runtime."
  @spec available?() :: boolean()
  def available? do
    Code.ensure_loaded?(AshAffidavit) and function_exported?(AshAffidavit, :call, 1)
  end

  @doc "Assembles a certified WASM receipt over a list of lifecycle events."
  @spec assemble_receipt([map()]) :: {:ok, map()} | {:error, term()}
  def assemble_receipt(events) when is_list(events) do
    if available?() do
      case AshAffidavit.call(%{"op" => "assemble", "events" => events}) do
        {:ok, res} ->
          {:ok, res}

        {:refused, ref} ->
          {:error, {:refused_affidavit, redact_refusal(ref)}}

        {:trap, trap} ->
          {:error, {:affidavit_trap, redact_refusal(trap)}}

        {:unsupported, unsup} ->
          {:error, {:unsupported_affidavit, redact_refusal(unsup)}}
          # (the old bare `other` catch-all was dead: `AshAffidavit.call/1`'s
          # success type is exactly the four tagged tuples above)
      end
    else
      {:error, :ash_affidavit_unavailable}
    end
  end

  @doc "Verifies an assembled affidavit receipt."
  @spec verify_receipt(map() | binary()) :: {:ok, boolean()} | {:error, term()}
  def verify_receipt(receipt) do
    if available?() do
      case AshAffidavit.call(%{"op" => "verify", "receipt" => receipt}) do
        {:ok, %{"accepted" => accepted}} when is_boolean(accepted) ->
          {:ok, accepted}

        {:ok, _other} ->
          {:error, :malformed_affidavit_response}

        {:refused, ref} ->
          {:error, {:refused_affidavit, redact_refusal(ref)}}

        {:trap, trap} ->
          {:error, {:affidavit_trap, redact_refusal(trap)}}

        {:unsupported, unsup} ->
          {:error, {:unsupported_affidavit, redact_refusal(unsup)}}
          # (same dead `other` catch-all as `assemble_receipt/1` above)
      end
    else
      {:error, :ash_affidavit_unavailable}
    end
  end

  @doc "Verifies process model conformance over an event trace."
  @spec conform_trace([map()], map()) :: {:ok, map()} | {:error, term()}
  def conform_trace(model, trace) when is_list(model) and is_map(trace) do
    if available?() do
      case AshAffidavit.call(%{"op" => "conform", "model" => model, "trace" => trace}) do
        {:ok, res} -> {:ok, res}
        {:refused, ref} -> {:error, {:refused_affidavit, redact_refusal(ref)}}
        {:trap, trap} -> {:error, {:affidavit_trap, redact_refusal(trap)}}
        {:unsupported, unsup} -> {:error, {:unsupported_affidavit, redact_refusal(unsup)}}
      end
    else
      {:error, :ash_affidavit_unavailable}
    end
  end

  defp redact_refusal(%{code: code, class: class}), do: %{code: code, class: class}
  defp redact_refusal(_other), do: %{code: :unknown, class: :unknown}
end
