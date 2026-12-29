# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.C2.ActuationPipeline do
  @moduledoc """
  C2 control-plane pipeline.

  The control plane constructs a powerless effect, asks an external authority
  for a certificate, then sends both to an independent actuator. It never
  invokes an in-BEAM effector on this protected path.
  """

  alias AshA2A.C2.{ActuatorClient, AuthorityClient, AuthorityRequest}

  def execute(
        effect,
        ctx,
        authority_client \\ AshA2A.C2.AuthorityClient.Remote,
        actuator_client \\ AshA2A.C2.ActuatorClient.Remote
      ) do
    request = AuthorityRequest.new(effect, ctx)

    with {:auth, {:ok, %{decision: :admit, certificate: cert}}} <-
           {:auth, AuthorityClient.authorize(authority_client, request, ctx)},
         {:exec, {:ok, receipt}} <-
           {:exec, ActuatorClient.execute(actuator_client, effect, cert, ctx)} do
      {:ok, receipt}
    else
      {:auth, {:ok, %{decision: :refuse, reason: reason}}} ->
        {:error, {:authority_refused, reason}}

      {:auth, {:error, _} = err} ->
        err

      {:exec, {:error, _} = err} ->
        err

      {:auth, _other} ->
        {:error, :actuation_refused}

      {:exec, _other} ->
        {:error, :actuation_refused}
    end
  end
end
