# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SA2A.Vector do
  @moduledoc """
  One conformance vector: a real directory of real RDF/SHACL/ShEx files under
  `priv/sa2a_conformance_vectors/`.

  Deliberately NOT `priv/sa2a_conformance/`: that directory belongs to
  `AshA2A.SA2A.Corpus`, a separately-built corpus with a different (flat,
  manifest-checked) layout whose loader refuses any file its `MANIFEST.json`
  does not list. The two formats shared one directory when their branches
  merged, and `Corpus.load!/1` correctly refused this module's per-vector
  subdirectories as unmanifested. Each format now owns its own directory.

  A vector is pure input. It carries no expected digest, because a digest
  baked into the corpus would only prove that a runtime agrees with whoever
  wrote the file down. The conformance claim is an equality *between two live
  runtimes*, so the corpus supplies the inputs and the court measures the
  agreement.

  ## Directory layout

      priv/sa2a_conformance_vectors/<id>/
        vector.json          -- metadata: id, title, intent, rfc_sections
        base.ttl             -- required; the graph under test
        profile.ttl          -- optional; semantic profile for validate_all/5
        shapes.shacl.ttl     -- optional; SHACL shapes graph
        schema.shex          -- optional; ShEx schema, ShExJ (JSON) encoded
        shapemap.txt         -- optional; ShEx shape map, [[node, shape], ..]
        event.ttl            -- optional; event delta for run_hooks/2

  Every optional file defaults to the empty string, which is exactly what the
  GraphLaw entry points treat as "not provided".

  The two ShEx encodings are not a choice: the wasm boundary reaches
  `validate_shex_native/3`, which does `serde_json::from_str` into GraphLaw's
  own ShExJ AST, so the crate's ShExC front end (`shexc_parser::parse_shexc`)
  is not callable from here, and `parse_shape_map/1` requires the JSON
  array-of-pairs form. Both were established by reading the engine after
  earlier revisions of `v007` were refused for using the compact syntaxes.
  """

  @enforce_keys [
    :id,
    :dir,
    :base,
    :profile,
    :shacl,
    :shex,
    :shape_map,
    :event,
    :metadata,
    :digest
  ]
  defstruct [:id, :dir, :base, :profile, :shacl, :shex, :shape_map, :event, :metadata, :digest]

  @type t :: %__MODULE__{
          id: String.t(),
          dir: String.t(),
          base: String.t(),
          profile: String.t(),
          shacl: String.t(),
          shex: String.t(),
          shape_map: String.t(),
          event: String.t(),
          metadata: map(),
          digest: String.t()
        }

  @files [
    {:base, "base.ttl"},
    {:profile, "profile.ttl"},
    {:shacl, "shapes.shacl.ttl"},
    {:shex, "schema.shex"},
    {:shape_map, "shapemap.txt"},
    {:event, "event.ttl"}
  ]

  @doc """
  Default corpus directory: `opts[:corpus_dir]`, then
  `:ash_a2a, :sa2a_corpus_dir`, then `priv/sa2a_conformance_vectors`.
  """
  @spec corpus_dir(keyword()) :: String.t()
  def corpus_dir(opts \\ []) do
    Keyword.get(opts, :corpus_dir) ||
      Application.get_env(:ash_a2a, :sa2a_corpus_dir) ||
      Path.join(:code.priv_dir(:ash_a2a) |> to_string(), "sa2a_conformance_vectors")
  end

  @doc """
  Loads every vector in the corpus directory, ordered by id.

  Returns `{:error, %{code: :sa2a_corpus_empty}}` when the directory holds no
  vectors: an empty corpus would make every assertion vacuously true, which
  is precisely the failure mode the court exists to prevent.
  """
  @spec load_all(keyword()) :: {:ok, [t()]} | {:error, map()}
  def load_all(opts \\ []) do
    dir = corpus_dir(opts)

    if lstat_type?(dir, :directory) do
      with {:ok, names} <- list_dir(dir),
           {:ok, dirs} <- collect_vector_dirs(dir, names),
           :ok <- check_metadata(dirs),
           {:ok, vectors} <- load_vectors(dirs) do
        finish_load(dir, vectors)
      end
    else
      {:error, %{code: :sa2a_corpus_not_found, path: dir}}
    end
  end

  defp collect_vector_dirs(dir, names) do
    names
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
      entry = Path.join(dir, name)
      base_path = Path.join(entry, "base.ttl")

      with :ok <- require_lstat_type(entry, :directory),
           :ok <- require_lstat_type(base_path, :regular) do
        {:cont, {:ok, [entry | acc]}}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, dirs} -> {:ok, Enum.reverse(dirs)}
      {:error, _} = err -> err
    end
  end

  defp require_lstat_type(path, expected_type) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: ^expected_type}} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        reason =
          if expected_type == :regular,
            do: {:non_regular_file, type},
            else: {:non_directory, type}

        {:error, %{code: :sa2a_corpus_unreadable, path: path, reason: reason}}

      {:error, reason} ->
        {:error, %{code: :sa2a_corpus_unreadable, path: path, reason: reason}}
    end
  end

  # Use lstat/1 rather than File.dir?/1 or File.exists?/1 so symlinks are rejected fail-closed.
  defp lstat_type?(path, expected_type) when is_binary(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: ^expected_type}} -> true
      _ -> false
    end
  end

  defp lstat_type?(_, _), do: false

  defp list_dir(dir) do
    case File.ls(dir) do
      {:ok, names} -> {:ok, names}
      {:error, reason} -> {:error, %{code: :sa2a_corpus_unreadable, path: dir, reason: reason}}
    end
  end

  # Malformed or symlinked vector.json must be a typed refusal, never a raise from load_all/1.
  defp check_metadata(dirs) do
    Enum.find_value(dirs, :ok, fn d ->
      case read_metadata(d) do
        {:ok, _metadata} -> nil
        {:error, _} = err -> err
      end
    end)
  end

  defp finish_load(dir, []) do
    {:error,
     %{
       code: :sa2a_corpus_empty,
       path: dir,
       message: "no vectors found; an empty corpus cannot establish conformance"
     }}
  end

  defp finish_load(_dir, vectors) do
    Enum.reduce_while(vectors, {:ok, MapSet.new()}, fn vector, {:ok, seen} ->
      if MapSet.member?(seen, vector.id) do
        {:halt,
         {:error,
          %{
            code: :sa2a_vector_metadata_invalid,
            path: vector.dir,
            reason: {:duplicate_vector_id, vector.id}
          }}}
      else
        {:cont, {:ok, MapSet.put(seen, vector.id)}}
      end
    end)
    |> case do
      {:ok, _seen} -> {:ok, Enum.sort_by(vectors, & &1.id)}
      {:error, _} = err -> err
    end
  end

  @doc "Loads one vector directory. Raises if `base.ttl` is missing."
  @spec load!(String.t()) :: t()
  def load!(dir) do
    case load_vector(dir) do
      {:ok, vector} ->
        vector

      {:error, %{path: path, reason: reason}} when is_atom(reason) ->
        raise File.Error, reason: reason, action: "read file", path: path

      {:error, %{path: path, reason: reason}} ->
        raise "failed to load SA2A vector file #{path}: #{inspect(reason)}"
    end
  end

  defp load_vectors(dirs) do
    Enum.reduce_while(dirs, {:ok, []}, fn dir, {:ok, acc} ->
      case load_vector(dir) do
        {:ok, vector} -> {:cont, {:ok, [vector | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, vectors} -> {:ok, Enum.reverse(vectors)}
      {:error, _} = err -> err
    end
  end

  defp load_vector(dir) do
    with {:ok, contents} <- read_files(dir),
         {:ok, metadata} <- read_metadata(dir) do
      id = Map.get(metadata, "id") || Path.basename(dir)

      {:ok,
       struct!(
         __MODULE__,
         Map.merge(contents, %{
           id: id,
           dir: dir,
           metadata: metadata,
           digest: digest(id, contents)
         })
       )}
    end
  end

  defp read_files(dir) do
    Enum.reduce_while(@files, {:ok, %{}}, fn {key, name}, {:ok, acc} ->
      case read(dir, name) do
        {:ok, content} -> {:cont, {:ok, Map.put(acc, key, content)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp read_metadata(dir) do
    path = Path.join(dir, "vector.json")

    case read_regular_file(path) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{} = map} ->
            validate_metadata(map, path)

          {:ok, non_map} ->
            {:error,
             %{
               code: :sa2a_vector_metadata_invalid,
               path: path,
               reason: {:expected_json_object, non_map}
             }}

          {:error, reason} ->
            {:error, %{code: :sa2a_vector_metadata_invalid, path: path, reason: reason}}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, %{code: :sa2a_vector_metadata_invalid, path: path, reason: reason}}
    end
  end

  defp validate_metadata(map, path) do
    case Map.fetch(map, "id") do
      :error ->
        {:ok, map}

      {:ok, id} ->
        if is_binary(id) and String.trim(id) != "" and not String.contains?(id, ["\n", "="]) do
          {:ok, map}
        else
          {:error,
           %{
             code: :sa2a_vector_metadata_invalid,
             path: path,
             reason: {:invalid_vector_id, id}
           }}
        end
    end
  end

  @doc """
  The canonical manifest line for one vector: its id and the SHA-256 of every
  input file, in fixed field order. This is the string whose digest pins the
  vector's identity in the receipt.
  """
  @spec manifest_line(t()) :: String.t()
  def manifest_line(%__MODULE__{} = vector) do
    "#{vector.id}=#{vector.digest}"
  end

  @doc """
  The canonical corpus manifest: one `manifest_line/1` per vector, ordered by
  id, newline-terminated. Both runtimes hash this identical string, so a
  disagreement on `root_manifest_digest` can only be a runtime disagreement,
  never a corpus-ordering artifact.
  """
  @spec root_manifest([t()]) :: String.t()
  def root_manifest(vectors) do
    vectors
    |> Enum.sort_by(& &1.id)
    |> Enum.map_join("", &(manifest_line(&1) <> "\n"))
  end

  defp read(dir, name) do
    path = Path.join(dir, name)

    case read_regular_file(path) do
      {:ok, contents} ->
        {:ok, contents}

      {:error, :enoent} when name != "base.ttl" ->
        {:ok, ""}

      {:error, reason} ->
        {:error, %{code: :sa2a_corpus_unreadable, path: path, reason: reason}}
    end
  end

  # Enforce File.lstat/1 type == :regular before File.read/1 so symlinks and
  # special files are rejected fail-closed.
  defp read_regular_file(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> File.read(path)
      {:ok, %File.Stat{type: type}} -> {:error, {:non_regular_file, type}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp digest(id, contents) do
    payload =
      @files
      |> Enum.map_join("", fn {key, name} ->
        "#{name}=#{sha256(Map.fetch!(contents, key))}\n"
      end)

    sha256("id=#{id}\n" <> payload)
  end

  defp sha256(binary), do: :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
end
