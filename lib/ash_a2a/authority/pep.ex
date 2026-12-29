# SPDX-FileCopyrightText: 2026 ash_a2a contributors
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.PEP do
  @moduledoc """
  Policy Enforcement Point (PEP) seam: a fail-closed, typed admission check
  in front of A2A ingress paths (such as `AshA2A.Copilot.Pipeline` or custom
  front-doors before `AshA2A.Agent.build_command/2`).

  The PEP acts as an outer policy membrane and does not replace
  `AshA2A.Authority.Grant` or `AshA2A.CommandBus` pre-execution revalidation.

  ## Contract

  `assert_standing(actor_id, scope, context, opts \\\\ [])`:

    * `actor_id` — non-empty binary principal identifier; interpreted by the
      configured `AshA2A.Authority.Source`.
    * `scope` — a non-empty binary scope string (e.g. `"a2a:task.send"`), or a
      map with a required non-empty binary `:action` key
      (`%{action: "a2a:task.send", ...}`). Any other shape returns a typed
      refusal without raising.
    * `context` — passed through to the source opaquely.
    * Returns `:ok` or `{:refused, :insufficient_authority, detail}`.

  Backed by the `AshA2A.Authority.Source` behaviour. The default source is
  `AshA2A.Authority.Source.DenyAll` (fail-closed): every call is refused until
  a source is explicitly configured. `AshA2A.Authority.Source.AllowAll` is
  intended for tests only.
  """

  @default_source AshA2A.Authority.Source.DenyAll

  @doc """
  Admit or refuse `{actor_id, scope, context}` against the configured source.

  ## Options

  - `:source` — module or `{module, opts}` (default `#{inspect(@default_source)}`).
  """
  @spec assert_standing(term(), term(), term(), term()) ::
          :ok | {:refused, :insufficient_authority, map()}
  def assert_standing(actor_id, scope, context, opts \\ [])

  def assert_standing(actor_id, scope, context, opts)
      when is_binary(actor_id) and actor_id != "" and is_list(opts) do
    with {:ok, action} <- normalize_scope(scope),
         {:ok, {mod, mod_opts}} <- resolve_source(opts) do
      run_check(mod, actor_id, action, context, mod_opts)
    else
      {:error, reason} -> {:refused, :insufficient_authority, %{reason: reason}}
    end
  end

  def assert_standing(actor_id, _scope, _context, opts) when not is_list(opts) do
    {:refused, :insufficient_authority,
     %{reason: :invalid_opts, actor_id: redact(actor_id), got: redact(opts)}}
  end

  def assert_standing(actor_id, _scope, _context, _opts) do
    {:refused, :insufficient_authority, %{reason: :invalid_actor_id, got: redact(actor_id)}}
  end

  defp run_check(mod, actor_id, action, context, mod_opts) do
    base = %{actor_id: truncate(actor_id), action: action}

    try do
      mod.check(actor_id, action, context, mod_opts)
    rescue
      e -> {:__raised, e}
    catch
      :throw, v -> {:__thrown, v}
      :exit, v -> {:__exited, v}
    else
      :ok ->
        :ok

      {:ok, _extra} ->
        :ok

      :deny ->
        {:refused, :insufficient_authority, Map.put(base, :reason, :source_deny)}

      {:deny, reason} ->
        {:refused, :insufficient_authority,
         base |> Map.put(:reason, :source_deny) |> Map.put(:deny_reason, redact(reason))}

      other ->
        invalid_return(base, other)
    end
    |> case do
      {:__raised, e} ->
        {:refused, :insufficient_authority,
         Map.merge(base, %{reason: :source_raised, got: redact(e)})}

      {:__thrown, v} ->
        {:refused, :insufficient_authority,
         Map.merge(base, %{reason: :source_threw, got: redact(v)})}

      {:__exited, v} ->
        {:refused, :insufficient_authority,
         Map.merge(base, %{reason: :source_exited, got: redact(v)})}

      other ->
        other
    end
  end

  defp invalid_return(base, other) do
    {:refused, :insufficient_authority,
     Map.merge(base, %{reason: :invalid_source_return, got: redact(other)})}
  end

  defp truncate(bin) when byte_size(bin) <= 64, do: bin
  defp truncate(bin), do: binary_part(bin, 0, 64) <> "..."

  # Bounded, inspected form: never leaks a large/raw term into refusal detail.
  defp redact(term), do: inspect(term, limit: 5, printable_limit: 64, pretty: false)

  @doc """
  Pins an `AshA2A.Hilt.WorkOrder` identity digest as an anchor on the standing
  assertion via `AshA2A.Hilt.WorkOrder.identity_digest/1`, fail-closed on the
  graph digest.

  Refuses `{:error, :graph_digest_missing}` when the order carries no
  `graph_digest`. When `opts[:subject_graph_digest]` is given it is checked
  with `AshA2A.Hilt.WorkOrder.checkpoint_graph_digest/2`
  (`{:error, :stale_graph_identity}` on mismatch, `:graph_digest_missing` if
  the supplied value is `nil`). Returns `{:ok, identity_digest}` otherwise.
  """
  @spec pin_graph_digest(AshA2A.Hilt.WorkOrder.t(), keyword()) ::
          {:ok, binary()} | {:error, :graph_digest_missing | :stale_graph_identity}
  def pin_graph_digest(%AshA2A.Hilt.WorkOrder{} = work_order, opts \\ [])
      when is_list(opts) do
    check =
      if is_binary(work_order.graph_digest) and work_order.graph_digest != "" do
        case Keyword.fetch(opts, :subject_graph_digest) do
          {:ok, subject_digest} ->
            AshA2A.Hilt.WorkOrder.checkpoint_graph_digest(
              work_order.graph_digest,
              subject_digest
            )

          :error ->
            :ok
        end
      else
        {:error, :graph_digest_missing}
      end

    with :ok <- check do
      {:ok, AshA2A.Hilt.WorkOrder.identity_digest(work_order)}
    end
  end

  @doc """
  Delegate standing to a downstream module that must itself be a Source.
  Refuses if the delegate returns anything but :ok / {:ok, _} / :deny.
  """
  @spec delegate(term(), term(), term(), term()) ::
          :ok | {:refused, :insufficient_authority, map()}
  def delegate(actor_id, scope, context, source) do
    with {:ok, {mod, _}} <- resolve_source(source: source),
         true <- source_behaviour?(mod) do
      assert_standing(actor_id, scope, context, source: source)
    else
      false ->
        {:refused, :insufficient_authority, %{reason: :delegate_not_a_source}}

      {:error, reason} ->
        {:refused, :insufficient_authority, %{reason: reason}}
    end
  end

  defp source_behaviour?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :check, 4) and
      AshA2A.Authority.Source in (mod.module_info(:attributes)
                                  |> Keyword.get_values(:behaviour)
                                  |> List.flatten())
  end

  # -- internals ---------------------------------------------------------

  defp normalize_scope(scope) when is_binary(scope) do
    if scope == "",
      do: {:error, :invalid_scope},
      else: {:ok, scope}
  end

  defp normalize_scope(scope) when is_map(scope) and not is_struct(scope) do
    case Map.fetch(scope, :action) do
      {:ok, action} when is_binary(action) and action != "" ->
        {:ok, action}

      {:ok, other} ->
        {:error, {:invalid_scope_action, bounded_term(other)}}

      :error ->
        # Bounded: an attacker-sized scope map must not inflate refusal detail.
        {:error, {:invalid_scope_missing_action, scope |> Map.keys() |> Enum.take(16)}}
    end
  end

  defp normalize_scope(_other), do: {:error, :invalid_scope}

  # Atoms/numbers/small binaries pass through unchanged (pinned shapes); any
  # other external term is reduced to a bounded inspected form.
  defp bounded_term(term) when is_atom(term) or is_number(term), do: term
  defp bounded_term(term) when is_binary(term) and byte_size(term) <= 64, do: term
  defp bounded_term(term), do: redact(term)

  defp resolve_source(opts) do
    case AshA2A.Authority.Source.resolve(Keyword.get(opts, :source, @default_source)) do
      {:ok, _} = ok -> ok
      {:error, _} = err -> err
    end
  end
end
