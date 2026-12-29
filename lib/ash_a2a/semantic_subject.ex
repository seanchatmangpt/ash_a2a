# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SemanticSubject do
  @moduledoc """
  Exact semantic/manufacture identity bound to an A2A command.

  This is evidence identity only. It grants no capability and no authority.
  A command may carry the subject so retries/replay are scoped to the exact
  semantic graph and generated projection that produced the capability
  surface in use.
  """

  @enforce_keys [:graph_digest, :projection_digest, :manufacturer_digest]
  defstruct [:graph_digest, :projection_digest, :manufacturer_digest, ephemeral?: true]

  @type t :: %__MODULE__{
          graph_digest: String.t(),
          projection_digest: String.t(),
          manufacturer_digest: String.t(),
          ephemeral?: boolean()
        }

  @type refusal :: {:refused_semantic_subject, atom()}

  @spec new(keyword()) :: {:ok, t()} | {:error, refusal()}
  def new(opts) when is_list(opts) do
    subject = %__MODULE__{
      graph_digest: Keyword.fetch!(opts, :graph_digest),
      projection_digest: Keyword.fetch!(opts, :projection_digest),
      manufacturer_digest: Keyword.fetch!(opts, :manufacturer_digest),
      ephemeral?: Keyword.get(opts, :ephemeral?, true)
    }

    with :ok <- digest(:graph_digest, subject.graph_digest),
         :ok <- digest(:projection_digest, subject.projection_digest),
         :ok <- digest(:manufacturer_digest, subject.manufacturer_digest) do
      {:ok, subject}
    end
  end

  @spec fingerprint_token(t() | nil) :: tuple() | nil
  def fingerprint_token(nil), do: nil

  def fingerprint_token(%__MODULE__{} = subject) do
    {
      subject.graph_digest,
      subject.projection_digest,
      subject.manufacturer_digest,
      subject.ephemeral?
    }
  end

  defp digest(field, "sha512:" <> hex), do: valid_hex_digest(field, hex, 128)
  defp digest(field, "sha256:" <> hex), do: valid_hex_digest(field, hex, 64)
  defp digest(field, _), do: {:error, {:refused_semantic_subject, field}}

  defp valid_hex_digest(field, hex, len) when byte_size(hex) == len do
    if String.match?(hex, ~r/\A[0-9a-f]+\z/) and hex != String.duplicate("0", len) do
      :ok
    else
      {:error, {:refused_semantic_subject, field}}
    end
  end

  defp valid_hex_digest(field, _, _), do: {:error, {:refused_semantic_subject, field}}
end
