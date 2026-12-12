# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.AshA2a.Mcp do
  @shortdoc "Serves an AshA2A domain over MCP stdio"

  @moduledoc """
  Serves the capability index of an AshA2A domain as MCP tools over stdio.

      mix ash_a2a.mcp --domain MyApp.Domain [--out-fd 3] [--no-compile] [--no-deps-check] [--principal NAME]

  Frames go to standard output (or `--out-fd`); the Logger is silenced.

  `mix ash_a2a.mcp` itself runs Mix's dependency phase before this task starts, and Mix prints a
  `==> dep` banner to stdout for path dependencies it checks. A client that needs byte 0 of
  stdout to be the first frame should start the task through `mix run`, which never runs that
  phase when given the same flags:

      mix run --no-compile --no-deps-check --no-start -e \
        'Mix.Tasks.AshA2a.Mcp.run(["--domain", "MyApp.Domain", "--no-compile", "--no-deps-check"])'

  `--no-compile` and `--no-deps-check` are forwarded to `app.start`.
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          domain: :string,
          out_fd: :integer,
          no_compile: :boolean,
          no_deps_check: :boolean,
          principal: :string
        ]
      )

    domain =
      case opts[:domain] do
        nil -> Mix.raise("usage: mix ash_a2a.mcp --domain Mod")
        name -> Module.concat([name])
      end

    # Nothing but frames may reach stdout. Silence Logger and Mix's info shell
    # (compile chatter is `Mix.shell().info`; Quiet keeps errors on stderr)
    # BEFORE app.start can compile a stale build. Frames are written through a
    # raw fd port, not Mix.shell, so Quiet cannot swallow them.
    Logger.configure(level: :none)
    Mix.shell(Mix.Shell.Quiet)

    start_args =
      if(opts[:no_compile], do: ["--no-compile"], else: []) ++
        if(opts[:no_deps_check], do: ["--no-deps-check"], else: [])

    Mix.Task.run("app.start", start_args)

    unless Code.ensure_loaded?(domain),
      do: Mix.raise("domain #{inspect(domain)} could not be loaded")

    stdio_opts = if opts[:out_fd], do: [out_fd: opts[:out_fd]], else: []

    stdio_opts =
      case opts[:principal] do
        nil -> stdio_opts
        name -> [principal: name, auth: %{identity: name}] ++ stdio_opts
      end
    AshA2A.Mcp.Stdio.run(domain, stdio_opts)
  end
end
