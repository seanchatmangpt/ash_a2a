# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Semantic.IrAdmissionSeal do
  @moduledoc """
  RFC-SA2A PRD §13-14 / ARD §12-13 anti-forgery seal for
  `AshA2A.Semantic.IR`, mirroring `AshA2A.Semantic.Standing`'s
  HMAC-SHA512 evidence-chain approach (built for `AshA2A.Semantic.Envelope`)
  for IR's own admitted/candidate boundary.

  ## The gap this closes

  `AshA2A.Semantic.IR` is a bare public struct: `%IR{source_id: "x",
  standing: :admitted, authority: :none, goals: [...]}` is a handful of lines
  any caller can write, exactly the defect class `Standing`'s own moduledoc
  already names for `Envelope` ("a public struct... is three lines any
  caller can write... bypassable"). Every downstream consumer that fences on
  IR (`AshA2A.Semantic.Ontology.from_ir/1`, `AshA2A.Semantic.PlanningIR.
  from_ir/2`, `AshA2A.Semantic.ExecutionPackage.new/6`) previously pattern-
  matched only on `standing: :admitted, authority: :none` -- fields with no
  cryptographic seal, evidence ledger, or history -- so nothing structurally
  distinguished an IR that actually passed `AshA2A.Semantic.Admission.
  admit/2`'s full provenance/grounding/goal/id check chain from a hand-built
  claim. `test/ash_a2a/semantic_execution_package_test.exs`'s own
  `build_admitted_ir/1` helper demonstrated this concretely: it hand-
  constructed an "admitted" IR without ever calling `Admission.admit/2`, and
  `ExecutionPackage.new/6` accepted it.

  `mint/1` mints a seal for an IR that already carries `standing: :admitted,
  authority: :none` and passes structural admissibility checks (an HMAC-SHA512
  over the IR's real content -- source id, standing, authority, an admission
  receipt id, and every admitted item -- under a configured 32+ byte seal key,
  or a per-runtime key held in `:persistent_term` only when `:dev_bypass` is
  explicitly enabled; never serialized, never logged). `verify/1` recomputes
  and constant-time-compares it. Under `:strict`, `:production`, or
  `:strict_security` (or whenever `:dev_bypass` is not explicitly enabled),
  missing or malformed key configuration fails closed instead of falling back to
  an ephemeral key. `AshA2A.Semantic.Admission.admit/2` and
  `AshA2A.Planning.GoalFacts.to_semantic_structs/2` are the two real call
  sites: they call `mint/1` only after setting `standing: :admitted` following
  their respective admission check chains.

  ## What this defends against, precisely (same honesty boundary as `Standing`)

  This closes: struct-literal forgery (an `%IR{standing: :admitted, ...}`
  built by hand, by a test helper, or by any caller that never went through
  `Admission.admit/2`), unconfigured/ephemeral sealing under `:strict`/prod,
  structurally empty/malformed/pre-sealed IR inputs to `mint/1`, forgery across
  the wire, and forgery by replaying a serialized/logged IR -- the seal is a
  plain struct field, never rendered by any encoder this codebase ships for IR.
  It does **not** defend against code running in this BEAM that reads the key
  out of `:persistent_term`, redefines this module, or calls `mint/1` directly
  with a structurally valid `%IR{standing: :admitted, authority: :none}` that
  never actually passed `Admission.admit/2` -- an attacker with arbitrary
  in-process code execution has already won by other means, and claiming
  otherwise would be the exact overclaim `Standing`'s own moduledoc already
  refuses to make. The realistic threat this closes is the one the confirmed
  gap actually demonstrated: an ordinary caller -- a test helper, a future
  code path, a sibling module -- constructing an "admitted" IR without
  running the real admission gate.
  """

  alias AshA2A.Semantic.IR

  @seal_key_term {__MODULE__, :seal_key}
  @seal_prefix "hmac-sha512:"
  @seal_hex_length 128
  @min_key_bytes 32
  @key_derivation_context "ash_a2a/ir_admission_seal/v1"
  @description_required_fields [
    :goals,
    :constraints,
    :capabilities,
    :observations,
    :uncertainties,
    :exclusions
  ]
  @admissible_authority_modes ["described", "denied", "unknown"]

  @type reason :: %{code: atom(), detail: map()}

  @doc """
  Mints an admission receipt id and seal for an unsealed, structurally valid
  IR already at `standing: :admitted, authority: :none`, returning the sealed
  IR. Fails closed (`ArgumentError`) on non-IR inputs, non-admitted standing or
  non-`:none` authority, missing/empty `source_id`, already-sealed structs,
  malformed item structures, or missing/malformed seal key configuration under
  strict/production security profiles.

  Only meaningful when called on an IR that just passed a real admission
  chain's full check sequence -- called on anything else, it seals whatever
  content it is given, so it is the caller's own checks running first (not
  this function) that make the resulting seal mean anything. Two real call
  sites exist in this codebase, both real independent admission chains, not
  a forgery shortcut: `AshA2A.Semantic.Admission.admit/2` (the free-text/
  `source_quote` grounding chain) and `AshA2A.Planning.GoalFacts.
  to_semantic_structs/2` (the typed-facts closed-set/referential-closure/
  predicate-closure chain run by `GoalFacts.admit/2` -- see that module's
  moduledoc for why it cannot use `Admission.admit/2`'s substring check).
  `verify/1` cannot and does not distinguish which of the two minted a given
  seal; both represent content that genuinely passed a real check chain.
  """
  @spec mint(IR.t()) :: IR.t()
  def mint(%IR{} = ir) do
    :ok = validate_mintable!(ir)
    key = require_seal_key!()
    receipt_id = Ash.UUIDv7.generate()
    unsealed = %{ir | admission_receipt_id: receipt_id}
    %{unsealed | admission_seal: seal_with_key(unsealed, key)}
  end

  def mint(other) do
    raise ArgumentError,
          "IrAdmissionSeal.mint/1 requires an admitted %AshA2A.Semantic.IR{} struct, " <>
            "got: #{inspect(other)}"
  end

  @doc """
  Verifies that an admitted IR carries a real seal over its own content,
  minted by this runtime, and that an admission receipt id is present.

  Returns `:ok`, or `{:error, %{code: ..., detail: ...}}` naming exactly why:

    * `:semantic_authority_ceiling_violated` -- not even at the admitted/none
      standing this seal is scoped to.
    * `:semantic_ir_unsealed` -- admitted, but no seal/receipt id present at
      all (the hand-built-struct case this module exists to catch).
    * `:semantic_ir_seal_invalid` -- a seal is present but does not match
      this IR's own content under this runtime's key (tampered content,
      malformed structure, unavailable key, or a seal copied from a different
      IR).
  """
  @spec verify(IR.t()) :: :ok | {:error, reason()}
  def verify(
        %IR{
          standing: :admitted,
          authority: :none,
          admission_seal: seal,
          admission_receipt_id: receipt_id
        } = ir
      )
      when is_binary(seal) and seal != "" and is_binary(receipt_id) and receipt_id != "" do
    with :ok <- check_structure(ir),
         true <- valid_seal_format?(seal),
         {:ok, key} <- resolve_verify_key(),
         true <- secure_compare(seal, seal_with_key(ir, key)) do
      :ok
    else
      false ->
        {:error, %{code: :semantic_ir_seal_invalid, detail: %{source_id: ir.source_id}}}

      :error ->
        {:error, %{code: :semantic_ir_seal_invalid, detail: %{source_id: ir.source_id}}}

      {:error, reason} ->
        {:error,
         %{code: :semantic_ir_seal_invalid, detail: %{source_id: ir.source_id, reason: reason}}}
    end
  end

  def verify(%IR{standing: :admitted, authority: :none} = ir) do
    {:error, %{code: :semantic_ir_unsealed, detail: %{source_id: ir.source_id}}}
  end

  def verify(%IR{} = ir) do
    {:error,
     %{
       code: :semantic_authority_ceiling_violated,
       detail: %{standing: ir.standing, authority: ir.authority}
     }}
  end

  def verify(other) do
    {:error, %{code: :semantic_authority_ceiling_violated, detail: %{input: inspect(other)}}}
  end

  defp validate_mintable!(%IR{standing: standing, authority: authority})
       when standing != :admitted or authority != :none do
    raise ArgumentError,
          "IrAdmissionSeal.mint/1 requires standing: :admitted and authority: :none " <>
            "(got standing: #{inspect(standing)}, authority: #{inspect(authority)})"
  end

  defp validate_mintable!(%IR{admission_receipt_id: receipt_id, admission_seal: seal})
       when not is_nil(receipt_id) or not is_nil(seal) do
    raise ArgumentError,
          "IrAdmissionSeal.mint/1 refuses to re-mint an IR with pre-existing " <>
            "admission_receipt_id or admission_seal"
  end

  defp validate_mintable!(%IR{} = ir) do
    case check_structure(ir) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, "IrAdmissionSeal.mint/1 refused: #{message}"
    end
  end

  defp check_structure(%IR{} = ir) do
    cond do
      not non_empty_string?(ir.source_id) ->
        {:error, "source_id must be a non-empty string"}

      not Enum.all?(IR.fields(), &is_list(Map.get(ir, &1))) ->
        {:error, "every IR field must be a list"}

      ir.goals == [] and ir.capabilities == [] ->
        {:error, "IR must declare at least one admitted goal or capability"}

      invalid = Enum.find(IR.items(ir), fn {field, item} -> not valid_item?(field, item) end) ->
        {field, _item} = invalid
        {:error, "invalid item structure in #{inspect(field)}"}

      true ->
        :ok
    end
  end

  defp valid_item?(field, item) when is_map(item) do
    non_empty_string?(Map.get(item, "id")) and
      non_empty_string?(Map.get(item, "kind")) and
      (field not in @description_required_fields or
         non_empty_string?(Map.get(item, "description"))) and
      (field != :authorities or Map.get(item, "mode") in @admissible_authority_modes)
  end

  defp valid_item?(_field, _item), do: false

  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  defp seal_with_key(%IR{} = ir, key) when is_binary(key) do
    @seal_prefix <>
      Base.encode16(:crypto.mac(:hmac, :sha512, key, payload(ir)), case: :lower)
  end

  defp valid_seal_format?(@seal_prefix <> hex_digest)
       when byte_size(hex_digest) == @seal_hex_length do
    lowercase_hex?(hex_digest)
  end

  defp valid_seal_format?(_), do: false

  defp lowercase_hex?(<<>>), do: true

  defp lowercase_hex?(<<char, rest::binary>>)
       when (char >= ?0 and char <= ?9) or (char >= ?a and char <= ?f),
       do: lowercase_hex?(rest)

  defp lowercase_hex?(_), do: false

  defp payload(%IR{} = ir) do
    :erlang.term_to_binary(
      {ir.source_id, ir.standing, ir.authority, ir.admission_receipt_id, Enum.sort(IR.items(ir))},
      [:deterministic]
    )
  end

  defp require_seal_key! do
    case resolve_seal_key(mint?: true) do
      {:ok, key} -> key
      {:error, message} -> raise ArgumentError, message
    end
  end

  defp resolve_verify_key do
    case resolve_seal_key(mint?: false) do
      {:ok, key} -> {:ok, key}
      {:error, _message} -> :error
    end
  end

  defp resolve_seal_key(opts) do
    case configured_seal_key() do
      {:ok, key} ->
        {:ok, key}

      :unset ->
        if require_configured_key?() do
          {:error,
           "config :ash_a2a, :ir_admission_seal_key (or :standing_ledger_key / " <>
             ":receipt_outbox_key / :receipt_binding_key) must be configured (>= #{@min_key_bytes} bytes) " <>
             "under strict/production security profiles; refusing to mint or verify with an ephemeral key"}
        else
          ephemeral_seal_key(Keyword.fetch!(opts, :mint?))
        end

      {:error, _message} = err ->
        err
    end
  end

  defp configured_seal_key do
    case Application.get_env(:ash_a2a, :ir_admission_seal_key) do
      nil -> derived_fallback_key()
      key -> validate_configured_key(:ir_admission_seal_key, key)
    end
  end

  defp derived_fallback_key do
    Enum.find_value([:standing_ledger_key, :receipt_outbox_key, :receipt_binding_key], :unset, fn env_key ->
      case Application.get_env(:ash_a2a, env_key) do
        nil ->
          nil

        key ->
          case validate_configured_key(env_key, key) do
            {:ok, valid_key} ->
              {:ok, :crypto.mac(:hmac, :sha512, valid_key, @key_derivation_context)}

            {:error, _message} = err ->
              err
          end
      end
    end)
  end

  defp validate_configured_key(_env_key, key)
       when is_binary(key) and byte_size(key) >= @min_key_bytes,
       do: {:ok, key}

  defp validate_configured_key(env_key, key) do
    size = if is_binary(key), do: "#{byte_size(key)} bytes", else: "not a binary"

    {:error,
     "config :ash_a2a, #{inspect(env_key)} must be a binary of at least #{@min_key_bytes} bytes " <>
       "(got #{size}); refusing to mint or verify IR admission seals under a malformed key"}
  end

  defp require_configured_key? do
    runtime_production? = Application.get_env(:ash_a2a, :production, false) == true
    runtime_strict? = Application.get_env(:ash_a2a, :strict_security, false) == true

    dev_bypass_hatch? =
      AshA2A.SecurityProfile.current() == :dev_bypass and
        Application.get_env(:ash_a2a, :security_profile_dev_bypass_enabled, false) == true

    runtime_production? or runtime_strict? or not dev_bypass_hatch?
  end

  defp ephemeral_seal_key(true) do
    key =
      case :persistent_term.get(@seal_key_term, nil) do
        nil -> seed_key()
        existing -> existing
      end

    {:ok, key}
  end

  defp ephemeral_seal_key(false) do
    case :persistent_term.get(@seal_key_term, nil) do
      nil -> {:error, "no IR admission seal key seeded in this runtime"}
      existing -> {:ok, existing}
    end
  end

  # Seeded under a named global lock so two concurrent first-callers cannot
  # seal under two different keys -- the same pattern `Standing.seed_ledger_key/0`
  # already uses.
  defp seed_key do
    result =
      :global.trans({@seal_key_term, self()}, fn ->
        case :persistent_term.get(@seal_key_term, nil) do
          nil ->
            key = :crypto.strong_rand_bytes(32)
            :persistent_term.put(@seal_key_term, key)
            key

          key ->
            key
        end
      end)

    case result do
      key when is_binary(key) -> key
      :aborted -> :persistent_term.get(@seal_key_term, nil) || seed_key()
    end
  end

  defp secure_compare(a, b) when is_binary(a) and is_binary(b) do
    byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)
  end
end
