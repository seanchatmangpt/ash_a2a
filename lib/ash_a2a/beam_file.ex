# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.BeamFile do
  @moduledoc """
  Resolves the on-disk `.beam` object file of a loaded module.

  `:code.which/1` answers `:cover_compiled` for a module that `mix test --cover`
  has re-compiled in memory, so every static proof that reads a module's own
  BEAM chunks (imports, abstract code, atoms, running-code digest) or derives an
  `ebin` directory from it would fail under coverage. The object code that the
  cover tool instrumented still exists on the code path, so
  `:code.get_object_code/1` locates the original, uninstrumented file. Reading
  that file is what these proofs mean to read: the compiled subject, not the
  coverage-instrumented copy.
  """

  @doc "Path (charlist) of `module`'s `.beam` file on disk, or `{:error, reason}`."
  @spec path(module()) :: {:ok, charlist()} | {:error, term()}
  def path(module) when is_atom(module) do
    case :code.which(module) do
      path when is_list(path) and path != [] ->
        {:ok, path}

      :cover_compiled ->
        case :code.get_object_code(module) do
          {^module, _binary, filename} when is_list(filename) -> {:ok, filename}
          other -> {:error, {:no_beam_file, other}}
        end

      other ->
        {:error, {:no_beam_file, other}}
    end
  end

  @doc """
  Raw 16-byte md5 identifying `module`'s compiled code.

  A loaded module answers `module_info(:md5)`. Under `mix test --cover` the
  loaded module is the cover tool's instrumented recompilation, whose md5
  differs from the on-disk BEAM by construction and from the md5 any other OS
  process (a fresh consumer, an offline replay) computes for the same source.
  Identities that must reproduce across processes -- the court revision, the
  OCEL mapping digest, the validator identity -- therefore use the on-disk
  object code's md5 while the cover instrumentation is what is loaded. A module
  loaded from anywhere else (including a mutant) is identified by its loaded md5.
  """
  @spec md5(module()) :: binary()
  def md5(module) when is_atom(module) do
    with :cover_compiled <- :code.which(module),
         {^module, binary, _file} <- :code.get_object_code(module),
         {:ok, {^module, md5}} <- :beam_lib.md5(binary) do
      md5
    else
      path when is_list(path) ->
        module.module_info(:md5)

      :preloaded ->
        module.module_info(:md5)

      :non_existing ->
        module.module_info(:md5)

      :error ->
        module.module_info(:md5)

      {:error, :beam_lib, _reason} ->
        module.module_info(:md5)

      {:ok, {_other_module, _md5}} ->
        module.module_info(:md5)
    end
  end

  @doc """
  Returns compiled `app` modules that export `fun_name/arity`, cached in
  `:persistent_term` per compiled module list and built single-flight.

  Uses `:prim_file.read_file/1` + `FOR1` atom-table prefiltering for unloaded
  modules so non-matching modules never contend on `:code_server` or
  `:file_server_2`.
  """
  @spec modules_exporting(atom(), atom(), non_neg_integer()) :: [module()]
  def modules_exporting(app, fun_name, arity)
      when is_atom(app) and is_atom(fun_name) and is_integer(arity) and arity >= 0 do
    _ = Application.load(app)
    modules = List.wrap(Application.spec(app, :modules))
    key = {__MODULE__, :modules_exporting, app, fun_name, arity, :erlang.phash2(modules)}

    case :persistent_term.get(key, nil) do
      nil ->
        :global.trans({key, self()}, fn ->
          case :persistent_term.get(key, nil) do
            nil ->
              found = scan_modules_exporting(app, modules, fun_name, arity)
              :persistent_term.put(key, found)
              found

            found ->
              found
          end
        end)

      found ->
        found
    end
  end

  defp scan_modules_exporting(app, modules, fun_name, arity) do
    ebin = Application.app_dir(app, "ebin")
    fun_bin = Atom.to_string(fun_name)
    Enum.filter(modules, &exports_function?(&1, ebin, fun_name, fun_bin, arity))
  end

  defp exports_function?(mod, ebin, fun_name, fun_bin, arity) do
    case :code.is_loaded(mod) do
      {:file, _} ->
        function_exported?(mod, fun_name, arity)

      false ->
        # Uncompressed BEAM files store every exported function name in their
        # uncompressed atom table; skip non-matching modules without loading
        # ~1,250 modules through :code_server or going through :file_server_2.
        beam_path = Path.join(ebin, "#{mod}.beam")

        maybe_match? =
          case :prim_file.read_file(beam_path) do
            {:ok, <<"FOR1", _::binary>> = bin} ->
              :binary.match(bin, fun_bin) != :nomatch

            {:ok, _compressed_or_other} ->
              true

            {:error, _} ->
              true
          end

        maybe_match? and Code.ensure_loaded?(mod) and function_exported?(mod, fun_name, arity)
    end
  end

  @doc """
  Interns every atom `module`'s compiled BEAM names -- its atom table and its
  literal table -- WITHOUT loading or running the module.

  A fresh process that must `binary_to_term(bytes, [:safe])` a term naming atoms
  only a not-to-be-loaded module contains (e.g. a consequence-boundary module)
  calls this first: the atoms are exactly those compiled into the application,
  none attacker-controlled. Compile-time literal maps keep their atoms in the
  `LitT` chunk rather than the atom table, so both are read.
  """
  @spec intern_atoms(module()) :: :ok | {:error, term()}
  def intern_atoms(module) when is_atom(module) do
    with {:ok, path} <- path(module),
         {:ok, {_, [atoms: _]}} <- :beam_lib.chunks(path, [:atoms]),
         {:ok, {_, [{~c"LitT", lit}]}} <- :beam_lib.chunks(path, [~c"LitT"]) do
      intern_literals(lit)
    else
      {:ok, {_, [{~c"LitT", :missing_chunk}]}} -> :ok
      other -> {:error, other}
    end
  end

  @supported_etf_tags [70, 77, 97, 98, 99, 100, 104, 105, 106, 107, 108, 109, 110, 111, 113, 115, 116, 118, 119]

  # The chunk is `<<uncompressed_size::32, table::binary>>`; a zero size means
  # the table is stored uncompressed, otherwise it is zlib-compressed.
  defp intern_literals(<<0::32, table::binary>>), do: intern_table(table)

  defp intern_literals(<<_uncompressed::32, compressed::binary>>) do
    compressed |> :zlib.uncompress() |> intern_table()
  rescue
    error -> {:error, error}
  end

  defp intern_literals(_), do: {:error, :invalid_literal_chunk}

  # Trust boundary: the bytes are literal-table entries read from this
  # application's own compiled BEAM on the local lib path (`:code.which` /
  # `:beam_lib.chunks`). To satisfy fail-closed `binary_to_term(..., [:safe])`
  # without calling `String.to_atom` or `:erlang.binary_to_atom`, we walk each
  # ETF entry structurally, intern unique atoms via an in-memory `FOR1/BEAM/AtU8`
  # chunk through `:beam_lib.chunks/2`, and then decode with `[:safe]`.
  defp intern_table(<<count::32, rest::binary>>) do
    with {:ok, atom_set, terms} <- collect_literal_terms(count, rest, MapSet.new(), []),
         :ok <- intern_atom_binaries(atom_set) do
      Enum.each(terms, fn term ->
        _ = :erlang.binary_to_term(term, [:safe])
      end)

      :ok
    end
  rescue
    error -> {:error, error}
  end

  defp intern_table(_), do: {:error, :invalid_literal_table}

  defp collect_literal_terms(0, _, atom_set, terms), do: {:ok, atom_set, Enum.reverse(terms)}

  defp collect_literal_terms(n, <<size::32, term::binary-size(size), rest::binary>>, atom_set, terms)
       when n > 0 do
    case collect_etf_atoms(term, atom_set) do
      {:ok, next_atom_set} ->
        collect_literal_terms(n - 1, rest, next_atom_set, [term | terms])

      {:error, _} = err ->
        err
    end
  end

  defp collect_literal_terms(_n, _rest, _atom_set, _terms), do: {:error, :invalid_literal_table}

  defp collect_etf_atoms(<<131, 80, uncompressed_size::32, compressed::binary>>, acc) do
    uncompressed = :zlib.uncompress(compressed)

    if byte_size(uncompressed) == uncompressed_size do
      case decode_etf_term(uncompressed, acc) do
        {:ok, <<>>, next_acc} -> {:ok, next_acc}
        {:ok, _trailing, _next_acc} -> {:error, :invalid_etf}
        {:error, _} = err -> err
      end
    else
      {:error, :invalid_etf}
    end
  rescue
    _ -> {:error, :invalid_etf}
  end

  defp collect_etf_atoms(<<131, payload::binary>>, acc) do
    case decode_etf_term(payload, acc) do
      {:ok, <<>>, next_acc} -> {:ok, next_acc}
      {:ok, _trailing, _next_acc} -> {:error, :invalid_etf}
      {:error, _} = err -> err
    end
  end

  defp collect_etf_atoms(_other, _acc), do: {:error, :invalid_etf}

  defp decode_etf_term(<<70, _float::binary-size(8), rest::binary>>, acc), do: {:ok, rest, acc}

  defp decode_etf_term(<<77, len::32, _bits::8, _data::binary-size(len), rest::binary>>, acc),
    do: {:ok, rest, acc}

  defp decode_etf_term(<<97, _val::8, rest::binary>>, acc), do: {:ok, rest, acc}
  defp decode_etf_term(<<98, _val::32-signed, rest::binary>>, acc), do: {:ok, rest, acc}
  defp decode_etf_term(<<99, _float::binary-size(31), rest::binary>>, acc), do: {:ok, rest, acc}

  defp decode_etf_term(<<100, len::16, bytes::binary-size(len), rest::binary>>, acc),
    do: put_latin1_atom(bytes, rest, acc)

  defp decode_etf_term(<<104, arity::8, rest::binary>>, acc),
    do: decode_etf_terms(arity, rest, acc)

  defp decode_etf_term(<<105, arity::32, rest::binary>>, acc),
    do: decode_etf_terms(arity, rest, acc)

  defp decode_etf_term(<<106, rest::binary>>, acc), do: {:ok, rest, acc}

  defp decode_etf_term(<<107, len::16, _chars::binary-size(len), rest::binary>>, acc),
    do: {:ok, rest, acc}

  defp decode_etf_term(<<108, len::32, rest::binary>>, acc),
    do: decode_etf_terms(len + 1, rest, acc)

  defp decode_etf_term(<<109, len::32, _data::binary-size(len), rest::binary>>, acc),
    do: {:ok, rest, acc}

  defp decode_etf_term(<<110, n::8, _sign::8, _digits::binary-size(n), rest::binary>>, acc),
    do: {:ok, rest, acc}

  defp decode_etf_term(<<111, n::32, _sign::8, _digits::binary-size(n), rest::binary>>, acc),
    do: {:ok, rest, acc}

  defp decode_etf_term(<<113, rest::binary>>, acc), do: decode_etf_terms(3, rest, acc)

  defp decode_etf_term(<<115, len::8, bytes::binary-size(len), rest::binary>>, acc),
    do: put_latin1_atom(bytes, rest, acc)

  defp decode_etf_term(<<116, arity::32, rest::binary>>, acc),
    do: decode_etf_terms(arity * 2, rest, acc)

  defp decode_etf_term(<<118, len::16, bytes::binary-size(len), rest::binary>>, acc),
    do: put_utf8_atom(bytes, rest, acc)

  defp decode_etf_term(<<119, len::8, bytes::binary-size(len), rest::binary>>, acc),
    do: put_utf8_atom(bytes, rest, acc)

  defp decode_etf_term(<<tag, _::binary>>, _acc) when tag not in @supported_etf_tags do
    {:error, {:unsupported_etf_tag, tag}}
  end

  defp decode_etf_term(_truncated_or_empty, _acc), do: {:error, :invalid_etf}

  defp decode_etf_terms(0, rest, acc), do: {:ok, rest, acc}

  defp decode_etf_terms(n, bin, acc) when n > 0 do
    case decode_etf_term(bin, acc) do
      {:ok, rest, next_acc} -> decode_etf_terms(n - 1, rest, next_acc)
      {:error, _} = err -> err
    end
  end

  defp put_latin1_atom(bytes, rest, acc) do
    case :unicode.characters_to_binary(bytes, :latin1, :utf8) do
      utf8 when is_binary(utf8) -> put_utf8_atom(utf8, rest, acc)
      _ -> {:error, :invalid_atom_encoding}
    end
  end

  defp put_utf8_atom(bytes, rest, acc) do
    cond do
      byte_size(bytes) > 255 -> {:error, :atom_too_long}
      not String.valid?(bytes) -> {:error, :invalid_atom_encoding}
      true -> {:ok, rest, MapSet.put(acc, bytes)}
    end
  end

  defp intern_atom_binaries(atom_set) do
    if MapSet.size(atom_set) == 0 do
      :ok
    else
      atoms =
        case MapSet.to_list(atom_set) do
          ["" | _] = list -> ["ok" | List.delete(list, "ok")]
          list -> list
        end

      count = length(atoms)

      entries =
        IO.iodata_to_binary(
          Enum.map(atoms, fn atom -> <<byte_size(atom)::8, atom::binary>> end)
        )

      chunk_payload = <<count::32-signed, entries::binary>>
      chunk_size = byte_size(chunk_payload)
      pad_bytes = rem(4 - rem(chunk_size, 4), 4)
      chunk = <<"AtU8", chunk_size::32, chunk_payload::binary, 0::size(pad_bytes * 8)>>
      form_size = 4 + byte_size(chunk)
      beam_bin = <<"FOR1", form_size::32, "BEAM", chunk::binary>>

      case :beam_lib.chunks(beam_bin, [:atoms]) do
        {:ok, {_, [atoms: _]}} -> :ok
        other -> {:error, other}
      end
    end
  end
end
