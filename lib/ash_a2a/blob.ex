defmodule AshA2A.Blob do
  @moduledoc """
  Raw-bytes skill result. Dispatcher turns it into an `AshA2A.Protocol.Part.File`
  carrying the original binary reference (no copy, no Jason, no base64) until an
  external JSON wire edge serialises it.

  `digest` is computed lazily by `digest/1` (SHA-256, lowercase hex via `:crypto`).
  """

  @aoq_magic <<0x31, 0x51, 0x4F, 0x41>>
  # 0x4C4F5550 ("LOUP") written little-endian, like the AoQ1 magic above and Loupe.Aoq1Codec
  @loup_magic <<0x50, 0x55, 0x4F, 0x4C>>

  @type t :: %__MODULE__{
          bytes: binary(),
          media_type: String.t(),
          digest: String.t() | nil,
          name: String.t() | nil
        }

  @enforce_keys [:bytes, :media_type]
  defstruct [:bytes, :media_type, :digest, :name]

  @doc "Builds a blob. Options: `:name`, `:validate` (`:loupe_frame` refuses invalid frames)."
  @spec new(binary(), String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def new(bytes, media_type, opts \\ []) when is_binary(bytes) and is_binary(media_type) do
    blob = %__MODULE__{bytes: bytes, media_type: media_type, name: Keyword.get(opts, :name)}

    case Keyword.get(opts, :validate) do
      :loupe_frame ->
        if valid_loupe_frame?(bytes), do: {:ok, blob}, else: {:error, :invalid_loupe_frame}

      _ ->
        {:ok, blob}
    end
  end

  @doc "Like `new/3` but raises `ArgumentError` on refusal."
  @spec new!(binary(), String.t(), keyword()) :: t()
  def new!(bytes, media_type, opts \\ []) do
    case new(bytes, media_type, opts) do
      {:ok, blob} -> blob
      {:error, reason} -> raise ArgumentError, "invalid blob: #{inspect(reason)}"
    end
  end

  @doc """
  SHA-256 hex of the bytes, always recomputed: a stored `digest` field is never
  trusted when bytes are present (it is only a fallback for a byte-less blob).
  """
  @spec digest(t()) :: String.t() | nil
  def digest(%__MODULE__{bytes: bytes}) when is_binary(bytes),
    do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  def digest(%__MODULE__{digest: d}), do: d

  @doc """
  True for an AoQ1 frame: >=128 bytes, magic `0x414F5131` (LE) at 0, LOUP magic
  `0x4C4F5550` (LE) at 64, and LOUP payload_len (u32 LE at absolute 81) equal to
  `byte_size - 128`.
  """
  @spec valid_loupe_frame?(term()) :: boolean()
  def valid_loupe_frame?(
        <<@aoq_magic, _::binary-size(60), @loup_magic, _::binary-size(13), len::little-32,
          _::binary>> = bin
      ),
      do: byte_size(bin) >= 128 and len == byte_size(bin) - 128

  def valid_loupe_frame?(_), do: false

  @doc "File part carrying the original binary reference."
  @spec to_part(t()) :: AshA2A.Protocol.Part.File.t()
  def to_part(%__MODULE__{bytes: bytes, media_type: mt, name: name}) do
    AshA2A.Protocol.Part.File.new(
      AshA2A.Protocol.FileContent.from_bytes(bytes, name: name, mime_type: mt)
    )
  end
end
