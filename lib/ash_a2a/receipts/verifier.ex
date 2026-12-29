defmodule AshA2A.Receipts.Verifier do
  @moduledoc false

  @verified ~w(ALIVE VERIFIED CONFORMANT PASS)
  @hash_re ~r/`([^`\s]+)`\s+sha512[:=]([0-9a-f]{128})/
  @zero_sha512_hex String.duplicate("0", 128)
  @test_re ~r/`(test\/[^`\s]+_test\.exs)`/
  @doc_re ~r/`([^`\s]+\.md)`/

  @type finding :: %{
          severity: :error | :warning,
          code: atom(),
          receipt: String.t(),
          detail: String.t()
        }

  @type legacy_entry :: %{
          path: String.t(),
          sha512: String.t(),
          code: atom(),
          reason: String.t()
        }

  @doc """
  Verifies one receipt's text. `receipt` is its display name. Options:
  `:root` (base directory for cited paths, default `File.cwd!/0`) and
  `:commit_exists` (`(String.t() -> boolean())`).
  """
  @spec verify_text(String.t(), String.t(), keyword()) :: [finding()]
  def verify_text(text, receipt, opts \\ []) do
    root = Keyword.get_lazy(opts, :root, &File.cwd!/0)
    commit_exists = Keyword.get(opts, :commit_exists)
    lines = String.split(text, ~r/\R/)
    standing = standing(lines)
    run_logs = run_logs(lines)

    hash_findings(text, receipt, root) ++
      commit_findings(lines, receipt, commit_exists) ++
      test_findings(text, receipt, root) ++
      standing_findings(standing, run_logs, receipt, root) ++
      row_findings(lines, receipt, root)
  end

  @doc "Verifies a receipt file; an unreadable file is a single error finding."
  @spec verify_file(Path.t(), keyword()) :: [finding()]
  def verify_file(path, opts \\ []) do
    case File.read(path) do
      {:ok, text} ->
        text
        |> verify_text(Path.basename(path), opts)
        |> apply_legacy(path, text, opts)

      {:error, reason} ->
        [
          finding(
            :error,
            :receipt_unreadable,
            path,
            inspect(reason, limit: 5, printable_limit: 64)
          )
        ]
    end
  end

  @doc """
  Reads a legacy allowlist JSON file (`{"entries": [{"path", "sha512", "code",
  "reason"}]}`). Never raises: a missing file is `{:ok, []}`; bad JSON is
  `{:error, {:invalid_json, error}}`; a document without a list under
  `"entries"` is `{:error, :missing_entries}`; any other read failure is
  `{:error, {:read_failed, reason}}`; a malformed entry is
  `{:error, {:invalid_entry, entry}}`.
  """
  @spec load_legacy(Path.t()) ::
          {:ok, [legacy_entry()]}
          | {:error,
             {:invalid_json, term()}
             | :missing_entries
             | {:read_failed, term()}
             | {:invalid_entry, term()}}
  def load_legacy(path) do
    case File.read(path) do
      {:ok, json} ->
        case Jason.decode(json) do
          {:ok, %{"entries" => entries}} when is_list(entries) -> parse_entries(entries)
          {:ok, _} -> {:error, :missing_entries}
          {:error, err} -> {:error, {:invalid_json, err}}
        end

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, {:read_failed, reason}}
    end
  end

  defp parse_entries(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn e, {:ok, acc} ->
      case parse_entry(e) do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        :error -> {:halt, {:error, {:invalid_entry, e}}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp parse_entry(%{"path" => p, "sha512" => s, "code" => c, "reason" => r})
       when is_binary(p) and is_binary(s) and is_binary(c) and is_binary(r) do
    {:ok, %{path: p, sha512: String.downcase(s), code: String.to_existing_atom(c), reason: r}}
  rescue
    ArgumentError -> :error
  end

  defp parse_entry(_), do: :error

  defp apply_legacy(findings, path, text, opts) do
    legacy = Keyword.get(opts, :legacy, [])
    root = Keyword.get_lazy(opts, :root, &File.cwd!/0)
    rel = Path.relative_to(Path.expand(path), Path.expand(root))
    actual = :crypto.hash(:sha512, text) |> Base.encode16(case: :lower)

    Enum.map(findings, fn f ->
      entry =
        Enum.find(
          legacy,
          &(&1.path == rel and &1.code == f.code and
              hash_equals?(Map.get(&1, :sha512), actual))
        )

      if f.severity == :error and entry do
        finding(
          :warning,
          :legacy_exempt,
          f.receipt,
          "#{f.code} exempt (legacy, sha512 #{actual}): #{entry.reason}"
        )
      else
        f
      end
    end)
  end

  @doc """
  Returns true when no finding has `:error` severity. Strict by default: a
  `:standing_missing` finding also fails. Pass `strict: false` to opt out.
  """
  @spec ok?([finding()], keyword()) :: boolean()
  def ok?(findings, opts \\ []) do
    strict = Keyword.get(opts, :strict, true)

    not Enum.any?(findings, fn f ->
      f.severity == :error or (strict and f.code == :standing_missing)
    end)
  end

  defp finding(severity, code, receipt, detail),
    do: %{severity: severity, code: code, receipt: receipt, detail: detail}

  defp standing(lines) do
    Enum.find_value(lines, fn line ->
      case Regex.run(~r/^\s*\**Standing\**:\s*\**\s*([A-Za-z0-9_-]+|\S+)/, line) do
        [_, word] -> String.upcase(word)
        _ -> nil
      end
    end)
  end

  defp run_logs(lines) do
    for line <- lines,
        [_, path] <- [Regex.run(~r/^\s*[-*]?\s*\**Run log\**:\s*`?([^`\s]+)`?/i, line)],
        do: path
  end

  defp hash_findings(text, receipt, root) do
    for [_, path, hex] <- Regex.scan(@hash_re, text),
        finding = verify_hash_entry(path, hex, receipt, root),
        not is_nil(finding),
        do: finding
  end

  defp verify_hash_entry(path, hex, receipt, root) do
    if hash_equals?(hex, @zero_sha512_hex) do
      finding(:error, :hash_zero, receipt, "#{path}: all-zero sha512 digest rejected")
    else
      full = Path.expand(path, root)

      case File.read(full) do
        {:ok, bin} ->
          actual = :crypto.hash(:sha512, bin) |> Base.encode16(case: :lower)

          if hash_equals?(actual, hex) do
            nil
          else
            finding(:error, :hash_mismatch, receipt, "#{path}: claimed #{hex}, actual #{actual}")
          end

        {:error, _} ->
          finding(:error, :hash_file_missing, receipt, "#{path}: cannot read hashed file")
      end
    end
  end

  defp hash_equals?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: :crypto.hash_equals(a, b)

  defp hash_equals?(_a, _b), do: false

  defp commit_findings(lines, receipt, commit_exists) do
    lines
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\s*[-*]?\s*\**Commit\**:\s*`?([^`\s]+)`?/i, line) do
        [_, sha] ->
          cond do
            not Regex.match?(~r/\A[0-9a-fA-F]{7,40}\z/, sha) ->
              [finding(:error, :commit_malformed, receipt, "#{sha} is not 7-40 hex characters")]

            is_function(commit_exists, 1) and not commit_exists.(sha) ->
              [finding(:error, :commit_unknown, receipt, "#{sha} not found in the repository")]

            true ->
              []
          end

        _ ->
          []
      end
    end)
  end

  defp test_findings(text, receipt, root) do
    @test_re
    |> Regex.scan(text)
    |> Enum.map(fn [_, path] -> path end)
    |> Enum.uniq()
    |> Enum.reject(&File.regular?(Path.expand(&1, root)))
    |> Enum.map(&finding(:error, :test_missing, receipt, "#{&1} does not exist"))
  end

  defp standing_findings(standing, run_logs, receipt, root) do
    present = Enum.filter(run_logs, &File.regular?(Path.expand(&1, root)))

    missing_logs =
      for path <- run_logs,
          path not in present,
          do: finding(:error, :run_log_missing, receipt, "#{path} does not exist")

    claim =
      cond do
        is_nil(standing) ->
          [finding(:warning, :standing_missing, receipt, "no Standing: line")]

        standing == "UNVERIFIED" and present != [] ->
          [
            finding(
              :warning,
              :unverified_with_run_log,
              receipt,
              "standing UNVERIFIED but run log #{hd(present)} is attached"
            )
          ]

        standing == "UNVERIFIED" ->
          []

        standing in @verified and present == [] ->
          [
            finding(
              :error,
              :verified_without_run_log,
              receipt,
              "standing #{standing} claimed without an attached run log"
            )
          ]

        standing in @verified ->
          []

        true ->
          [
            finding(
              :error,
              :standing_unrecognized,
              receipt,
              "unrecognized standing #{standing}"
            )
          ]
      end

    missing_logs ++ claim
  end

  defp row_findings(lines, receipt, root) do
    lines
    |> Enum.filter(&(String.starts_with?(String.trim(&1), "|") and &1 =~ ~r/CONFORMANT/i))
    |> Enum.reject(&(&1 =~ ~r/NON[-_ ]?CONFORMANT/i))
    |> Enum.flat_map(fn row ->
      cells =
        row |> String.trim() |> String.trim("|") |> String.split("|") |> Enum.map(&String.trim/1)

      cond do
        Enum.any?(cells, &(&1 =~ ~r/\bUNVERIFIED\b/)) ->
          [conformant_finding(receipt, row, "the same row says UNVERIFIED")]

        doc = Enum.find(doc_paths(row), &doc_unverified?(&1, root)) ->
          [conformant_finding(receipt, row, "doc #{doc} status is UNVERIFIED")]

        true ->
          []
      end
    end)
  end

  defp conformant_finding(receipt, row, why),
    do:
      finding(
        :error,
        :conformant_on_unverified,
        receipt,
        "row claims CONFORMANT but #{why}: #{String.slice(String.trim(row), 0, 120)}"
      )

  defp doc_paths(row), do: for([_, p] <- Regex.scan(@doc_re, row), do: p)

  defp doc_unverified?(path, root) do
    case File.read(Path.expand(path, root)) do
      {:ok, text} ->
        Regex.match?(~r/^\s*\**(Status|Standing)\**:\s*\**\s*UNVERIFIED\b/mi, text)

      {:error, _} ->
        true
    end
  end
end
