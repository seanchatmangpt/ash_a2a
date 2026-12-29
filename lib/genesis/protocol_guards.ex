# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Genesis.ProtocolGuards do
  @moduledoc """
  Genesis Slots 5/6 ratified protocol guard functions (`0xE841`, `0xE842`,
  `0xE845`, `0xE846`).

  | Guard function            | Code      | Capability           | Law                                                           |
  |---------------------------|-----------|----------------------|---------------------------------------------------------------|
  | `check_mcp_stateless/1`   | `0xE841`  | `CAP-MCP-STATELESS`  | Refuse ambient server session state or missing stateless flag |
  | `check_task_transition/2` | `0xE842`  | `CAP-A2A-TASK-FSM`   | Refuse terminal mutation, unknown state, or illegal rollback  |
  | `check_quarantine_obs/1`  | `0xE845`  | `CAP-QUARANTINE-OBS` | Refuse unhashed/unverified observation promoted past quarantine |
  | `check_a2a_guard/2`       | `0xE846`  | A2A guard gap        | Refuse missing/invalid peer attestation or version downgrade  |

  Purity contract: every function is a pure function of its arguments; no
  process state, no clock, no I/O, no sleeps. Fail-closed on malformed input.
  """

  @moduledoc since: "26.12.22"

  alias AshA2A.Genesis.DigestCanon
  alias AshA2A.TaskLifecycle

  @default_min_protocol_version "1.0.0"

  @ambient_session_string_keys [
    "session_id",
    "session_state",
    "session",
    "ambient_session"
  ]

  @allowed_transitions %{
    submitted: [
      :submitted,
      :working,
      :input_required,
      :auth_required,
      :completed,
      :failed,
      :canceled,
      :rejected
    ],
    working: [
      :working,
      :input_required,
      :auth_required,
      :completed,
      :failed,
      :canceled,
      :rejected
    ],
    input_required: [:input_required, :working, :completed, :failed, :canceled, :rejected],
    auth_required: [:auth_required, :working, :completed, :failed, :canceled, :rejected],
    completed: [:completed],
    failed: [:failed],
    canceled: [:canceled],
    rejected: [:rejected]
  }

  @typedoc "Genesis typed refusal: MCP stateless envelope violation (`CAP-MCP-STATELESS`)."
  @type mcp_stateless_refusal :: {:error, :"0xE841"}

  @typedoc "Genesis typed refusal: invalid A2A task FSM transition (`CAP-A2A-TASK-FSM`)."
  @type task_fsm_refusal :: {:error, :"0xE842"}

  @typedoc "Genesis typed refusal: quarantine observation violation (`CAP-QUARANTINE-OBS`)."
  @type quarantine_obs_refusal :: {:error, :"0xE845"}

  @typedoc "Genesis typed refusal: A2A peer attestation or protocol version downgrade."
  @type a2a_guard_refusal :: {:error, :"0xE846"}

  @doc """
  Slot 5 (MCP) stateless request guard (`0xE841`, `CAP-MCP-STATELESS`).

  Admits `:ok` only when the request envelope explicitly sets
  `stateless: true` and carries no ambient server session state (`:session_id`,
  `:session_state`, `:session`, or `ambient_session: true`).
  """
  @spec check_mcp_stateless(term()) :: :ok | mcp_stateless_refusal()
  def check_mcp_stateless(%{stateless: true} = envelope) do
    if has_ambient_session?(envelope), do: {:error, :"0xE841"}, else: :ok
  end

  def check_mcp_stateless(_envelope), do: {:error, :"0xE841"}

  @doc """
  Slot 6 (A2A) task FSM transition guard (`0xE842`, `CAP-A2A-TASK-FSM`).

  Refuses `nil`, unknown states, terminal-state exits, and any transition not
  in the explicit forward state-transition allowlist, while delegating to
  `AshA2A.TaskLifecycle.check_transition/2`.
  """
  @spec check_task_transition(term(), term()) :: :ok | task_fsm_refusal()
  def check_task_transition(from, to)
      when is_atom(from) and not is_nil(from) and is_atom(to) and not is_nil(to) do
    allowed_targets = Map.get(@allowed_transitions, from, [])

    if from in TaskLifecycle.states() and to in allowed_targets and
         TaskLifecycle.check_transition(from, to) == :ok do
      :ok
    else
      {:error, :"0xE842"}
    end
  end

  def check_task_transition(_from, _to), do: {:error, :"0xE842"}

  @doc """
  Slot 6 (A2A) quarantine observation guard (`0xE845`, `CAP-QUARANTINE-OBS`).

  Refuses any raw observation promoted past quarantine unless
  `verified: true`, `quarantine_status: :admitted`, `:digest` decodes to a
  valid 64-byte SHA-512 digest via `AshA2A.Genesis.DigestCanon.decode/1`, and
  a binary `:payload` is present whose SHA-512 digest matches `:digest`.
  """
  @spec check_quarantine_obs(term()) :: :ok | quarantine_obs_refusal()
  def check_quarantine_obs(
        %{verified: true, quarantine_status: :admitted, digest: digest, payload: payload} = obs
      )
      when is_binary(digest) and is_binary(payload) do
    case DigestCanon.decode(digest) do
      {:ok, raw_digest} ->
        if digest_matches_payload?(obs, raw_digest), do: :ok, else: {:error, :"0xE845"}

      {:error, _reason} ->
        {:error, :"0xE845"}
    end
  end

  def check_quarantine_obs(_obs), do: {:error, :"0xE845"}

  @doc """
  Slot 6 (A2A) peer attestation and protocol version guard (`0xE846`).

  Admits `:ok` only when `attestation` carries a non-empty binary `:peer_id`,
  `attested: true`, a valid SHA-512 `:attestation_digest`, and a
  `:protocol_version` semver string greater than or equal to `min_version`
  (default `#{inspect(@default_min_protocol_version)}`).

  Optional fail-closed freshness checks when present on `attestation` (atom or
  string keys):
  - `:ttl_ms` / `"ttl_ms"`: must be a positive integer (`v > 0`).
  - `:expires_at_ms` / `"expires_at_ms"`: must be an integer strictly greater
    than `Keyword.get(opts, :now_ms, System.system_time(:millisecond))`.

  The second argument may be either a `min_version` string or an `opts` keyword
  list (supporting `:min_version` and `:now_ms`).
  """
  @spec check_a2a_guard(term(), String.t() | keyword()) :: :ok | a2a_guard_refusal()
  def check_a2a_guard(attestation, min_version_or_opts \\ @default_min_protocol_version)

  def check_a2a_guard(attestation, min_version) when is_binary(min_version) do
    do_check_a2a_guard(attestation, min_version, [])
  end

  def check_a2a_guard(attestation, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      min_version = Keyword.get(opts, :min_version, @default_min_protocol_version)
      do_check_a2a_guard(attestation, min_version, opts)
    else
      {:error, :"0xE846"}
    end
  end

  def check_a2a_guard(_attestation, _min_version_or_opts), do: {:error, :"0xE846"}

  @doc false
  @spec check_a2a_guard(term(), String.t(), keyword()) :: :ok | a2a_guard_refusal()
  def check_a2a_guard(attestation, min_version, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      do_check_a2a_guard(attestation, min_version, opts)
    else
      {:error, :"0xE846"}
    end
  end

  def check_a2a_guard(_attestation, _min_version, _opts), do: {:error, :"0xE846"}

  defp do_check_a2a_guard(
         %{
           peer_id: peer_id,
           attested: true,
           attestation_digest: digest,
           protocol_version: version
         } = attestation,
         min_version,
         opts
       )
       when is_binary(peer_id) and byte_size(peer_id) > 0 and is_binary(digest) and
              is_binary(version) and is_binary(min_version) do
    with {:ok, _raw_digest} <- DigestCanon.decode(digest),
         :ok <- check_semver_floor(version, min_version),
         :ok <- check_optional_int_keys(attestation, [:ttl_ms, "ttl_ms"], &(&1 > 0)) do
      check_expires_at_ms(attestation, opts)
    else
      {:error, _reason} -> {:error, :"0xE846"}
    end
  end

  defp do_check_a2a_guard(_attestation, _min_version, _opts), do: {:error, :"0xE846"}

  defp check_expires_at_ms(attestation, opts) do
    if Map.has_key?(attestation, :expires_at_ms) or Map.has_key?(attestation, "expires_at_ms") do
      now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.system_time(:millisecond) end)

      if is_integer(now_ms) do
        check_optional_int_keys(attestation, [:expires_at_ms, "expires_at_ms"], &(&1 > now_ms))
      else
        {:error, :"0xE846"}
      end
    else
      :ok
    end
  end

  defp check_optional_int_keys(map, keys, predicate) do
    Enum.reduce_while(keys, :ok, fn key, :ok ->
      case Map.fetch(map, key) do
        :error ->
          {:cont, :ok}

        {:ok, value} ->
          if is_integer(value) and predicate.(value) do
            {:cont, :ok}
          else
            {:halt, {:error, :"0xE846"}}
          end
      end
    end)
  end

  defp check_semver_floor(version, min_version) do
    case {parse_semver(version), parse_semver(min_version)} do
      {{:ok, cur_ver}, {:ok, min_ver}} when cur_ver >= min_ver -> :ok
      {{:ok, _cur_ver}, {:ok, _min_ver}} -> {:error, :"0xE846"}
      {:error, _} -> {:error, :"0xE846"}
      {_, :error} -> {:error, :"0xE846"}
    end
  end

  defp has_ambient_session?(envelope) do
    Map.get(envelope, :session_id) != nil or
      Map.get(envelope, :session_state) != nil or
      Map.get(envelope, :session) != nil or
      Map.get(envelope, :ambient_session) == true or
      Enum.any?(@ambient_session_string_keys, &Map.has_key?(envelope, &1))
  end

  defp digest_matches_payload?(%{payload: payload}, raw_digest) when is_binary(payload),
    do: :crypto.hash(:sha512, payload) == raw_digest

  defp digest_matches_payload?(_obs, _raw_digest), do: false

  defp parse_semver(version) do
    case String.split(version, ".") do
      [maj, min, pat] ->
        case {Integer.parse(maj), Integer.parse(min), Integer.parse(pat)} do
          {{maj_i, ""}, {min_i, ""}, {pat_i, ""}}
          when maj_i >= 0 and min_i >= 0 and pat_i >= 0 ->
            {:ok, {maj_i, min_i, pat_i}}

          _ ->
            :error
        end

      _ ->
        :error
    end
  end
end
