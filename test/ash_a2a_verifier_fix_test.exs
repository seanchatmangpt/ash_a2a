# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.VerifierFixTest do
  # async: false -- capture_io(:stderr) captures the global stderr device.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  # Compiles a real Spark/Ash resource and returns everything the compiler said
  # (stderr warnings plus the message of a raised compile error, if any).
  defp compile(name, actions, a2a, extra_attrs \\ "") do
    compile_full(name, actions, a2a, extra_attrs).out
  end

  # Positive-evidence variant: `compiled?` is true iff the module was defined,
  # `raised` is nil iff no exception escaped Code.compile_string.
  defp compile_full(name, actions, a2a, extra_attrs \\ "") do
    mod = Module.concat(__MODULE__, name)

    code = """
    defmodule #{inspect(mod)} do
      use Ash.Resource,
        domain: nil,
        data_layer: Ash.DataLayer.Ets,
        extensions: [AshA2A]

      attributes do
        uuid_primary_key(:id)
        attribute(:title, :string, public?: true)
        #{extra_attrs}
      end

      actions do
        #{actions}
      end

      a2a do
        #{a2a}
      end
    end
    """

    parent = self()

    out =
      capture_io(:stderr, fn ->
        result =
          try do
            Code.compile_string(code)
            nil
          rescue
            e -> Exception.message(e)
          end

        send(parent, {:raised, result})
      end)

    raised =
      receive do
        {:raised, raised} -> raised
      end

    %{
      out: out <> (raised || ""),
      raised: raised,
      compiled?: Code.ensure_loaded?(mod) and function_exported?(mod, :spark_dsl_config, 0)
    }
  end

  @read "defaults([:read])"
  @read_create "defaults([:read, create: [:title]])"

  test "observe on a mutating default action is refused" do
    out = compile("ObserveCreate", @read_create, "skill(:make, :create, consequence: :observe)")
    assert out =~ "observe_on_mutating_action"
  end

  test "observe on a read action is accepted" do
    out = compile("ObserveRead", @read, "skill(:list, :read, consequence: :observe)")
    refute out =~ "observe_on_mutating_action"
  end

  test "observe on an explicit create action is refused" do
    out =
      compile(
        "ObserveExplicit",
        "defaults([:read])\n create :make do\n accept([:title])\n end",
        "skill(:make, :make, consequence: :observe)"
      )

    assert out =~ "observe_on_mutating_action"
  end

  test "duplicate argument_mapping targets are refused" do
    out =
      compile(
        "DupMapping",
        "defaults([:read, create: [:title]])",
        ~s|skill(:make, :create, argument_mapping: %{"a" => :title, "b" => :title})|
      )

    assert out =~ "refused_argument_mapping_duplicate_target"
  end

  test "distinct argument_mapping targets are not flagged as duplicates" do
    out =
      compile(
        "DistinctMapping",
        "defaults([:read, create: [:title]])",
        ~s|skill(:make, :create, argument_mapping: %{"a" => :title})|
      )

    refute out =~ "refused_argument_mapping_duplicate_target"
  end

  test "deprecated nested argument entity emits a warning" do
    out =
      compile("DeprecatedArg", @read, """
      skill :list, :read do
        argument(:foo, :string)
      end
      """)

    assert out =~ "deprecated nested `argument` entity"
  end

  test "hddl duplicate parameters are refused" do
    out =
      compile("HddlDupParams", @read, """
      skill :list, :read do
        hddl_operator do
          parameters([:x, :x])
        end
      end
      """)

    assert out =~ "refused_hddl_duplicate_parameters"
  end

  test "hddl effect both added and deleted is refused" do
    out =
      compile("HddlContradiction", @read, """
      skill :list, :read do
        hddl_operator do
          parameters([:x])
          add_effects([{:ready, [:x]}])
          delete_effects([{:ready, [:x]}])
        end
      end
      """)

    assert out =~ "refused_hddl_contradictory_effect"
  end

  test "hddl distinct add and delete effects are accepted" do
    out =
      compile("HddlOk", @read, """
      skill :list, :read do
        hddl_operator do
          parameters([:x])
          add_effects([{:ready, [:x]}])
          delete_effects([{:pending, [:x]}])
        end
      end
      """)

    refute out =~ "refused_hddl"
  end

  # -- positive controls: the accepting paths really compiled --

  test "observe on a read action compiles with no exception" do
    r = compile_full("ObserveReadPos", @read, "skill(:list, :read, consequence: :observe)")
    assert r.raised == nil
    assert r.compiled?
  end

  test "distinct argument_mapping compiles with no exception" do
    r =
      compile_full(
        "DistinctMappingPos",
        @read_create,
        ~s|skill(:make, :create, argument_mapping: %{"a" => :title})|
      )

    assert r.raised == nil
    assert r.compiled?
  end

  test "deprecated argument warning is present and module still compiled" do
    r =
      compile_full("DeprecatedArgPos", @read, """
      skill :list, :read do
        argument(:foo, :string)
      end
      """)

    assert r.compiled?
    assert r.out =~ "deprecated nested `argument` entity"
  end

  # -- argument_mapping may only target PUBLIC arguments --

  @private_arg """
  defaults([:create, update: :*])

  read :search do
    argument(:secret, :string, public?: false)
    argument(:visible, :string, public?: true)
  end
  """

  test "argument_mapping to a private argument is refused" do
    r =
      compile_full(
        "PrivMapping",
        @private_arg,
        ~s|skill(:find, :search, argument_mapping: %{"s" => :secret})|
      )

    assert r.out =~ "refused_argument_mapping_target"
  end

  test "argument_mapping to a public argument compiles" do
    r =
      compile_full(
        "PubMapping",
        @private_arg,
        ~s|skill(:find, :search, argument_mapping: %{"s" => :visible})|
      )

    assert r.raised == nil
    assert r.compiled?
  end

  # -- on_cancel: non-conforming MFA shape is a typed refusal, not a crash --

  test "on_cancel MFA with integer arity is refused by Spark's schema, not a crash" do
    r =
      compile_full(
        "OnCancelMfa",
        @read,
        "skill(:list, :read, on_cancel: {String, :upcase, 3})"
      )

    refute r.compiled?
    assert r.out =~ "expected tuple {mod, fun, args}"
    refute r.out =~ "FunctionClauseError"
  end

  test "on_cancel MFA naming a function that is not exported is a typed refusal" do
    r =
      compile_full(
        "OnCancelMissingFun",
        @read,
        "skill(:list, :read, on_cancel: {String, :no_such_cancel_fun, []})"
      )

    assert r.out =~ "refused_on_cancel_target"
    refute r.out =~ "FunctionClauseError"
  end

  test "on_cancel naming a missing module is a typed refusal" do
    r =
      compile_full(
        "OnCancelMissing",
        @read,
        "skill(:list, :read, on_cancel: AshA2A.NoSuchCancelHook.Absent)"
      )

    assert r.out =~ "refused_on_cancel_target"
  end

  # -- nil subject kind is refused, not treated as domain --

  test "verifier refuses a dsl_state with no persisted subject kind" do
    dsl = Spark.Dsl.Transformer.persist(%{}, :module, AshA2A.VerifierFixTest.NilKind)

    assert {:error, %Spark.Error.DslError{message: message}} =
             AshA2A.Verifiers.VerifySkills.verify(dsl)

    assert message =~ "refused_subject_kind_unknown"
  end

  test "verifier refuses an unrecognized subject kind" do
    dsl =
      %{}
      |> Spark.Dsl.Transformer.persist(:module, AshA2A.VerifierFixTest.BadKind)
      |> Spark.Dsl.Transformer.persist(:ash_a2a_subject_kind, :bogus)

    assert {:error, %Spark.Error.DslError{message: message}} =
             AshA2A.Verifiers.VerifySkills.verify(dsl)

    assert message =~ "refused_subject_kind_unknown"
  end

  # -- module-form type classification --

  # Verifier errors are reported by Spark after the module body is defined, so the
  # refusal evidence is the typed code in the compiler output, not `compiled?`.
  # Tuple requires `fields` constraints to be a valid Ash argument at all.
  @hard_refused [
    {Ash.Type.Term, ""},
    {Ash.Type.Module, ""},
    {Ash.Type.Function, ""},
    {Ash.Type.Tuple, ", constraints: [fields: [a: [type: :string]]]"}
  ]

  for {type, constraints} <- @hard_refused do
    test "explicit skill exposing #{inspect(type)} argument is hard-refused" do
      type = unquote(type)
      constraints = unquote(constraints)

      r =
        compile_full(
          "Refuse#{type |> Module.split() |> List.last()}",
          "defaults([:create])\nread :search do\n argument(:x, #{inspect(type)}, public?: true#{constraints})\n end",
          "skill(:find, :search)"
        )

      assert r.out =~ "refused_type_not_json_serializable"
    end
  end

  # Ash itself refuses Ash.Type.Regex before AshA2A's verifier runs: the fixture
  # is not a valid Ash argument type, so the Ash refusal text is the evidence.
  test "Ash.Type.Regex argument is refused by Ash before the verifier" do
    r =
      compile_full(
        "RefuseRegex",
        "defaults([:create])\nread :search do\n argument(:x, Ash.Type.Regex, public?: true)\n end",
        "skill(:find, :search)"
      )

    refute r.compiled?
    assert r.out =~ "Ash.Type.Regex is not a valid type"
  end

  @serializable_modules [
    {Ash.Type.UtcDatetime, ""},
    {Ash.Type.UtcDatetimeUsec, ""},
    {Ash.Type.NaiveDatetime, ""},
    {Ash.Type.Duration, ""},
    {Ash.Type.Keyword, ", constraints: [fields: [a: [type: :string]]]"}
  ]

  for {type, constraints} <- @serializable_modules do
    test "explicit skill exposing #{inspect(type)} argument compiles without type warning" do
      type = unquote(type)
      constraints = unquote(constraints)

      r =
        compile_full(
          "Accept#{type |> Module.split() |> List.last()}",
          "defaults([:create])\nread :search do\n argument(:x, #{inspect(type)}, public?: true#{constraints})\n end",
          "skill(:find, :search)"
        )

      assert r.raised == nil
      assert r.compiled?
      refute r.out =~ "custom/unknown type"
    end
  end
end
