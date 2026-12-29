# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.SecurityProfile.Template do
  @moduledoc """
  Compile-time generator behind `AshA2A.SecurityProfile` (RFC-SA2A-007).

  `use AshA2A.SecurityProfile.Template, env: env, requested: profile` defines
  the profile API for one build. `env` is the Mix environment the module is
  compiled under and `requested` the build-config profile. They are explicit
  arguments so a court can compile a `:prod` fixture from a `:test` run.

  ## What is decided at compile time

    * `requested` must be `:strict`, `:legacy_compat` or `:dev_bypass`;
      anything else is a `CompileError`.
    * `requested == :dev_bypass` with `env == :prod` is a `CompileError`.
    * `announce_dev_bypass/0`, `dev_bypass_banner/0` and every reference to
      the `:dev_bypass` atom are defined only when `env != :prod`; in a prod
      build they are absent from the BEAM (proved by the BEAM-scan court in
      `test/courts/01_strict_boot_court_test.exs`).

  `:legacy_compat` is quarantined (`DIV-LOUPE-04`, `0xE864`) and remains
  compilable only so strict-boot courts can verify runtime refusal.

  The profile is a constant of the build. There is no runtime, per-call or
  request-data input.
  """

  @allowed_opts [:env, :requested]
  @allowed_envs [:dev, :test, :prod]

  defmacro __using__(opts) do
    {env, requested} = validate_opts!(opts, __CALLER__)

    quote bind_quoted: [env: env, requested: requested, allowed_envs: @allowed_envs] do
      if env not in allowed_envs do
        raise CompileError,
          file: __ENV__.file,
          line: __ENV__.line,
          description:
            "unknown security profile env #{inspect(env)}; allowed: #{inspect(allowed_envs)}"
      end

      @sp_env env
      @sp_requested requested
      @sp_dev_bypass_compiled env != :prod
      @sp_profiles [:strict] ++ if(env != :prod, do: [:dev_bypass], else: [])

      if @sp_requested not in @sp_profiles do
        description =
          if @sp_requested == :legacy_compat do
            "0xE864 DIV-LOUPE-04: :legacy_compat profile is excised"
          else
            "unknown security profile #{inspect(@sp_requested)} for env #{inspect(@sp_env)}; " <>
              "allowed: #{inspect(@sp_profiles)}" <>
              if(@sp_env == :prod and @sp_requested == :dev_bypass,
                do: " (the dev_bypass profile is compiled out of prod builds)",
                else: ""
              )
          end

        raise CompileError,
          file: __ENV__.file,
          line: __ENV__.line,
          description: description
      end

      @doc "The build's security profile (a compile-time constant)."
      @spec current() :: :strict | :legacy_compat | :dev_bypass
      def current, do: unquote(@sp_requested)

      @doc "True under the `:strict` profile."
      @spec strict?() :: boolean()
      def strict?, do: unquote(@sp_requested == :strict)

      @doc "True under the explicit `:legacy_compat` profile."
      @spec legacy_compat?() :: boolean()
      def legacy_compat?, do: false

      @doc "Whether this build contains the dev_bypass code at all (false in prod)."
      @spec dev_bypass_compiled?() :: boolean()
      def dev_bypass_compiled?, do: unquote(@sp_dev_bypass_compiled)

      if @sp_dev_bypass_compiled do
        @doc "True under the opt-in `:dev_bypass` profile (never true in prod)."
        @spec dev_bypass?() :: boolean()
        def dev_bypass?, do: unquote(@sp_requested == :dev_bypass)

        @doc "The loud boot banner printed under `:dev_bypass`."
        @spec dev_bypass_banner() :: String.t()
        def dev_bypass_banner do
          """
          ==========================================================================
          !! ash_a2a security profile DEV_BYPASS ACTIVE                            !!
          !! Boot-time security refusals are DISABLED. A telemetry event            !!
          !! [:ash_a2a, :security_profile, :dev_bypass] is emitted. NEVER run this  !!
          !! profile in production.                                                 !!
          ==========================================================================
          """
        end

        @doc "Prints the banner and emits `[:ash_a2a, :security_profile, :dev_bypass]`."
        @spec announce_dev_bypass() :: :ok
        def announce_dev_bypass do
          IO.puts(:stderr, dev_bypass_banner())

          :telemetry.execute(
            [:ash_a2a, :security_profile, :dev_bypass],
            %{system_time: System.system_time()},
            %{profile: unquote(@sp_requested)}
          )

          :ok
        end
      else
        @doc "Always false in a prod build."
        @spec dev_bypass?() :: false
        def dev_bypass?, do: false
      end

      @doc """
      Stamps `map` (a receipt or evidence map) with the build's profile.
      Any caller-supplied `:security_profile` / `\"security_profile\"` is
      discarded, so request data cannot forge or switch it.
      """
      @spec stamp(map()) :: map()
      def stamp(map) when is_map(map) and not is_map_key(map, :__struct__) do
        map
        |> Map.delete("security_profile")
        |> Map.put(:security_profile, unquote(@sp_requested))
      end
    end
  end

  defp validate_opts!(opts, caller) do
    unless strict_keyword_list?(opts) do
      compile_error!(
        caller,
        "AshA2A.SecurityProfile.Template options must be a keyword list, got: #{inspect(opts)}"
      )
    end

    keys = Keyword.keys(opts)
    duplicates = keys -- Enum.uniq(keys)

    if duplicates != [] do
      compile_error!(
        caller,
        "duplicate AshA2A.SecurityProfile.Template option(s): #{inspect(Enum.uniq(duplicates))}"
      )
    end

    unknown = keys -- @allowed_opts

    if unknown != [] do
      compile_error!(
        caller,
        "unknown AshA2A.SecurityProfile.Template option(s) #{inspect(unknown)}; " <>
          "allowed: #{inspect(@allowed_opts)}"
      )
    end

    missing = @allowed_opts -- keys

    if missing != [] do
      compile_error!(
        caller,
        "missing required AshA2A.SecurityProfile.Template option(s) #{inspect(missing)}; " <>
          "required: #{inspect(@allowed_opts)}"
      )
    end

    {Keyword.fetch!(opts, :env), Keyword.fetch!(opts, :requested)}
  end

  defp compile_error!(caller, description) do
    raise CompileError, file: caller.file, line: caller.line, description: description
  end

  defp strict_keyword_list?([]), do: true
  defp strict_keyword_list?([{key, _value} | rest]) when is_atom(key), do: strict_keyword_list?(rest)
  defp strict_keyword_list?(_), do: false
end
