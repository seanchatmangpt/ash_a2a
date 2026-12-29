# SPDX-WorkOrder: GGE-26922-12 (docs/archive/jira/v26.10.4/PRD.md FR-01.1)
# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SPIFFE.TrustBundle do
  @moduledoc """
  In-memory X.509 trust-bundle cache fed by `AshA2A.SPIFFE.WorkloadWatcher` from
  a SPIRE agent's X509SVID stream. Fail-closed admission: `from_update/3` and
  `admit/3` never admit an already-expired delivery — the last-known-good bundle
  is retained instead, and remains queryable exactly until its own `:expires_at`,
  never past it (expiry-bounded trust).
  """

  alias AshA2A.SPIFFE.Identity

  @enforce_keys [:certs, :digest, :received_at, :expires_at]
  defstruct @enforce_keys ++ [:svids]

  @typedoc "DER-encoded X.509 certificate"
  @type der :: binary()

  @type t :: %__MODULE__{
          certs: [der()],
          digest: binary(),
          received_at: integer(),
          expires_at: integer(),
          svids: [svid()]
        }

  @typedoc """
  A streamed X.509 SVID: the parsed `AshA2A.SPIFFE.Identity`, its DER leaf
  certificate, the issuing chain (leaf first, then intermediates; bundle roots
  are carried by the bundle itself), and the leaf `notAfter` as Unix-epoch
  integer seconds.
  """
  @type svid :: %{
          required(:identity) => Identity.t(),
          required(:cert) => der(),
          required(:chain) => [der()],
          required(:expires_at) => integer()
        }

  @doc """
  Admits a delivered update (streamed SVIDs + bundle roots) into a new bundle.
  Fail-closed: if any certificate across bundle roots, SVID leaf certificates,
  and SVID intermediate chains is undecodable or not currently valid at `now`
  (`notBefore <= now < notAfter`), the delivery is refused with
  `{:error, :trust_bundle_expired}` and the caller must retain the
  last-known-good bundle; otherwise `{:ok, bundle}`.
  """
  @spec from_update([svid()], [der()], now :: integer()) ::
          {:ok, t()} | {:error, :trust_bundle_expired}
  def from_update(svids, bundle_certs, now)

  def from_update(_svids, [], _now), do: {:error, :trust_bundle_expired}

  def from_update(svids, bundle_certs, now)
      when is_list(svids) and is_list(bundle_certs) and is_integer(now) do
    svid_certs =
      Enum.flat_map(svids, fn svid ->
        [svid.cert | List.wrap(Map.get(svid, :chain))]
      end)

    case validity_window(bundle_certs ++ svid_certs) do
      {:ok, not_before, not_after} when not_before <= now and now < not_after ->
        {:ok,
         %__MODULE__{
           certs: bundle_certs,
           digest: digest(bundle_certs),
           received_at: now,
           expires_at: not_after,
           svids: svids
         }}

      _ ->
        {:error, :trust_bundle_expired}
    end
  end

  @doc """
  Expiry-bounded validity: true only while `now < bundle.expires_at`. The
  last-known-good bundle stays queryable exactly this long after the stream
  goes down — never longer.
  """
  @spec valid?(t(), integer()) :: boolean()
  def valid?(%__MODULE__{} = bundle, now) when is_integer(now),
    do: now < bundle.expires_at

  @doc """
  Fail-closed fetch used by `AshA2A.SPIFFE.WorkloadWatcher`'s public API:
  `{:ok, bundle}` while within validity, `{:error, :no_trust_bundle}` when no
  bundle has ever been admitted, `{:error, :trust_bundle_expired}` at or past
  `:expires_at`.
  """
  @spec fetch(t() | nil, integer()) ::
          {:ok, t()} | {:error, :no_trust_bundle | :trust_bundle_expired}
  def fetch(nil, _now), do: {:error, :no_trust_bundle}

  def fetch(%__MODULE__{} = bundle, now) do
    if valid?(bundle, now), do: {:ok, bundle}, else: {:error, :trust_bundle_expired}
  end

  @doc """
  Rotation admission: admit `candidate` only when it is not already expired at
  `now`; otherwise retain the last-known-good `current`. Errors only when there
  is no last-known-good to retain.
  """
  @spec admit(current :: t() | nil, candidate :: t(), now :: integer()) ::
          {:admitted, t()} | {:retained, t() | nil} | {:error, :no_last_known_good}
  def admit(nil, %__MODULE__{} = candidate, now) do
    if now < candidate.expires_at do
      {:admitted, candidate}
    else
      {:error, :no_last_known_good}
    end
  end

  def admit(%__MODULE__{} = current, %__MODULE__{} = candidate, now) do
    if now < candidate.expires_at do
      {:admitted, candidate}
    else
      {:retained, current}
    end
  end

  @doc """
  Pre-expiry rotation deadline for `bundle` (Unix-epoch seconds): the instant
  the watcher must force a re-push (reconnect) so the cache rotates before
  `:expires_at`. `lead_ms` is a millisecond policy knob, converted to seconds
  internally; deadline is the earlier of `expires_at - lead` and `now + lead`.
  """
  @spec rotation_due_at(t(), integer(), integer()) :: integer()
  def rotation_due_at(%__MODULE__{expires_at: expires_at}, now, lead_ms)
      when is_integer(now) and is_integer(lead_ms) and lead_ms >= 0 do
    lead_secs = lead_seconds(lead_ms)
    min(expires_at - lead_secs, now + lead_secs)
  end

  @doc """
  True when `now` is at or past the rotation deadline of `bundle` under
  `lead_ms` — rotation must be forced now.
  """
  @spec due?(t(), integer(), integer()) :: boolean()
  def due?(%__MODULE__{expires_at: expires_at}, now, lead_ms)
      when is_integer(now) and is_integer(lead_ms) and lead_ms >= 0,
      do: now >= expires_at - lead_seconds(lead_ms)

  defp lead_seconds(0), do: 0
  defp lead_seconds(lead_ms) when lead_ms > 0, do: max(div(lead_ms, 1000), 1)

  @doc """
  Earliest `notAfter` across DER certificates (`0` when the list is empty,
  failing closed so an empty bundle never looks non-expiring).
  """
  @spec earliest_expiry([der()]) :: integer()
  def earliest_expiry([]), do: 0

  def earliest_expiry(certs) when is_list(certs) do
    certs
    |> Enum.map(&cert_not_after/1)
    |> Enum.min()
  end

  @doc """
  SHA-512 digest over the length-framed DER bundle roots (each DER is prefixed
  with its 4-byte big-endian byte size) — the content identity of the bundle:
  stable across re-delivery of the same roots, changed by any root
  substitution, and changed by regrouping the same bytes into different
  certificate boundaries.
  """
  @spec digest([der()]) :: binary()
  def digest(certs) when is_list(certs) do
    framed = for der <- certs, into: <<>>, do: <<byte_size(der)::32-big, der::binary>>
    :crypto.hash(:sha512, framed)
  end

  @doc """
  URI subjectAltName entries of a DER certificate (strings, in certificate
  order). Undecodable material or a certificate with no SAN yields `[]`
  (fail-closed for callers requiring a SAN).
  """
  @spec uri_sans(der()) :: [String.t()]
  def uri_sans(der) when is_binary(der) do
    case :public_key.pkix_decode_cert(der, :otp) do
      {:OTPCertificate, tbs, _sig_alg, _} ->
        tbs
        |> elem(10)
        |> List.wrap()
        |> Enum.reduce_while([], fn
          {:Extension, {2, 5, 29, 17}, _critical, names}, acc when is_list(names) ->
            case extract_uri_sans(names) do
              {:ok, uris} -> {:cont, acc ++ uris}
              :error -> {:halt, []}
            end

          _, acc ->
            {:cont, acc}
        end)

      _ ->
        []
    end
  rescue
    _e in [
      MatchError,
      ArgumentError,
      ErlangError,
      FunctionClauseError,
      Protocol.UndefinedError
    ] ->
      []
  catch
    :exit, {:asn1, _} ->
      []
  end

  defp extract_uri_sans(names) do
    names
    |> Enum.reduce_while({:ok, []}, fn
      {:uniformResourceIdentifier, uri}, {:ok, acc} ->
        if ascii_bytes?(uri),
          do: {:cont, {:ok, [to_string(uri) | acc]}},
          else: {:halt, :error}

      _, {:ok, acc} ->
        {:cont, {:ok, acc}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      :error -> :error
    end
  end

  defp ascii_bytes?(uri) when is_list(uri),
    do: Enum.all?(uri, &(is_integer(&1) and &1 in 0..127))

  defp ascii_bytes?(uri) when is_binary(uri),
    do: ascii_binary?(uri)

  defp ascii_bytes?(_), do: false

  defp ascii_binary?(<<>>), do: true
  defp ascii_binary?(<<b, rest::binary>>) when b in 0..127, do: ascii_binary?(rest)
  defp ascii_binary?(_), do: false

  ## ------------------------------------------------------------------
  ## Certificate field extraction (:public_key OTP records)
  ## ------------------------------------------------------------------

  defp validity_window([]), do: :error

  defp validity_window([first | rest]) do
    case cert_validity(first) do
      {:ok, nb, na} ->
        Enum.reduce_while(rest, {:ok, nb, na}, fn der, {:ok, max_nb, min_na} ->
          case cert_validity(der) do
            {:ok, cert_nb, cert_na} ->
              {:cont, {:ok, max(max_nb, cert_nb), min(min_na, cert_na)}}

            :error ->
              {:halt, :error}
          end
        end)

      :error ->
        :error
    end
  end

  defp cert_validity(der) when is_binary(der) do
    case decode_validity(der) do
      {:ok, not_before, not_after} ->
        with {:ok, nb} <- parse_time_strict(not_before),
             {:ok, na} <- parse_time_strict(not_after) do
          {:ok, nb, na}
        end

      :error ->
        :error
    end
  end

  defp cert_validity(_), do: :error

  defp cert_not_after(der) when is_binary(der) do
    # Undecodable material fails closed: epoch 0, so any delivery containing it
    # is refused rather than trusted with an infinite expiry.
    case decode_validity(der) do
      {:ok, _not_before, not_after} -> parse_time(not_after)
      :error -> 0
    end
  end

  defp cert_not_after(_), do: 0

  defp decode_validity(der) when is_binary(der) do
    try do
      case :public_key.pkix_decode_cert(der, :otp) do
        {:OTPCertificate, tbs, _sig_alg, _} ->
          {:Validity, not_before, not_after} = elem(tbs, 5)
          {:ok, not_before, not_after}

        _ ->
          :error
      end
    rescue
      _ -> :error
    catch
      _kind, _reason -> :error
    end
  end

  defp parse_time(time) do
    case parse_time_strict(time) do
      {:ok, epoch} -> epoch
      :error -> 0
    end
  end

  defp parse_time_strict({:utcTime, [y1, y2 | rest]}) when y1 in ?0..?9 and y2 in ?0..?9 do
    yy = (y1 - ?0) * 10 + (y2 - ?0)
    year = if yy >= 50, do: 1900 + yy, else: 2000 + yy
    epoch_from_parts(year, rest)
  end

  defp parse_time_strict({:generalTime, [y1, y2, y3, y4 | rest]})
       when y1 in ?0..?9 and y2 in ?0..?9 and y3 in ?0..?9 and y4 in ?0..?9 do
    year = (y1 - ?0) * 1000 + (y2 - ?0) * 100 + (y3 - ?0) * 10 + (y4 - ?0)
    epoch_from_parts(year, rest)
  end

  defp parse_time_strict(_), do: :error

  defp epoch_from_parts(year, [m1, m2, d1, d2, h1, h2, i1, i2, s1, s2, ?Z])
       when m1 in ?0..?9 and m2 in ?0..?9 and d1 in ?0..?9 and d2 in ?0..?9 and
              h1 in ?0..?9 and h2 in ?0..?9 and i1 in ?0..?9 and i2 in ?0..?9 and
              s1 in ?0..?9 and s2 in ?0..?9 do
    month = (m1 - ?0) * 10 + (m2 - ?0)
    day = (d1 - ?0) * 10 + (d2 - ?0)
    hour = (h1 - ?0) * 10 + (h2 - ?0)
    minute = (i1 - ?0) * 10 + (i2 - ?0)
    second = (s1 - ?0) * 10 + (s2 - ?0)

    if :calendar.valid_date(year, month, day) and
         hour in 0..23 and minute in 0..59 and second in 0..59 do
      {:ok,
       :calendar.datetime_to_gregorian_seconds({{year, month, day}, {hour, minute, second}}) -
         62_167_219_200}
    else
      :error
    end
  end

  defp epoch_from_parts(_year, _rest), do: :error
end
