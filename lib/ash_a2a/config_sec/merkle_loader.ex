# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.ConfigSec.MerkleLoader do
  @moduledoc """
  RFC-CONFIGSEC-0001 (`WAVE_R2` R2-C2) zero-disk projected-config & SHA-512
  Merkle DAG loader.

  Eliminates trusted on-disk mutable configs (`revops-fm-limiter.toml`,
  `compliance.toml`, and runtime manifests) by:
    1. Refusing any ambient `.env` override or unsealed sidecar path fail-closed
       (`{:error, :configsec_ambient_bypass_refused}`);
    2. Invoking boot-time `ggen check seal --manifest <path>` on every declared
       manifest (`{:error, :"0xE811"}` on any byte drift);
    3. Computing canonical RFC 6920 `ni:///sha-512;` leaf digests and a
       deterministic pairwise SHA-512 Merkle root (`SHA-512-CHAIN-PHASE0`
       honest Horizon H2 software root until hardware HSM custody lands) and
       verifying exact root equality (`{:error, :"0xE811"}` on broken links);
    4. Holding parsed configuration strictly in RAM (`disk_octets_written: 0`).

  Purity & zero-disk contract: zero file writes anywhere in this module, zero
  sleeps, zero Ash signals, exact integer metrics only.
  """

  @moduledoc since: "26.12.16"

  alias AshA2A.Genesis.DigestCanon

  @default_ggen "/Users/sac/.local/bin/ggen"
  @horizon_root_mode "SHA-512-CHAIN-PHASE0"

  @type manifest_entry :: %{
          required(:name) => String.t(),
          required(:path) => String.t(),
          required(:leaf_ni) => DigestCanon.ni_digest(),
          required(:body_bytes) => non_neg_integer()
        }

  @type loaded_config :: %{
          required(:merkle_root_ni) => DigestCanon.ni_digest(),
          required(:horizon_root_mode) => String.t(),
          required(:disk_octets_written) => 0,
          required(:entries) => [manifest_entry()]
        }

  @doc """
  Computes the deterministic SHA-512 Merkle root (`ni:///sha-512;...`) over a
  non-empty list of `{name, leaf_ni}` pairs (sorted by `name`).
  """
  @spec compute_merkle_root([{String.t(), DigestCanon.ni_digest()}]) ::
          {:ok, DigestCanon.ni_digest()} | {:error, :"0xE811"}
  def compute_merkle_root([]), do: {:error, :"0xE811"}

  def compute_merkle_root(pairs) when is_list(pairs) do
    sorted = Enum.sort_by(pairs, &elem(&1, 0))

    raw_leaves =
      Enum.reduce_while(sorted, {:ok, []}, fn {name, leaf_ni}, {:ok, acc} ->
        case DigestCanon.decode(leaf_ni) do
          {:ok, raw} when is_binary(name) ->
            leaf_hash = :crypto.hash(:sha512, "leaf|" <> name <> "|" <> raw)
            {:cont, {:ok, [leaf_hash | acc]}}

          _ ->
            {:halt, {:error, :"0xE811"}}
        end
      end)

    case raw_leaves do
      {:ok, leaves_rev} ->
        root_raw = merkle_fold(Enum.reverse(leaves_rev))
        {:ok, root_ni} = DigestCanon.encode_canon(root_raw)
        {:ok, root_ni}

      {:error, _} = err ->
        err
    end
  end

  def compute_merkle_root(_), do: {:error, :"0xE811"}

  @doc """
  Loads and verifies projected config manifests in RAM with zero disk writes.

  Options:
    * `:ggen_bin` — path to `ggen` binary (default `#{@default_ggen}`)
    * `:expected_root_ni` — optional pinned Horizon H2 `ni:///sha-512;` Merkle root
    * `:expected_leaves` — optional `%{name => leaf_ni}` map; any mismatch halts `0xE811`
    * `:ambient_env` — ambient env map; non-empty map refuses `:configsec_ambient_bypass_refused`
    * `:sidecar_paths` — unsealed sidecar paths; non-empty list refuses `:configsec_ambient_bypass_refused`
  """
  @spec load_verified([String.t()], keyword()) ::
          {:ok, loaded_config()}
          | {:error, :"0xE811"}
          | {:error, :configsec_ambient_bypass_refused}
  def load_verified(manifest_paths, opts \\ [])

  def load_verified(manifest_paths, opts)
      when is_list(manifest_paths) and manifest_paths != [] and is_list(opts) do
    ambient_env = Keyword.get(opts, :ambient_env, %{})
    sidecar_paths = Keyword.get(opts, :sidecar_paths, [])
    ggen_bin = Keyword.get(opts, :ggen_bin, @default_ggen)
    expected_root_ni = Keyword.get(opts, :expected_root_ni)
    expected_leaves = Keyword.get(opts, :expected_leaves)

    with :ok <- check_no_ambient_bypass(ambient_env, sidecar_paths),
         {:ok, entries} <- verify_and_read_all(manifest_paths, ggen_bin),
         :ok <- check_expected_leaves(entries, expected_leaves),
         {:ok, root_ni} <-
           compute_merkle_root(Enum.map(entries, &{&1.name, &1.leaf_ni})),
         :ok <- check_expected_root(root_ni, expected_root_ni) do
      {:ok,
       %{
         merkle_root_ni: root_ni,
         horizon_root_mode: @horizon_root_mode,
         disk_octets_written: 0,
         entries: entries
       }}
    end
  end

  def load_verified(_paths, _opts), do: {:error, :"0xE811"}

  # ---- internal helpers (pure + read-only boot seal verify) -------------------

  defp check_no_ambient_bypass(ambient_env, sidecar_paths) do
    cond do
      is_map(ambient_env) and map_size(ambient_env) > 0 ->
        {:error, :configsec_ambient_bypass_refused}

      not is_map(ambient_env) ->
        {:error, :configsec_ambient_bypass_refused}

      is_list(sidecar_paths) and sidecar_paths != [] ->
        {:error, :configsec_ambient_bypass_refused}

      not is_list(sidecar_paths) ->
        {:error, :configsec_ambient_bypass_refused}

      true ->
        :ok
    end
  end

  defp verify_and_read_all(paths, ggen_bin) do
    if not is_binary(ggen_bin) or not File.regular?(ggen_bin) do
      {:error, :"0xE811"}
    else
      paths
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn path, {:ok, acc} ->
        case verify_one(path, ggen_bin) do
          {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        {:error, _} = err -> err
      end
    end
  end

  defp verify_one(path, ggen_bin) when is_binary(path) do
    with true <- File.regular?(path),
         {:ok, bytes} <- File.read(path),
         {out, 0} <-
           System.cmd(ggen_bin, ["check", "seal", "--manifest", path], stderr_to_stdout: true),
         true <- String.contains?(out, "SEAL_CHECK_OK"),
         {:ok, leaf_ni} <- DigestCanon.encode_canon(:crypto.hash(:sha512, bytes)) do
      {:ok,
       %{
         name: Path.basename(path),
         path: path,
         leaf_ni: leaf_ni,
         body_bytes: byte_size(bytes)
       }}
    else
      false ->
        {:error, :"0xE811"}

      {:error, reason} when is_atom(reason) ->
        {:error, :"0xE811"}

      {_out, exit_code} when is_integer(exit_code) and exit_code != 0 ->
        {:error, :"0xE811"}

      {:error, {:malformed_digest, _raw}} ->
        {:error, :"0xE811"}

      {:error, {:digest_byte_size, _other}} ->
        {:error, :"0xE811"}
    end
  end

  defp verify_one(_path, _ggen_bin), do: {:error, :"0xE811"}

  defp check_expected_leaves(_entries, nil), do: :ok

  defp check_expected_leaves(entries, expected) when is_map(expected) do
    ok? =
      Enum.all?(entries, fn %{name: name, leaf_ni: leaf_ni} ->
        case Map.fetch(expected, name) do
          {:ok, ^leaf_ni} -> true
          _ -> false
        end
      end) and map_size(expected) == length(entries)

    if ok?, do: :ok, else: {:error, :"0xE811"}
  end

  defp check_expected_leaves(_entries, _other), do: {:error, :"0xE811"}

  defp check_expected_root(_root_ni, nil), do: :ok
  defp check_expected_root(root_ni, root_ni), do: :ok
  defp check_expected_root(_root_ni, _other), do: {:error, :"0xE811"}

  defp merkle_fold([single]), do: single

  defp merkle_fold(level) do
    next =
      level
      |> Enum.chunk_every(2)
      |> Enum.map(fn
        [left, right] -> :crypto.hash(:sha512, "node|" <> left <> "|" <> right)
        [only] -> :crypto.hash(:sha512, "node|" <> only <> "|" <> only)
      end)

    merkle_fold(next)
  end
end
