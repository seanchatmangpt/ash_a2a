defmodule Sa2aCrypto.Envelope do
  @moduledoc """
  SignatureEnvelope `{v, alg, kid, profile, signed_bytes_digest, signature, nonce,
  not_before, expires, audience}`; wire form is JCS with `signature` base64url (no padding).
  """
  alias Sa2aCrypto.Suite

  @enforce_keys [
    :v,
    :alg,
    :kid,
    :profile,
    :signed_bytes_digest,
    :signature,
    :nonce,
    :not_before,
    :expires,
    :audience
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{}
  @profiles %{"classical" => :classical, "hybrid" => :hybrid, "pqc" => :pqc}
  @field_keys [
    v: "v",
    alg: "alg",
    kid: "kid",
    profile: "profile",
    signed_bytes_digest: "signed_bytes_digest",
    signature: "signature",
    nonce: "nonce",
    not_before: "not_before",
    expires: "expires",
    audience: "audience"
  ]

  @doc "Build from a map with atom or string keys (signature raw bytes when atom-keyed struct input)."
  @spec from_map(map()) :: {:ok, t()} | {:error, :malformed_envelope}
  def from_map(%__MODULE__{} = e), do: validate_envelope(e)

  def from_map(m) when is_map(m) and not is_struct(m) do
    with true <- map_size(m) == length(@field_keys),
         {:ok, fields} <- extract_fields(m) do
      struct!(__MODULE__, fields) |> validate_envelope()
    else
      false -> {:error, :malformed_envelope}
      {:error, :malformed_envelope} = err -> err
    end
  end

  def from_map(_), do: {:error, :malformed_envelope}

  defp validate_envelope(%__MODULE__{} = e) do
    with profile when profile in [:classical, :hybrid, :pqc] <- profile(e.profile),
         true <- is_integer(e.v) and e.v >= 1,
         true <-
           Enum.all?(
             [e.alg, e.kid, e.signed_bytes_digest, e.signature, e.nonce, e.audience],
             &(is_binary(&1) and byte_size(&1) > 0)
           ),
         true <- is_integer(e.not_before) and is_integer(e.expires) and e.expires > e.not_before do
      {:ok, %{e | profile: profile}}
    else
      false -> {:error, :malformed_envelope}
      :error -> {:error, :malformed_envelope}
      {:error, _reason} -> {:error, :malformed_envelope}
    end
  end

  defp extract_fields(m) do
    Enum.reduce_while(@field_keys, {:ok, %{}}, fn {atom_k, str_k}, {:ok, acc} ->
      case fetch_field(m, str_k, atom_k) do
        {:ok, val} -> {:cont, {:ok, Map.put(acc, atom_k, val)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp fetch_field(m, str_k, atom_k) do
    case {Map.fetch(m, str_k), Map.fetch(m, atom_k)} do
      {{:ok, val}, :error} when not is_nil(val) -> {:ok, val}
      {:error, {:ok, val}} when not is_nil(val) -> {:ok, val}
      _ -> {:error, :malformed_envelope}
    end
  end

  defp profile(p) when p in [:classical, :hybrid, :pqc], do: p
  defp profile(p) when is_binary(p), do: Map.get(@profiles, p)
  defp profile(_), do: nil

  @spec encode(t()) ::
          {:ok, binary()}
          | {:error, :malformed_envelope | {:malformed_envelope, module(), String.t()}}
  def encode(%__MODULE__{} = e) do
    {:ok,
     Jcs.encode(%{
       "v" => e.v,
       "alg" => e.alg,
       "kid" => e.kid,
       "profile" => Atom.to_string(e.profile),
       "signed_bytes_digest" => e.signed_bytes_digest,
       "signature" => Base.url_encode64(e.signature, padding: false),
       "nonce" => e.nonce,
       "not_before" => e.not_before,
       "expires" => e.expires,
       "audience" => e.audience
     })}
  rescue
    exception ->
      {:error, {:malformed_envelope, exception.__struct__, Exception.message(exception)}}
  end

  def encode(_), do: {:error, :malformed_envelope}

  @doc "Decode wire JSON. `signature` stays base64url text until `signature_bytes/1`."
  @spec decode(binary()) :: {:ok, t()} | {:error, :malformed_envelope}
  def decode(json) when is_binary(json) do
    with {:ok, m} when is_map(m) <- Sa2aCrypto.StrictJson.decode(json),
         {:ok, e} <- from_map(m),
         {:ok, sig} <- b64(e.signature) do
      {:ok, %{e | signature: sig}}
    else
      {:ok, term} when not is_map(term) ->
        {:error, :malformed_envelope}

      {:error, reason}
      when reason in [:malformed_json, :duplicate_key, :non_canonical, :malformed_envelope] ->
        {:error, :malformed_envelope}

      :error ->
        {:error, :malformed_envelope}
    end
  end

  def decode(_), do: {:error, :malformed_envelope}

  @doc "Strict base64url (no padding, canonical)."
  def b64(s) when is_binary(s) do
    with {:ok, bin} <- Base.url_decode64(s, padding: false),
         true <- Base.url_encode64(bin, padding: false) == s do
      {:ok, bin}
    else
      :error -> :error
      false -> :error
    end
  end

  @doc "Replay key: `(kid, nonce)`; never signature bytes (ECDSA is malleable)."
  def replay_key(%__MODULE__{kid: k, nonce: n}), do: {k, n}

  @doc false
  def profile_matches_alg?(%__MODULE__{alg: alg, profile: p}), do: Suite.profile_of(alg) == p
end
