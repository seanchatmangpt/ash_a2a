# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConsequenceKernel.PreparedEffectStore.AuthenticatedRecord do
  alias AshA2A.ConsequenceKernel.{KeyCustody, PreparedRecordCodec}
  alias AshA2A.ConsequenceKernel.Runtime.PreparedDigest

  def seal(prepared, provider, opts) do
    with {:ok, digest} <- PreparedDigest.fetch(prepared),
         {:ok, bytes} <- PreparedRecordCodec.encode(prepared),
         {:ok, tag} <- KeyCustody.mac(provider, bytes, opts) do
      {:ok, %{bytes: bytes, tag: tag, digest: digest, state: :prepared}}
    end
  end

  def verify(%{bytes: bytes, tag: tag}, provider, opts),
    do: KeyCustody.verify(provider, bytes, tag, opts)
end
