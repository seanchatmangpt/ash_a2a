defmodule AshA2A.McpProjection do
  @moduledoc """
  Projects the released capability index of one or more domains into MCP tool
  descriptors. Pure; no tool is ever dropped.

  Each tool is `%{name, title, description, inputSchema, outputSchema,
  annotations, skill_id, domain, consequence}`; `annotations` carries
  `readOnlyHint`, `idempotentHint`, `destructiveHint`, `openWorldHint`, `consequentialHint`,
  `untrustedContentHint` (from `AshA2A.ConsequenceClass.hints/1`).
  """

  alias AshA2A.ConsequenceClass
  alias AshA2A.Schema

  @max_name 64

  @spec tools(module() | [module()]) :: [map()]
  def tools(domain_or_domains) do
    domains = List.wrap(domain_or_domains)

    skills =
      Enum.flat_map(domains, fn domain ->
        domain |> index() |> Enum.map(&{domain, &1})
      end)

    # Memoized per domain list; invalidated by an untruncated SHA-512 digest (0xE820).
    digest = :crypto.hash(:sha512, :erlang.term_to_binary({naming_style(), skills}))
    key = {__MODULE__, :tools, domains}

    case :persistent_term.get(key, nil) do
      {^digest, tools} ->
        tools

      _ ->
        tools = build(skills)
        :persistent_term.put(key, {digest, tools})
        tools
    end
  end

  # `config :ash_a2a, :mcp_tool_names, :skill_name` names a tool after its skill
  # (the action name by default, or the DSL `name`) instead of the sanitised
  # capability id. Default `:capability_id` keeps every existing name.
  defp naming_style, do: Application.get_env(:ash_a2a, :mcp_tool_names, :capability_id)

  defp build(skills) do
    bases =
      if naming_style() == :skill_name,
        do: Map.new(skills, fn {d, s} -> {{d, s.id}, sanitize_name(to_string(s.name))} end),
        else: %{}

    names = assign_names(Enum.map(skills, fn {d, s} -> {d, s.id} end), bases)

    skills
    |> Enum.uniq_by(fn {d, s} -> {d, s.id} end)
    |> Enum.map(fn {domain, skill} ->
      tool(domain, skill, Map.fetch!(names, {domain, skill.id}))
    end)
    |> Enum.sort_by(& &1.name)
  end

  @spec lookup(module() | [module()], String.t()) :: {:ok, map()} | :error
  def lookup(domain_or_domains, tool_name) do
    case Enum.find(tools(domain_or_domains), &(&1.name == tool_name)) do
      nil -> :error
      tool -> {:ok, tool}
    end
  end

  @doc "Sanitises a capability id to `[A-Za-z0-9_-]`, max 64 chars.

      iex> AshA2A.McpProjection.sanitize_name(\"My.App.Thing.read\")
      \"My_App_Thing_read\"
  "
  @spec sanitize_name(String.t()) :: String.t()
  def sanitize_name(id) do
    id |> to_string() |> String.replace(~r/[^A-Za-z0-9_-]/, "_") |> String.slice(0, @max_name)
  end

  defp index(domain) do
    case AshA2A.Info.released_capability_index(domain) do
      nil -> AshA2A.Info.capability_index(domain) || []
      list -> list
    end
  end

  # Unique ids are mapped to unique names; colliding sanitised names get a
  # stable short hash of the full id appended (truncating the base to fit).
  # The same id under two different domains is namespaced by a hash of the
  # domain module name (deterministic, independent of list order).
  defp assign_names(keys, bases) do
    keys = Enum.uniq(keys)

    domains_per_id =
      keys
      |> Enum.group_by(fn {_d, id} -> id end, fn {d, _id} -> d end)
      |> Map.new(fn {id, ds} -> {id, length(ds)} end)

    seeds =
      Map.new(keys, fn {domain, id} = key ->
        if domains_per_id[id] > 1,
          do: {key, {Map.get(bases, key, sanitize_name(id)), id <> "|" <> inspect(domain)}},
          else: {key, {Map.get(bases, key, sanitize_name(id)), nil}}
      end)

    # Names after the cross-domain pass, then the sanitised-collision pass.
    first =
      Map.new(seeds, fn
        {key, {base, nil}} ->
          {key, base}

        {key, {base, salt}} ->
          {key, String.slice(base, 0, @max_name - 9) <> "_" <> short_hash(salt)}
      end)

    counts = first |> Map.values() |> Enum.frequencies()

    Map.new(keys, fn {_d, id} = key ->
      name = first[key]

      if counts[name] > 1 do
        {_base, salt} = seeds[key]
        {key, String.slice(name, 0, @max_name - 9) <> "_" <> short_hash(salt || id)}
      else
        {key, name}
      end
    end)
  end

  defp short_hash(id),
    do: :crypto.hash(:sha256, id) |> Base.encode16(case: :lower) |> binary_part(0, 8)

  # Destructive when the backing Ash action is a destroy, or the class is
  # consequential/unclassified (cannot be proven non-destructive).
  defp destroy?(skill) do
    hints = ConsequenceClass.hints(skill)

    type =
      try do
        case Ash.Resource.Info.action(skill.resource, skill.action) do
          %{type: type} -> type
          _ -> nil
        end
      rescue
        _ -> nil
      end

    type == :destroy or hints.consequential
  end

  defp tool(domain, skill, name) do
    {input, note} =
      case Schema.for_skill(skill, skill.resource) do
        {:ok, schema} -> {schema, nil}
        {:error, _} -> {%{"type" => "object", "additionalProperties" => true}, "x-unserializable"}
      end

    hints = ConsequenceClass.hints(skill)
    base = skill.description || "#{skill.id}"

    %{
      name: name,
      title: to_string(skill.name || skill.action),
      description: if(note, do: "#{base} (#{note}: input schema not representable)", else: base),
      inputSchema: input,
      outputSchema: Schema.output_for_skill(skill, skill.resource),
      annotations: %{
        "readOnlyHint" => hints.read_only,
        "idempotentHint" => hints.idempotent,
        "consequentialHint" => hints.consequential,
        "untrustedContentHint" => hints.untrusted,
        "destructiveHint" => not hints.read_only and destroy?(skill),
        "openWorldHint" => hints.untrusted or hints.consequential
      },
      skill_id: skill.id,
      domain: domain,
      consequence: skill.consequence
    }
  end
end
