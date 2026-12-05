defmodule AshA2A.DomainVerifierFixTest.MountAgent do
  @moduledoc false
  use AshA2A.Agent,
    resource_or_domain: AshA2A.Test.Fixture.Echo,
    name: "domain_verifier_fix_mount_agent"
end

defmodule AshA2A.DomainVerifierFixTest do
  # async: false -- compile-time diagnostics are captured from the global stderr.
  use ExUnit.Case, async: false

  import Spark.Test

  alias AshA2A.Domain.Verifiers.VerifyExecution

  defp errors(body, name) do
    mod = Module.concat(AshA2A.DomainVerifierFixGen, name)

    quoted =
      quote do
        defmodule unquote(mod) do
          use Ash.Domain, extensions: [AshA2A.Domain], validate_config_inclusion?: false
          unquote(body)
        end
      end

    previous = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)

    try do
      dsl_errors do
        Code.compile_quoted(quoted)
      end
    after
      Code.put_compiler_option(:debug_info, previous)
    end
    |> Enum.flat_map(fn {_module, errors} -> errors end)
  end

  defp mount_body(path) do
    quote location: :keep do
      agent do
        name "n"
        url "https://x.example.com"
      end

      transport do
        mount agent: AshA2A.DomainVerifierFixTest.MountAgent,
              path: unquote(path),
              binding: :jsonrpc
      end
    end
  end

  for {label, path} <- [
        {"RootOnly", "/"},
        {"DoubleSlash", "//"},
        {"Trailing", "/a/"},
        {"EmptySegment", "/a//b"},
        {"Space", "/a b"},
        {"Whitespace", " /a"},
        {"Tab", "/a\tb"},
        {"NoLeading", "a"},
        {"Query", "/a?x=1"},
        {"Fragment", "/a#f"},
        {"Percent", "/a%2Fb"},
        {"Dot", "/a.b"},
        {"DotSegment", "/a/./b"},
        {"DotDotSegment", "/a/../b"},
        {"DotDotOnly", "/.."}
      ] do
    test "mount path #{inspect(path)} is refused as a path-shape error" do
      errs = errors(mount_body(unquote(path)), "Shape#{unquote(label)}")

      assert [%Spark.Error.DslError{} = e | _] = errs
      assert e.path == [:transport, :mount]
      assert e.message =~ "mount path #{inspect(unquote(path))}"
      assert e.message =~ "must start with"
      refute is_nil(e.location)
    end
  end

  test "valid nested mount path /a/b compiles with no verifier errors" do
    assert [] = errors(mount_body("/a/b"), "ShapeOk")
  end

  test "valid mount path with underscore and dash segments compiles" do
    assert [] = errors(mount_body("/a_b/c-d"), "ShapeOkChars")
  end

  test "VerifyConfig missing agent name carries a location" do
    body =
      quote location: :keep do
        agent do
          description "x"
        end

        transport do
          base_url "https://x.example.com"
        end
      end

    assert [%Spark.Error.DslError{} = e | _] = errors(body, "NoName")
    assert e.path == [:agent, :name]
    refute is_nil(e.location)
  end

  test "VerifyConfig scheme field refusal carries the entity location" do
    body =
      quote location: :keep do
        agent do
          name "n"
          url "https://x.example.com"
        end

        security do
          security_scheme(:tok, :http)
        end
      end

    case errors(body, "SchemeField") do
      [%Spark.Error.DslError{} = e | _] ->
        assert List.starts_with?(e.path, [:security])
        refute is_nil(e.location)

      [] ->
        flunk("expected a refusal for an :http scheme without http_scheme")
    end
  end

  test "VerifyExecution.verify/1 is a no-op and validate!/2 refuses bad knobs" do
    assert :ok = VerifyExecution.verify(%{})
    assert :ok = VerifyExecution.validate!([])
    assert :ok = VerifyExecution.validate!(cancel_in_flight: :refuse, validate_input_modes: true)

    assert_raise Spark.Error.DslError, fn ->
      VerifyExecution.validate!(events_transport: true)
    end

    assert_raise Spark.Error.DslError, fn ->
      VerifyExecution.validate!(cancel_in_flight: :bogus)
    end

    assert_raise Spark.Error.DslError, fn ->
      VerifyExecution.validate!(validate_input_modes: "yes")
    end
  end
end
