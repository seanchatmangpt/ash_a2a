# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Authority.Lease do
  @moduledoc """
  A signed authority lease: the bearer object evaluated by the algebraic
  two-port gate (`AshA2A.Authority.TwoPortGate`, loops-of-loops spec §1
  Loop 1). A lease binds one principal's authority over one command scope to
  one semantic root, for a bounded clock window, under an ML-DSA-87 signature
  (under profile `0x0014` by default).

  ## The clock law (hybrid, precisely)

  A lease carries BOTH time systems, each with exactly one job:

    * **Persisted fields** (`not_before`, `expires_at` — wall-clock
      `DateTime`) give the lease its **cross-VM validity**: any VM can check
      them. This is the same wall-clock law the persisted grant already uses
      (`AshA2A.Authority.expired?/1`).

    * **The in-flight admission window** is monotonic. When the lease carries
      `issued_monotonic_ms` — a `System.monotonic_time(:millisecond)`
      snapshot captured on the issuing VM — the gate evaluates

          T_start = issued_monotonic_ms
          T_exp   = T_start + (expires_at - not_before)   # milliseconds
          Clock_mono ∈ [T_start, T_exp]

      with `Clock_mono = System.monotonic_time(:millisecond)` captured at
      gate entry. This satisfies the spec's `Clock_mono ∈ [T_start, T_exp]`
      on the same-VM path and structurally eliminates NTP time-travel,
      leap-second jitter, and wall-clock spoofing for in-flight evaluation.

    * **Cross-VM fallback**: a lease whose `issued_monotonic_ms` is `nil`
      (stripped by the transport when a lease crosses VMs — monotonic values
      are meaningless across VM boots) evaluates against the persisted
      wall-clock window `[not_before, expires_at]` only.

  Consequence of the hybrid, stated honestly: on the same-VM path the
  `not_before` bound does NOT gate the monotonic window — the window opens at
  issuance. A lease must therefore be constructed with `not_before <=` issue
  wall-clock time (the `for_command/2` default), or its monotonic window
  opens before its wall validity does. A future `not_before` only bites on
  the cross-VM (wall-clock) path.

  ## Carry law

  `issued_monotonic_ms` is VM-local and MUST be set by the transport to `nil`
  when a lease is serialized across VMs. A non-nil value on a receiving VM is
  a meaningless number compared against an unrelated boot's clock; the gate
  cannot detect a foreign-VM monotonic value, so the carry law puts the duty
  on the carrier. Within the issuing VM the field is authoritative for the
  in-flight window.

  ## Framing law

  `sign/2` signs the canonical sorted-key JSON of the lease's public map
  (every field except `:signature`), prefixed with a domain-separation tag.
  Encoding is `AshA2A.Json.canonical/1` — recursively sorted object
  keys — so signing and verification frame byte-identically on any VM. The
  signature defaults to ML-DSA-87 under profile `0x0014` (via
  `AshA2A.C2.CryptoVerifier`, which fails closed on `{:error, :bad_signature}` /
  `:bad_key` / malformed input — nothing raises).
  """

  alias AshA2A.{Actuation, Command, Identity}
  alias AshA2A.C2.CryptoVerifier

  @domain_tag "ash_a2a.lease/v1:"
  @lease_id_prefix "lease-"
  @profile_cnsa2 0x0014
  @profile_eu_nato_hybrid 0x0015
  @refusal_alg :"0xE820"

  @enforce_keys [:lease_id, :scope_digest, :root_digest, :not_before, :expires_at]
  defstruct [
    :lease_id,
    :scope_digest,
    :root_digest,
    :not_before,
    :expires_at,
    # VM-local monotonic snapshot at issuance. nil = cross-VM lease: the gate
    # falls back to the persisted wall-clock window. See the clock law above.
    :issued_monotonic_ms,
    :payload_map,
    :signature,
    # Single-use nonce, covered by the signature. Brokers' consumed-nonce
    # ledgers (`consume/2`) refuse a second consume with `:lease_replayed`.
    :nonce
  ]

  # Ceiling on how far past "now" a renewal may push a grant's `expires_at`
  # (24h) unless the caller or `config :ash_a2a, :lease_ttl_ceiling_ms` says otherwise.
  @ttl_ceiling_ms 86_400_000

  @doc "Default renewal ceiling in milliseconds past now."
  @spec ttl_ceiling_ms() :: pos_integer()
  def ttl_ceiling_ms, do: Application.get_env(:ash_a2a, :lease_ttl_ceiling_ms, @ttl_ceiling_ms)

  @type t :: %__MODULE__{
          lease_id: String.t(),
          scope_digest: String.t(),
          root_digest: String.t() | nil,
          not_before: DateTime.t(),
          expires_at: DateTime.t(),
          issued_monotonic_ms: integer() | nil,
          payload_map: map(),
          signature: binary() | nil,
          nonce: String.t() | nil
        }

  @doc """
  Builds a lease. Required keys: `:lease_id`, `:scope_digest`, `:root_digest`,
  `:not_before`, `:expires_at`. Optional: `:issued_monotonic_ms` (default
  `System.monotonic_time(:millisecond)` — same-VM by default; pass
  `issued_monotonic_ms: nil` explicitly for a cross-VM lease), `:payload_map`
  (default `%{}`), `:signature` (default `nil`).
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    %__MODULE__{
      lease_id: Keyword.fetch!(opts, :lease_id),
      scope_digest: Keyword.fetch!(opts, :scope_digest),
      root_digest: Keyword.fetch!(opts, :root_digest),
      not_before: Keyword.fetch!(opts, :not_before),
      expires_at: Keyword.fetch!(opts, :expires_at),
      issued_monotonic_ms:
        Keyword.get_lazy(opts, :issued_monotonic_ms, &default_monotonic_ms/0),
      payload_map: Map.new(Keyword.get(opts, :payload_map, %{})),
      signature: Keyword.get(opts, :signature),
      nonce: Keyword.get_lazy(opts, :nonce, &generate_nonce/0)
    }
  end

  @doc """
  Validates a renewal `new_expires_at` against the grant's `current`
  expiry. Typed refusals: `:invalid_expires_at` (nil / not a DateTime),
  `:renew_in_past` (not strictly after now), `:renew_not_monotonic` (not
  strictly later than a bounded `current`), `:renew_beyond_ceiling` (later
  than now + ceiling). Options: `:now`, `:ceiling_ms` (default `ttl_ceiling_ms/0`).
  """
  @spec validate_renewal(term(), DateTime.t() | nil, keyword()) ::
          :ok | {:error, %{reason: atom()}}
  def validate_renewal(new_expires_at, current, opts \\ [])

  def validate_renewal(%DateTime{} = new, current, opts) when is_list(opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    ceiling_ms = Keyword.get_lazy(opts, :ceiling_ms, &ttl_ceiling_ms/0)

    cond do
      not match?(%DateTime{}, now) or not (is_integer(ceiling_ms) and ceiling_ms > 0) or
          not (is_nil(current) or match?(%DateTime{}, current)) ->
        {:error, %{reason: :invalid_expires_at}}

      DateTime.compare(new, now) != :gt ->
        {:error, %{reason: :renew_in_past}}

      match?(%DateTime{}, current) and DateTime.compare(current, now) != :gt ->
        {:error, %{reason: :grant_not_standing}}

      match?(%DateTime{}, current) and DateTime.compare(new, current) != :gt ->
        {:error, %{reason: :renew_not_monotonic}}

      DateTime.compare(new, DateTime.add(now, ceiling_ms, :millisecond)) == :gt ->
        {:error, %{reason: :renew_beyond_ceiling, ceiling_ms: ceiling_ms}}

      true ->
        :ok
    end
  end

  def validate_renewal(_other, _current, _opts), do: {:error, %{reason: :invalid_expires_at}}

  @doc "Ledger key for a lease's single-use consumption: `\"lease_nonce:<lease_id>:<nonce>\"`."
  @spec consumption_key(t()) :: {:ok, String.t()} | {:error, %{reason: :lease_nonce_missing}}
  def consumption_key(%__MODULE__{lease_id: id, nonce: nonce})
      when is_binary(id) and is_binary(nonce) and nonce != "",
      do: {:ok, "lease_nonce:" <> id <> ":" <> nonce}

  def consumption_key(_lease), do: {:error, %{reason: :lease_nonce_missing}}

  defp generate_nonce, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @doc """
  Builds a lease bound to `command`: the scope digest is `Actuation.digest/1`
  over `scope_of/1`, the root digest defaults to the command's
  `semantic_subject.graph_digest` (the RDFC-1.0 root carried by the subject;
  an opaque `sha512:`-prefixed string), `not_before` is now (wall), and
  `expires_at` is now + `:ttl_ms` (default 60_000).

  Options: `:ttl_ms`, `:lease_id`, `:payload_map`, `:issued_monotonic_ms`
  (pass `nil` for a cross-VM lease), `:root_digest` (explicit override, e.g.
  an RDFC-1.0 bare-hex digest computed from Turtle).
  """
  @spec for_command(Command.t(), keyword()) :: t()
  def for_command(%Command{} = command, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &default_utc_now/0)

    new(
      lease_id: Keyword.get_lazy(opts, :lease_id, &generate_lease_id/0),
      scope_digest: scope_digest_for(command),
      root_digest: Keyword.get(opts, :root_digest, root_of(command)),
      not_before: now,
      expires_at: DateTime.add(now, ttl_ms(opts), :millisecond),
      issued_monotonic_ms:
        Keyword.get_lazy(opts, :issued_monotonic_ms, &default_monotonic_ms/0),
      payload_map: Keyword.get(opts, :payload_map, %{})
    )
  end

  @doc """
  The command's target/subject scope map: the stable primitive identity of
  what the lease is allowed to cover. Digesting this map with
  `AshA2A.Actuation.digest/1` (deterministic `term_to_binary` SHA-512 —
  chosen over `AshA2A.Semantic.CanonicalGraph` because a scope map is a plain
  term, not RDF) is conjunct (a) of the gate.
  """
  @spec scope_of(Command.t()) :: map()
  def scope_of(%Command{} = command) do
    %{
      "capability_id" => command.capability_id,
      "principal_id" => identity_value(command.principal_id),
      "task_id" => task_value(command.task_id)
    }
  end

  @doc """
  The command's root digest: the RDFC-1.0 root carried by its semantic
  subject (`semantic_subject.graph_digest`), or `nil` when the command has no
  semantic subject.
  """
  @spec root_of(Command.t()) :: String.t() | nil
  def root_of(%Command{semantic_subject: %AshA2A.SemanticSubject{graph_digest: digest}}),
    do: digest

  def root_of(%Command{}), do: nil

  @doc """
  The exact bytes signed: `@domain_tag <> canonical-JSON(public_map/1)`.
  Public so a verifier can re-frame the signature input independently.
  """
  @spec signing_input(t()) :: binary()
  def signing_input(%__MODULE__{} = lease) do
    @domain_tag <> AshA2A.Json.canonical(public_map(lease))
  end

  @doc """
  The lease's public map — every field the signature covers, minus the
  signature itself. Datetimes as ISO8601 strings, so the framing is stable
  across processes and VMs.
  """
  @spec public_map(t()) :: map()
  def public_map(%__MODULE__{} = lease) do
    %{
      "lease_id" => lease.lease_id,
      "scope_digest" => lease.scope_digest,
      "root_digest" => lease.root_digest,
      "not_before" => iso(lease.not_before),
      "expires_at" => iso(lease.expires_at),
      "issued_monotonic_ms" => lease.issued_monotonic_ms,
      "payload_map" => lease.payload_map,
      "nonce" => lease.nonce
    }
  end

  defguardp valid_key?(key)
            when is_binary(key) or
                   (is_tuple(key) and tuple_size(key) == 2 and is_binary(elem(key, 0)) and
                      is_binary(elem(key, 1)))

  @doc """
  Signs `lease` with a private key (`binary()`, or `{c, p}` 2-tuple of binaries
  for `0x0015` hybrid suites). Returns the lease with `:signature` set.

  Options:
    * `:alg` — signature suite (`:ml_dsa_87`, `:eddsa`, `:es256`, or a `0x0015`
      hybrid suite). Defaults to `:ml_dsa_87`.
    * `:profile` — cryptographic profile (`0x0014` / `:"0x0014"` / `"cnsa2-nss"` /
      `"NIST-CNSA-2.0-PQC"`, `0x0015` / `:"0x0015"` / `"eu-nato-pqc2-hybrid"` /
      `"EU-NATO-PQC2-HYBRID"`, or `:classical`). Defaults to `0x0014`. Under
      `0x0014`, classical suites fail closed with `{:error, {:"0xE820", _}}`.
  """
  @spec sign(t(), binary() | {binary(), binary()}, keyword()) :: {:ok, t()} | {:error, term()}
  def sign(%__MODULE__{} = lease, private_key, opts \\ [])
      when valid_key?(private_key) and is_list(opts) do
    {alg, profile} = resolve_crypto_opts(opts)

    with {:ok, suite_id} <- admit_sign_suite(alg, profile),
         {:ok, signature} <- sign_with_suite(suite_id, lease, private_key) do
      {:ok, %__MODULE__{lease | signature: signature}}
    end
  end

  @doc """
  Fail-closed verification of `signature` over the lease's public map via
  `AshA2A.C2.CryptoVerifier`. Accepts `binary()` or `{c, p}` 2-tuple public
  keys (for `0x0015` hybrid suites). Returns `:ok` on a valid signature or
  `{:error, :bad_signature | :bad_key | :malformed | :unsupported_algorithm | {:"0xE820", term()}}`.
  Any unexpected shape is `{:error, :malformed}` — never a raise, never a pass.

  Options:
    * `:alg` — signature suite (`:ml_dsa_87`, `:eddsa`, `:es256`, or a `0x0015`
      hybrid suite). Defaults to `:ml_dsa_87`.
    * `:profile` — cryptographic profile (`0x0014` / `:"0x0014"` / `"cnsa2-nss"` /
      `"NIST-CNSA-2.0-PQC"`, `0x0015` / `:"0x0015"` / `"eu-nato-pqc2-hybrid"` /
      `"EU-NATO-PQC2-HYBRID"`, or `:classical`). Defaults to `0x0014`. Under
      `0x0014`, classical suites fail closed with
      `{:error, {:"0xE820", {:classical_alg_forbidden_in_0x0014, alg}}}`.
  """
  @spec verify(t(), binary() | nil, binary() | {binary(), binary()} | nil, keyword()) ::
          :ok | {:error, term()}
  def verify(lease, signature, public_key, opts \\ [])
  def verify(_lease, nil, _public_key, _opts), do: {:error, :bad_signature}
  def verify(_lease, _signature, nil, _opts), do: {:error, :bad_key}

  def verify(%__MODULE__{} = lease, signature, public_key, opts)
      when is_binary(signature) and valid_key?(public_key) and is_list(opts) do
    {alg, profile} = resolve_crypto_opts(opts)

    case verify_with_profile(alg, lease, signature, public_key, profile) do
      true -> :ok
      {:error, _} = error -> error
    end
  rescue
    # Framing a hostile lease (non-JSON-encodable payload_map) or a native
    # shape refusal is a malformed lease, never a raise into the gate.
    _ -> {:error, :malformed}
  catch
    _kind, _reason -> {:error, :malformed}
  end

  def verify(_lease, _signature, _public_key, _opts), do: {:error, :malformed}

  @doc """
  The scope digest the gate pins for `command` — the value conjunct (a)
  compares the lease's `scope_digest` against.
  """
  @spec scope_digest_for(Command.t()) :: String.t()
  def scope_digest_for(%Command{} = command), do: Actuation.digest(scope_of(command))

  @doc "True when the lease's wall-clock window excludes now (fails closed on nil or non-DateTime bounds)."
  @spec wall_expired?(term()) :: boolean()
  def wall_expired?(%__MODULE__{expires_at: %DateTime{} = expires_at}) do
    DateTime.compare(DateTime.utc_now(), expires_at) != :lt
  end

  def wall_expired?(_), do: true

  # --- helpers ---------------------------------------------------------------

  # TTL precedence: explicit `:ttl_ms`, else the `:subject` resource/domain's
  # declared `authority lease_duration_ms` (AshA2A.Info.lease_duration_ms/1,
  # default 60_000), else 60_000.
  # Raises ArgumentError on a non-positive-integer ttl (fail closed: a zero,
  # negative, nil or non-integer ttl never yields a lease).
  defp ttl_ms(opts) do
    ttl =
      case {Keyword.fetch(opts, :ttl_ms), Keyword.get(opts, :subject)} do
        {{:ok, ttl}, _} ->
          ttl

        {:error, subject} when is_atom(subject) and not is_nil(subject) ->
          if Code.ensure_loaded?(subject) and function_exported?(subject, :spark_dsl_config, 0) do
            AshA2A.Info.lease_duration_ms(subject)
          else
            60_000
          end

        _ ->
          60_000
      end

    if is_integer(ttl) and ttl > 0 do
      ttl
    else
      raise ArgumentError, "lease ttl_ms must be a positive integer, got: #{inspect(ttl)}"
    end
  end

  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(other), do: other

  defp identity_value(%Identity{value: value}), do: value
  defp identity_value(other), do: other

  defp task_value(nil), do: nil
  defp task_value(%Identity{value: value}), do: value
  defp task_value(other), do: other

  defp default_monotonic_ms, do: System.monotonic_time(:millisecond)
  defp default_utc_now, do: DateTime.utc_now()

  defp generate_lease_id,
    do: @lease_id_prefix <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp resolve_crypto_opts(opts) do
    alg = normalize_alg(Keyword.get(opts, :alg, :ml_dsa_87))
    profile = normalize_profile(Keyword.get(opts, :profile, @profile_cnsa2))

    {alg, profile}
  end

  defp normalize_alg("EdDSA"), do: :eddsa
  defp normalize_alg("ES256"), do: :es256
  defp normalize_alg("ML-DSA-87"), do: :ml_dsa_87
  defp normalize_alg(alg), do: alg

  defp normalize_profile(p)
       when p in [@profile_cnsa2, :"0x0014", :cnsa2_nss, "cnsa2-nss", "NIST-CNSA-2.0-PQC"],
       do: @profile_cnsa2

  defp normalize_profile(p)
       when p in [
              @profile_eu_nato_hybrid,
              :"0x0015",
              :eu_nato_hybrid,
              "eu-nato-pqc2-hybrid",
              "EU-NATO-PQC2-HYBRID"
            ],
       do: @profile_eu_nato_hybrid

  defp normalize_profile(other), do: other

  defp sign_with_suite(suite_id, lease, {c, p}) when is_binary(c) and is_binary(p) do
    if Sa2aCrypto.Suite.profile_of(suite_id) == :hybrid do
      Sa2aCrypto.Native.sign(suite_id, signing_input(lease), {c, p})
    else
      {:error, :bad_key}
    end
  end

  defp sign_with_suite(suite_id, lease, private_key) when is_binary(private_key) do
    Sa2aCrypto.Native.sign(suite_id, signing_input(lease), private_key)
  end

  defp admit_sign_suite(alg, :classical) do
    if alg in [:eddsa, :es256] do
      {:ok, CryptoVerifier.suite_id(alg, :classical)}
    else
      {:error, :unsupported_algorithm}
    end
  end

  defp admit_sign_suite(alg, @profile_cnsa2) do
    case CryptoVerifier.suite_id(alg, @profile_cnsa2) do
      id when is_binary(id) ->
        {:ok, id}

      nil ->
        if CryptoVerifier.supported?(alg, :classical) do
          {:error, {@refusal_alg, {:classical_alg_forbidden_in_0x0014, alg}}}
        else
          case Sa2aCrypto.Suite.admit(@profile_cnsa2, alg, :admit) do
            {:error, _} = err -> err
            :ok -> {:error, {@refusal_alg, {:unsupported_cnsa2_alg, alg}}}
          end
        end
    end
  end

  defp admit_sign_suite(alg, @profile_eu_nato_hybrid) do
    case CryptoVerifier.suite_id(alg, @profile_eu_nato_hybrid) do
      id when is_binary(id) ->
        case Sa2aCrypto.Suite.admit(@profile_eu_nato_hybrid, id, :admit) do
          :ok -> {:ok, id}
          {:error, _} = err -> err
        end

      nil ->
        candidate = CryptoVerifier.suite_id(alg, :classical) || alg

        case Sa2aCrypto.Suite.admit(@profile_eu_nato_hybrid, candidate, :admit) do
          {:error, _} = err -> err
          :ok -> {:error, {@refusal_alg, {:unsupported_eu_nato_alg, alg}}}
        end
    end
  end

  defp admit_sign_suite(_alg, profile) do
    {:error, {@refusal_alg, {:unsupported_crypto_profile, profile}}}
  end

  defp verify_with_profile(alg, lease, signature, public_key, :classical) do
    if alg in [:eddsa, :es256] do
      CryptoVerifier.verify(
        alg,
        signing_input(lease),
        signature,
        public_key,
        :classical
      )
    else
      {:error, :unsupported_algorithm}
    end
  end

  defp verify_with_profile(alg, lease, signature, public_key, profile)
       when profile in [@profile_cnsa2, @profile_eu_nato_hybrid] do
    if is_binary(CryptoVerifier.suite_id(alg, profile)) do
      CryptoVerifier.verify(alg, signing_input(lease), signature, public_key, profile)
    else
      CryptoVerifier.verify(alg, <<>>, signature, public_key, profile)
    end
  end

  defp verify_with_profile(_alg, _lease, _signature, _public_key, profile) do
    {:error, {@refusal_alg, {:unsupported_crypto_profile, profile}}}
  end
end
