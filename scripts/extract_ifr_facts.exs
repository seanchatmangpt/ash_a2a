#!/usr/bin/env elixir
# Zero-dependency AST & call-graph extractor for ~/ash_a2a.
# Emits:
#   1. ontologies/ifr/extracted_facts.nq (public-ontology N-Quads, zero private HTTP IRIs)
#   2. ontologies/ifr/extracted_facts.dl (Stratified Datalog EDB facts for ifr_chicago_purge.dl)
#
# Run from ~/ash_a2a (or pass a scratch root as the first argument):
#   export PATH="$HOME/.asdf/shims:$PATH"
#   elixir scripts/extract_ifr_facts.exs [ROOT]

defmodule AshA2A.IfrExtractor do
  @moduledoc false

  # RFC 9562 URL namespace UUID for deterministic UUIDv5 Anchor Nodes
  @uuid_ns_url <<0x6B, 0xA7, 0xB8, 0x11, 0x9D, 0xAD, 0x11, 0xD1, 0x80, 0xB4, 0x00, 0xC0, 0x4F,
                 0xD4, 0x30, 0xC8>>

  # Strictly public standard prefixes ONLY (zero private HTTP/HTTPS namespaces)
  @allowed_public_prefixes [
    "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
    "http://www.w3.org/2000/01/rdf-schema#",
    "http://www.w3.org/2001/XMLSchema#",
    "http://purl.org/dc/terms/",
    "http://www.w3.org/ns/prov#",
    "http://purl.org/net/p-plan#",
    "http://www.w3.org/ns/odrl/2/",
    "http://www.w3.org/ns/earl#",
    "http://spdx.org/rdf/terms#",
    "http://qudt.org/schema/qudt/"
  ]

  @rdf_type "http://www.w3.org/1999/02/22-rdf-syntax-ns#type"
  @rdfs_label "http://www.w3.org/2000/01/rdf-schema#label"
  @dcterms_id "http://purl.org/dc/terms/identifier"
  @prov_entity "http://www.w3.org/ns/prov#Entity"
  @prov_used "http://www.w3.org/ns/prov#used"
  @pplan_step "http://purl.org/net/p-plan#Step"
  @earl_test_case "http://www.w3.org/ns/earl#TestCase"
  @earl_assertion "http://www.w3.org/ns/earl#Assertion"
  @earl_subject "http://www.w3.org/ns/earl#subject"
  @earl_outcome "http://www.w3.org/ns/earl#outcome"
  @earl_failed "http://www.w3.org/ns/earl#failed"
  @earl_untested "http://www.w3.org/ns/earl#untested"
  @odrl_prohibition "http://www.w3.org/ns/odrl/2/Prohibition"
  @spdx_checksum "http://spdx.org/rdf/terms#checksumValue"
  @qudt_value "http://qudt.org/schema/qudt/numericValue"
  @xsd_integer "http://www.w3.org/2001/XMLSchema#integer"

  @graph_obs "urn:uuid:00000000-0000-4000-8000-00000000a001"
  @graph_policy "urn:uuid:00000000-0000-4000-8000-00000000a002"

  @forbidden_mocks MapSet.new(["Mox", "Mimic", "Meck", "Patch", "Hammox", ":meck"])
  @forbidden_signal_mods MapSet.new(["Ash.Notifier.PubSub", "Ash.Notifier"])
  @forbidden_sleeps MapSet.new([{"Process", "sleep"}, {":timer", "sleep"}])

  # Public protocol membrane module patterns (black-box entry points)
  @membrane_markers [
    "CommandBus",
    "AgentCard",
    "CalBus",
    "Router",
    "Plug",
    "Endpoint",
    "Transport",
    "Skill",
    "TaskStore",
    "HddlCli",
    "GraphLaw",
    "Affidavit",
    "Application"
  ]

  def run(root \\ File.cwd!()) do
    out_dir = Path.join(root, "ontologies/ifr")
    File.mkdir_p!(out_dir)

    lib_files = root |> Path.join("lib/**/*.ex") |> Path.wildcard() |> Enum.sort()
    test_files = root |> Path.join("test/**/*_test.exs") |> Path.wildcard() |> Enum.sort()

    support_files =
      (Path.wildcard(Path.join(root, "test/support/**/*.{ex,exs}")) ++
         Path.wildcard(Path.join(root, "test/test_helper.exs")))
      |> Enum.uniq()
      |> Enum.sort()

    popcorn_paths = extract_popcorn_paths(Path.join(root, "mix.exs"))

    lib_records = Enum.map(lib_files, &analyze_file(root, &1, :lib, popcorn_paths))
    test_records = Enum.map(test_files, &analyze_file(root, &1, :test, popcorn_paths))
    support_records = Enum.map(support_files, &analyze_file(root, &1, :support, popcorn_paths))

    first_party_mods =
      lib_records
      |> Enum.flat_map(& &1.defined_modules)
      |> MapSet.new()

    {quads, dl_facts} = build_outputs(lib_records, test_records ++ support_records, first_party_mods)

    # Self-audit: fail closed if any non-public HTTP/HTTPS IRI appears in N-Quads
    verify_zero_private_http_iris!(quads)

    nq_body = Enum.join(quads, "\n") <> "\n"
    dl_body = Enum.join(dl_facts, "\n") <> "\n"

    nq_path = Path.join(out_dir, "extracted_facts.nq")
    dl_path = Path.join(out_dir, "extracted_facts.dl")

    File.write!(nq_path, nq_body)
    File.write!(dl_path, dl_body)

    nq_sha512 = sha512_hex(nq_body)
    dl_sha512 = sha512_hex(dl_body)

    IO.puts("IFR_EXTRACT_PASS")
    IO.puts("lib_files = #{length(lib_records)}")
    IO.puts("test_files = #{length(test_records)}")
    IO.puts("support_files = #{length(support_records)}")
    IO.puts("popcorn_paths_detected = #{MapSet.size(popcorn_paths)}")
    IO.puts("nquads_count = #{length(quads)}")
    IO.puts("nquads_path = #{Path.relative_to(nq_path, root)}")
    IO.puts("nquads_sha512 = sha512:#{nq_sha512}")
    IO.puts("datalog_facts_count = #{length(dl_facts)}")
    IO.puts("datalog_path = #{Path.relative_to(dl_path, root)}")
    IO.puts("datalog_sha512 = sha512:#{dl_sha512}")
  end

  # -- File & AST Analysis --

  defp new_acc(rel_path, kind, digest, popcorn_paths, parse_error) do
    %{
      rel_path: rel_path,
      kind: kind,
      sha512: digest,
      parse_error: parse_error,
      popcorn_included: MapSet.member?(popcorn_paths, rel_path),
      defined_modules: [],
      aliases: %{},
      calls_mod: MapSet.new(),
      calls_fun: MapSet.new(),
      has_skip_or_exclude: false,
      static_skip: false,
      conditional_skip: false,
      hand_rolled: [],
      mutates_env: false,
      refusals: MapSet.new(),
      has_red_witness: false,
      assertion_count: 0,
      non_vacuous_assertions: 0,
      signals_hit: false
    }
  end

  defp analyze_file(root, abs_path, kind, popcorn_paths) do
    rel_path = Path.relative_to(abs_path, root)
    source = File.read!(abs_path)
    digest = sha512_hex(source)

    case Code.string_to_quoted(source, file: rel_path, columns: true) do
      {:ok, ast} ->
        final = walk_ast(ast, new_acc(rel_path, kind, digest, popcorn_paths, nil))
        %{final | defined_modules: Enum.reverse(final.defined_modules)}

      {:error, reason} ->
        new_acc(rel_path, kind, digest, popcorn_paths, inspect(reason))
    end
  end

  defp walk_ast(ast, acc) do
    {_ast, final_acc} =
      Macro.prewalk(ast, acc, fn node, state ->
        {node, inspect_node(node, state)}
      end)

    final_acc
  end

  defp inspect_node({:defmodule, _, [{:__aliases__, _, parts} | _]}, st) do
    mod_name = Enum.map_join(parts, ".", &ps/1)

    double? = Regex.match?(~r/(Fake|Stub|Mock|Dummy)/, mod_name)

    %{
      st
      | defined_modules: [mod_name | st.defined_modules],
        hand_rolled: if(double?, do: [mod_name | st.hand_rolled], else: st.hand_rolled)
    }
  end

  # Track `alias Foo.Bar` and `alias Foo.Bar, as: Baz`
  defp inspect_node({:alias, _, [{:__aliases__, _, parts}]}, st) do
    full = Enum.map_join(parts, ".", &ps/1)
    short = parts |> List.last() |> ps()
    %{st | aliases: Map.put(st.aliases, short, full)}
  end

  defp inspect_node({:alias, _, [{:__aliases__, _, parts}, opts]}, st) when is_list(opts) do
    full = Enum.map_join(parts, ".", &ps/1)

    short =
      case Keyword.get(opts, :as) do
        {:__aliases__, _, [as_atom]} -> ps(as_atom)
        _ -> parts |> List.last() |> ps()
      end

    %{st | aliases: Map.put(st.aliases, short, full)}
  end

  # Track `alias Foo.{Bar, Baz}`
  defp inspect_node(
         {:alias, _, [{{:., _, [{:__aliases__, _, prefix}, :{}]}, _, children}]},
         st
       ) do
    prefix_str = Enum.map_join(prefix, ".", &ps/1)

    Enum.reduce(children, st, fn
      {:__aliases__, _, child_parts}, acc ->
        child_str = Enum.map_join(child_parts, ".", &ps/1)
        short = child_parts |> List.last() |> ps()
        %{acc | aliases: Map.put(acc.aliases, short, "#{prefix_str}.#{child_str}")}

      _, acc ->
        acc
    end)
  end

  # Track `use` / `import` / `require` module edges
  defp inspect_node({directive, _, [{:__aliases__, _, parts} | _]}, st)
       when directive in [:use, :import, :require] do
    mod = resolve_mod(parts, st.aliases)
    record_mod_call(st, mod)
  end

  # Track remote Elixir module calls: `Mod.fun(...)`
  defp inspect_node({{:., _, [{:__aliases__, _, parts}, fun]}, _, _args}, st)
       when is_atom(fun) do
    mod = resolve_mod(parts, st.aliases)
    fun_str = Atom.to_string(fun)

    st
    |> record_mod_call(mod)
    |> note_env_mutation(mod, fun_str)
    |> Map.update!(:calls_fun, &MapSet.put(&1, {mod, fun_str}))
  end

  # Track Erlang module calls: `:timer.sleep(...)`, `:meck.new(...)`
  defp inspect_node({{:., _, [mod_atom, fun]}, _, _args}, st)
       when is_atom(mod_atom) and is_atom(fun) do
    mod = ":#{Atom.to_string(mod_atom)}"
    fun_str = Atom.to_string(fun)

    st
    |> record_mod_call(mod)
    |> Map.update!(:calls_fun, &MapSet.put(&1, {mod, fun_str}))
  end

  # Detect `@tag :skip` / `@moduletag :skip` (static) and `skip: @var` (conditional)
  defp inspect_node({:@, _, [{tag_attr, _, [val]}]}, st)
       when tag_attr in [:tag, :moduletag] do
    case skip_kind(val) do
      :none -> st
      :static -> %{st | has_skip_or_exclude: true, static_skip: true}
      :conditional -> %{st | has_skip_or_exclude: true, conditional_skip: true}
    end
  end

  # Detect assertions and Red Witness negative-control markers in test files
  defp inspect_node({assert_kind, _, args} = expr, %{kind: :test} = st)
       when assert_kind in [:assert, :refute, :assert_raise, :assert_receive] do
    expr_str = Macro.to_string(expr)

    red_witness? =
      assert_kind in [:refute, :assert_raise] or
        String.contains?(expr_str, "{:error,") or
        String.contains?(expr_str, "{:refusal,") or
        String.contains?(expr_str, "cas_conflict_412") or
        String.contains?(expr_str, "0xE") or
        String.contains?(expr_str, "REFUSE_")

    vacuous? =
      assert_kind == :assert and
        (expr_str == "assert :ok" or
           String.starts_with?(expr_str, "assert Code.ensure_loaded?") or
           String.starts_with?(expr_str, "assert is_map("))

    _ = args

    %{
      st
      | refusals: MapSet.union(st.refusals, refusal_tokens(expr_str)),
        assertion_count: st.assertion_count + 1,
        non_vacuous_assertions: st.non_vacuous_assertions + if(vacuous?, do: 0, else: 1),
        has_red_witness: st.has_red_witness or red_witness?
    }
  end

  # Detect Ash signal references in AST
  defp inspect_node({:signals, _, _}, st), do: %{st | signals_hit: true}
  defp inspect_node(_other, st), do: st

  # Alias parts are atoms, or AST nodes such as `__MODULE__` / dynamic segments.
  defp ps(part) when is_atom(part), do: Atom.to_string(part)
  defp ps({name, _, _}) when is_atom(name), do: Atom.to_string(name)
  defp ps(_other), do: "_dynamic"

  @refusal_regexes [
    ~r/\{:error,\s*:(\w+)/,
    ~r/\{:error,\s*\{:(\w+)/,
    ~r/\{:refus\w*,\s*:(\w+)/,
    ~r/(?:code|reason):\s*:(\w+)/,
    ~r/(0xE[0-9A-Fa-f]+)/,
    ~r/(REFUSE_\w+)/
  ]

  defp refusal_tokens(expr_str) do
    @refusal_regexes
    |> Enum.flat_map(fn re -> Regex.scan(re, expr_str) |> Enum.map(fn [_, t] -> t end) end)
    |> MapSet.new()
  end

  defp skip_kind(:skip), do: :static

  defp skip_kind(kw) when is_list(kw) do
    case Keyword.fetch(kw, :skip) do
      {:ok, {:@, _, _}} -> :conditional
      {:ok, {name, _, ctx}} when is_atom(name) and is_atom(ctx) -> :conditional
      {:ok, _} -> :static
      :error -> :none
    end
  end

  defp skip_kind(_), do: :none

  defp note_env_mutation(st, "Application", fun) when fun in ["put_env", "delete_env"],
    do: %{st | mutates_env: true}

  defp note_env_mutation(st, _mod, _fun), do: st

  defp resolve_mod([first | rest], aliases) do
    first_str = ps(first)
    expanded_first = Map.get(aliases, first_str, first_str)

    case rest do
      [] -> expanded_first
      _ -> expanded_first <> "." <> Enum.map_join(rest, ".", &ps/1)
    end
  end

  defp record_mod_call(st, mod) do
    signals_hit =
      st.signals_hit or
        MapSet.member?(@forbidden_signal_mods, mod) or
        String.contains?(mod, "Ash.Notifier")

    %{st | calls_mod: MapSet.put(st.calls_mod, mod), signals_hit: signals_hit}
  end

  # Extract explicit string paths from `elixirc_paths` / `fmam_popcorn?` in mix.exs
  defp extract_popcorn_paths(mix_path) do
    if File.exists?(mix_path) do
      source = File.read!(mix_path)

      Regex.scan(~r/"(lib\/[^"]+\.ex)"/, source)
      |> Enum.map(fn [_, path] -> path end)
      |> MapSet.new()
    else
      MapSet.new()
    end
  end

  # -- Emit Canonical N-Quads & Datalog EDB Facts --

  defp build_outputs(lib_records, test_records, first_party_mods) do
    all_records = lib_records ++ test_records

    # Base Datalog policy vocabulary facts
    base_dl =
      Enum.map(@forbidden_mocks, fn m -> ~s[forbidden_mock_mod("#{escape_dl(m)}").] end) ++
        Enum.map(@forbidden_sleeps, fn {m, f} ->
          ~s[forbidden_sleep("#{escape_dl(m)}", "#{escape_dl(f)}").]
        end) ++
        Enum.map(@forbidden_signal_mods, fn m -> ~s[forbidden_signal_mod("#{escape_dl(m)}").] end)

    {quads, dl_list} =
      Enum.reduce(all_records, {[], base_dl}, fn rec, {q_acc, d_acc} ->
        node_urn = uuid5_urn("file:" <> rec.rel_path)

        ni_uri =
          "ni:///sha-512;#{Base.url_encode64(Base.decode16!(rec.sha512, case: :lower), padding: false)}"

        file_quads = [
          nq_iri(node_urn, @rdf_type, @prov_entity, @graph_obs),
          nq_lit(node_urn, @dcterms_id, rec.rel_path, @graph_obs),
          nq_lit(node_urn, @spdx_checksum, rec.sha512, @graph_obs),
          nq_iri(node_urn, @prov_used, ni_uri, @graph_obs)
        ]

        # Per-record type & structural facts
        {extra_q, extra_d} =
          case rec.kind do
            :lib -> build_lib_facts(rec, node_urn, first_party_mods)
            :test -> build_test_facts(rec, node_urn)
            :support -> build_support_facts(rec, node_urn)
          end

        {file_quads ++ extra_q ++ q_acc, extra_d ++ d_acc}
      end)

    {quads |> Enum.uniq() |> Enum.sort(), dl_list |> Enum.uniq() |> Enum.sort()}
  end

  defp build_lib_facts(rec, node_urn, first_party_mods) do
    mod_quads_and_dl =
      Enum.flat_map(rec.defined_modules, fn mod ->
        mod_urn = uuid5_urn("mod:" <> mod)

        q = [
          nq_iri(mod_urn, @rdf_type, @pplan_step, @graph_obs),
          nq_lit(mod_urn, @rdfs_label, mod, @graph_obs),
          nq_iri(mod_urn, @prov_used, node_urn, @graph_obs)
        ]

        d =
          []
          |> maybe_add(rec.popcorn_included, ~s[popcorn_included("#{escape_dl(mod)}").])
          |> maybe_add(public_membrane?(mod), ~s[public_membrane("#{escape_dl(mod)}").])
          |> maybe_add(
            String.contains?(mod, "CommandBus"),
            ~s[command_bus_gate("#{escape_dl(mod)}").]
          )
          |> maybe_add(
            String.contains?(mod, "PPlan") or String.contains?(mod, "Pplan"),
            ~s[pplan_entry("#{escape_dl(mod)}").]
          )
          |> maybe_add(true, ~s[not_stdlib_or_dep("#{escape_dl(mod)}").])

        call_d =
          Enum.map(rec.calls_mod, fn callee ->
            ~s[calls_mod("#{escape_dl(mod)}", "#{escape_dl(callee)}").]
          end)

        call_q =
          Enum.map(rec.calls_mod, fn callee ->
            nq_iri(mod_urn, @prov_used, uuid5_urn("mod:" <> callee), @graph_obs)
          end)

        sig_q =
          if rec.signals_hit do
            [nq_iri(mod_urn, @rdf_type, @odrl_prohibition, @graph_policy)]
          else
            []
          end

        _ = first_party_mods
        [{q ++ call_q ++ sig_q, d ++ call_d}]
      end)

    Enum.reduce(mod_quads_and_dl, {[], []}, fn {q, d}, {qa, da} -> {q ++ qa, d ++ da} end)
  end

  defp build_test_facts(rec, node_urn) do
    vacuous? = rec.assertion_count == 0 or rec.non_vacuous_assertions == 0
    id = escape_dl(rec.rel_path)

    q =
      [
        nq_iri(node_urn, @rdf_type, @earl_test_case, @graph_obs),
        nq_iri(node_urn, @rdf_type, @earl_assertion, @graph_obs),
        nq_iri(node_urn, @earl_subject, node_urn, @graph_obs),
        nq_typed_lit(
          node_urn,
          @qudt_value,
          Integer.to_string(rec.assertion_count),
          @xsd_integer,
          @graph_obs
        )
      ]
      |> maybe_add(
        rec.parse_error != nil,
        nq_iri(node_urn, @earl_outcome, @earl_failed, @graph_policy)
      )
      |> maybe_add(vacuous?, nq_iri(node_urn, @earl_outcome, @earl_untested, @graph_policy))
      |> Kernel.++(
        Enum.map(rec.calls_mod, fn callee ->
          nq_iri(node_urn, @prov_used, uuid5_urn("mod:" <> callee), @graph_obs)
        end)
      )

    d =
      [~s[test_file("#{id}").], ~s[assertion_count("#{id}", #{rec.assertion_count}).]]
      |> maybe_add(rec.static_skip, ~s[static_skip("#{id}").])
      |> maybe_add(rec.conditional_skip, ~s[conditional_skip("#{id}").])
      |> maybe_add(rec.mutates_env, ~s[mutates_global_env("#{id}").])
      |> Kernel.++(Enum.map(rec.hand_rolled, fn m -> ~s[hand_rolled_double("#{escape_dl(m)}").] end))
      |> Kernel.++(
        Enum.map(rec.refusals, fn t -> ~s[asserted_refusal("#{id}", "#{escape_dl(t)}").] end)
      )
      |> Kernel.++(timing_facts(rec, id))
      |> maybe_add(rec.has_red_witness, ~s[has_red_witness("#{id}").])
      |> maybe_add(rec.has_skip_or_exclude, ~s[has_skip_or_exclude("#{id}").])
      |> maybe_add(vacuous?, ~s[vacuous_assertion_only("#{id}").])
      |> Kernel.++(
        Enum.map(rec.calls_mod, fn callee ->
          ~s[calls_mod("#{id}", "#{escape_dl(callee)}").]
        end)
      )
      |> Kernel.++(
        Enum.map(rec.calls_fun, fn {mod, fun} ->
          ~s[calls_fun("#{id}", "#{escape_dl(mod)}", "#{escape_dl(fun)}").]
        end)
      )

    {q, d}
  end

  @timing_prims MapSet.new([
                  {"Process", "sleep"},
                  {":timer", "sleep"},
                  {"Task", "yield"},
                  {":erlang", "yield"}
                ])

  defp timing_facts(rec, id) do
    for {m, f} <- rec.calls_fun, MapSet.member?(@timing_prims, {m, f}) do
      ~s[timing_primitive("#{id}", "#{escape_dl(m)}", "#{escape_dl(f)}").]
    end
  end

  defp build_support_facts(rec, node_urn) do
    id = escape_dl(rec.rel_path)

    q = [nq_iri(node_urn, @rdf_type, @pplan_step, @graph_obs)]

    d =
      [~s[support_file("#{id}").]]
      |> maybe_add(rec.mutates_env, ~s[mutates_global_env("#{id}").])
      |> Kernel.++(
        Enum.map(rec.defined_modules, fn m -> ~s[support_defines("#{id}", "#{escape_dl(m)}").] end)
      )
      |> Kernel.++(Enum.map(rec.hand_rolled, fn m -> ~s[hand_rolled_double("#{escape_dl(m)}").] end))
      |> Kernel.++(timing_facts(rec, id))
      |> Kernel.++(
        Enum.map(rec.calls_mod, fn callee -> ~s[calls_mod("#{id}", "#{escape_dl(callee)}").] end)
      )

    {q, d}
  end

  defp public_membrane?(mod) do
    Enum.any?(@membrane_markers, &String.contains?(mod, &1))
  end

  # -- Fail-Closed Public Namespace Self-Check --

  defp verify_zero_private_http_iris!(quads) do
    bad =
      quads
      |> Enum.flat_map(fn line ->
        Regex.scan(~r/<(https?:\/\/[^>]+)>/, line)
        |> Enum.map(fn [_, uri] -> uri end)
      end)
      |> Enum.uniq()
      |> Enum.reject(fn uri ->
        Enum.any?(@allowed_public_prefixes, &String.starts_with?(uri, &1))
      end)

    if bad != [] do
      IO.puts(:stderr, "REFUSE_PRIVATE_NAMESPACE: #{inspect(bad)}")
      System.halt(2)
    end
  end

  # -- Formatting & Crypto Helpers --

  defp nq_iri(s, p, o, g), do: "<#{s}> <#{p}> <#{o}> <#{g}> ."
  defp nq_lit(s, p, lit, g), do: "<#{s}> <#{p}> \"#{escape_nq(lit)}\" <#{g}> ."

  defp nq_typed_lit(s, p, lit, dt, g),
    do: "<#{s}> <#{p}> \"#{escape_nq(lit)}\"^^<#{dt}> <#{g}> ."

  defp escape_nq(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
    |> String.replace("\n", "\\n")
  end

  defp escape_dl(str), do: str |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

  defp maybe_add(list, true, item), do: [item | list]
  defp maybe_add(list, false, _item), do: list

  defp sha512_hex(bin), do: :crypto.hash(:sha512, bin) |> Base.encode16(case: :lower)

  # Deterministic RFC 9562 UUIDv5 (SHA-1 over URL namespace + canonical key)
  defp uuid5_urn(name) do
    <<a::32, b::16, c::16, d::16, e::48, _rest::binary>> =
      :crypto.hash(:sha, @uuid_ns_url <> name)

    c_ver = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x5000)
    d_var = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    hex =
      :io_lib.format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [a, b, c_ver, d_var, e])
      |> IO.iodata_to_binary()

    "urn:uuid:" <> hex
  end
end

case System.argv() do
  [root | _] -> AshA2A.IfrExtractor.run(Path.expand(root))
  [] -> AshA2A.IfrExtractor.run()
end
