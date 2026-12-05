defmodule AshA2A.Email.Sender.Spool do
  @moduledoc """
  Real file-spool `AshA2A.Email.Sender`: writes each message as an RFC 5322
  `.eml` file under `:spool_dir` (opts or `config :ash_a2a, :email_spool_dir`,
  default `System.tmp_dir!/ash_a2a_spool`). An MTA pickup process or operator
  drains the directory. `gen_smtp` is not a dependency of this package.
  """
  @behaviour AshA2A.Email.Sender

  @doc """
  The directory messages are written to: the `:spool_dir` option, else
  `config :ash_a2a, :email_spool_dir`, else `ash_a2a_spool` under the system
  temporary directory.
  """
  @spec spool_dir(keyword()) :: Path.t()
  def spool_dir(opts \\ []) do
    Keyword.get(opts, :spool_dir) ||
      Application.get_env(:ash_a2a, :email_spool_dir) ||
      Path.join(System.tmp_dir!(), "ash_a2a_spool")
  end

  @impl true
  def deliver(msg, opts \\ []) do
    dir = spool_dir(opts)

    id = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(dir, "#{System.system_time(:microsecond)}-#{id}.eml")

    # Direct callers bypass `Sender.deliver/3`; re-validate so CR/LF never reaches the .eml.
    with :ok <- AshA2A.Email.Sender.validate(msg),
         :ok <- validate_headers(msg),
         :ok <- File.mkdir_p(dir),
         :ok <- write_atomic(dir, path, render(msg, id)) do
      {:ok, %{path: path, message_id: id}}
    end
  end

  # Write to a same-directory temp name (not `.eml`, so pickup never sees a partial file),
  # then publish with a hard link, which fails with :eexist instead of overwriting
  # (exclusive). Falls back to check-then-rename where links are unsupported.
  defp write_atomic(dir, path, content) do
    tmp =
      Path.join(dir, ".tmp-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}")

    result =
      with :ok <- File.write(tmp, content, [:exclusive]) do
        case File.ln(tmp, path) do
          :ok -> :ok
          {:error, :eexist} -> {:error, :eexist}
          {:error, _} -> rename_if_absent(tmp, path)
        end
      end

    File.rm(tmp)
    result
  end

  defp rename_if_absent(tmp, path) do
    if File.exists?(path), do: {:error, :eexist}, else: File.rename(tmp, path)
  end

  @doc """
  Returns `:ok` when every extra header key and value is a binary, else
  `{:error, {:invalid_message, :headers}}`.
  """
  @spec validate_headers(map()) :: :ok | {:error, {:invalid_message, :headers}}
  def validate_headers(msg) do
    case Map.get(msg, :headers, %{}) do
      h when is_map(h) or is_list(h) ->
        if Enum.all?(h, &valid_header?/1),
          do: :ok,
          else: {:error, {:invalid_message, :headers}}

      _ ->
        {:error, {:invalid_message, :headers}}
    end
  end

  # Headers the spool itself writes; a caller-supplied duplicate would forge them.
  @reserved ~w(from to subject message-id mime-version content-type)

  defp valid_header?({k, v}) when is_binary(k) and is_binary(v) do
    k != "" and not Regex.match?(~r/[\s:\x00]/, k) and not Regex.match?(~r/[\r\n\x00]/, v) and
      String.downcase(k) not in @reserved
  end

  defp valid_header?(_), do: false

  @doc false
  # Raises on an invalid header rather than dropping it; `deliver/2` validates first.
  def render(msg, id) do
    extra =
      msg
      |> Map.get(:headers, %{})
      |> Enum.map(fn {k, v} ->
        true = valid_header?({k, v})
        "#{k}: #{v}\r\n"
      end)

    IO.iodata_to_binary([
      "Message-ID: <#{id}@ash_a2a.spool>\r\n",
      "From: #{msg.from}\r\n",
      "To: #{msg.to}\r\n",
      "Subject: #{msg.subject}\r\n",
      "MIME-Version: 1.0\r\n",
      "Content-Type: text/plain; charset=utf-8\r\n",
      extra,
      "\r\n",
      msg.body
    ])
  end
end
