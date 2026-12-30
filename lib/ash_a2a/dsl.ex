# SPDX-FileCopyrightText: 2026 ash_a2a contributors <https://github.com/seanchatmangpt/ash_a2a/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshA2A.Dsl.Transport do
  @moduledoc """
  Wire transport binding entity for `transports do transport do ... end end`.
  """

  defstruct [
    :protocol_version,
    :__identifier__,
    __spark_metadata__: nil
  ]
end

defmodule AshA2A.Dsl do
  @moduledoc """
  Residual A2A projection configuration.

  Public Ash actions require no `skill` declaration. The `skill` entity is an
  optional override locator for A2A-only metadata such as a display name,
  description, tags, or exclusion. It cannot manufacture a capability: the
  referenced action must already exist and be public in Ash.

  The nested `argument` entity remains accepted for source compatibility with
  pre-v26.9.12 declarations, but it is deliberately ignored by capability
  compilation. Arguments are derived from `Ash.Resource.Info` instead.
  """

  @skill_schema [
    name: [
      type: :atom,
      required: true,
      doc: "A2A display/selector name override for the referenced public Ash action."
    ],
    resource: [
      type: {:spark, Ash.Resource},
      required: false,
      doc: "Target resource. Required on a domain; implicit on a resource."
    ],
    action: [
      type: :atom,
      required: true,
      doc: "Canonical public Ash action to override."
    ],
    description: [
      type: :string,
      required: false,
      doc: "Optional A2A-only description override."
    ],
    tags: [
      type: {:list, :string},
      required: false,
      doc: "Optional A2A-only tags override."
    ],
    expose?: [
      type: :boolean,
      default: true,
      doc: "Whether this otherwise-public Ash action is exposed through AshA2A.Protocol."
    ],
    reply: [
      type: {:one_of, [:task, :message]},
      default: :task,
      doc:
        "How the skill answers. `:task` (default): with a task; a stream is a " <>
          "task lifecycle stream whose Task frame is sent before the action runs. " <>
          "`:message`: with a bare Message carrying the action's result and no " <>
          "task; nothing is stored, `message/send` answers that Message and a " <>
          "stream is exactly one Message frame (A2A v1.1 3.1.2). A message-only " <>
          "skill cannot ask for input, stream artifacts or be cancelled."
    ],
    consequence: [
      type: {:one_of, [:observe, :change, :external_do, :unknown]},
      required: false,
      doc:
        "Explicit consequence classification (see AshA2A.Skill's @moduledoc). " <>
          "Required to lift a generic :action skill off the fail-closed :unknown " <>
          "default. On :create/:update/:destroy it may only RAISE the :change " <>
          "default (to :external_do or :unknown); `consequence: :observe` on a " <>
          "mutating action is a compile-time DslError (observe_on_mutating_action, " <>
          "SEC-04), because :observe skips authority, admission and receipts."
    ],
    on_cancel: [
      type: {:or, [:module, :mfa]},
      required: false,
      doc:
        "Optional real Ash-side compensation hook (see AshA2A.OnCancel), run by " <>
          "AshA2A.Agent.__cancel__/2 when a task under this skill is genuinely " <>
          "canceled. A bare module must implement `c:AshA2A.OnCancel.on_cancel/3`; " <>
          "an `{module, function, extra_args}` MFA is called with " <>
          "`[exec_context, task_id, context_id | extra_args]`. Unset (the " <>
          "default) leaves cancellation telemetry-only, unchanged from before " <>
          "this option existed."
    ],
    argument_mapping: [
      type: {:map, :string, :atom},
      default: %{},
      doc:
        "Map of wire (string) argument name to atom action argument name, used to " <>
          "translate inbound A2A message arguments onto the canonical Ash action's " <>
          "arguments. Empty (the default) means wire names already match action " <>
          "argument names and are passed through unchanged."
    ],
    get?: [
      type: :boolean,
      default: false,
      doc:
        "Marks a read skill as a single-record get (mirrors ash_json_api's `get?` " <>
          "semantic). Purely declarative metadata on the skill entity; consumers " <>
          "read it via the compiled capability index."
    ],
    powl2_step: [
      type: :atom,
      required: false,
      doc:
        "Verified POWL 2.0 workflow frontier step identifier enforced by " <>
          "`AshA2A.Verifiers.VerifyPowl2ActionBinding` (`0xE898`) on `saga_membrane` resources."
    ],
    lease_required?: [
      type: :boolean,
      default: false,
      doc:
        "Governance boundary: when `true`, dispatch under this skill requires a " <>
          "valid authority lease. The authorizer consequence itself is enforced " <>
          "outside this entity (see the architecture verifier), so declaring it " <>
          "here changes no runtime behavior by itself."
    ],
    examples: [
      type: {:list, :string},
      required: false,
      doc: "Optional AgentSkill `examples`: example prompts/inputs for this skill."
    ],
    input_modes: [
      type: {:list, :string},
      required: false,
      doc:
        "Optional AgentSkill `inputModes` (MIME types, e.g. `\"text/plain\"`). " <>
          "Overrides the agent-level `default_input_modes` for this skill. " <>
          "Verified MIME-shaped at compile time."
    ],
    output_modes: [
      type: {:list, :string},
      required: false,
      doc:
        "Optional AgentSkill `outputModes` (MIME types). Overrides the agent-level " <>
          "`default_output_modes` for this skill. Verified MIME-shaped at compile time."
    ],
    security_requirements: [
      type: {:list, {:map, :string, {:list, :string}}},
      required: false,
      doc:
        "Optional AgentSkill `securityRequirements`: a list of maps from a declared " <>
          "`security_scheme` name to its required scopes, e.g. " <>
          "`[%{\"token\" => []}]`. Every key must name a `security_scheme` declared on " <>
          "the domain (verified at compile time when the domain is resolvable)."
    ],
    idempotent?: [
      type: :boolean,
      default: false,
      doc: "Declares repeated identical calls have no additional effect (MCP idempotentHint)."
    ],
    untrusted_content?: [
      type: :boolean,
      required: false,
      doc:
        "Whether results carry untrusted content. Unset derives: true for :observe and " <>
          ":external_do, false for :change."
    ],
    supports_input_required?: [
      type: {:one_of, [true, false, :auto]},
      default: :auto,
      doc:
        "A2A input-required support. `:auto` resolves lazily at PPlan dispatch to true iff " <>
          "the bound plan contains an Await step; `false` fails closed on Await; `true` always " <>
          "supports. Dynamic plans must set it explicitly."
    ],
    streaming?: [
      type: :boolean,
      default: false,
      doc:
        "Declarative flag: this skill is expected to stream. Carried on the compiled " <>
          "capability for consumers; dispatch streams a `:read` skill only when the caller " <>
          "opts in per call (`\"stream\" => true`), so this flag changes no dispatch behavior."
    ],
    id: [
      type: :string,
      required: false,
      doc: "Optional A2A skill identifier string."
    ],
    wave: [
      type: :integer,
      required: false,
      doc: "Optional AAIF foundry wave index (0..5)."
    ],
    graph_in: [
      type: :atom,
      required: false,
      doc: "Optional AAIF foundry input graph in the six-graph lattice or :external_untrusted."
    ],
    graph_out: [
      type: :atom,
      required: false,
      doc: "Optional AAIF foundry output graph in the six-graph lattice."
    ],
    build_ceiling: [
      type: :any,
      required: false,
      doc: "Optional AAIF foundry build ceiling (:parallel_readonly or 1)."
    ],
    odrl_scope: [
      type: :string,
      required: false,
      doc: "Optional explicit wildcard-free ODRL 2.2 scope string."
    ],
    require_manual_push_ack: [
      type: :boolean,
      default: false,
      doc: "Optional Wave 5 manual push acknowledgement flag."
    ],
    refusals: [
      type: {:list, :integer},
      required: false,
      doc: "Optional fail-closed 16-bit refusal code list (0xE000..0xEFFF)."
    ],
    dispatch: [
      type: :atom,
      required: false,
      doc: "Optional AAIF foundry dispatch mode (e.g. :pplan_async)."
    ]
  ]

  @argument_schema [
    name: [type: :atom, required: true],
    type: [type: :any, required: true]
  ]

  @argument %Spark.Dsl.Entity{
    name: :argument,
    describe:
      "Deprecated: declaring it is a compile-time DslError; canonical arguments come from Ash.",
    target: AshA2A.Argument,
    schema: @argument_schema,
    args: [:name, :type],
    identifier: :name
  }

  @hddl_fact_schema {:tuple, [:atom, {:list, :atom}]}

  @hddl_operator_schema [
    parameters: [
      type: {:list, :atom},
      default: [],
      doc: "Ordered HDDL parameter variable names for this operator's :parameters."
    ],
    preconditions: [
      type: {:list, @hddl_fact_schema},
      default: [],
      doc: "Facts required before this operator, as {predicate, args} tuples."
    ],
    add_effects: [
      type: {:list, @hddl_fact_schema},
      default: [],
      doc: "Facts asserted true after this operator runs, as {predicate, args} tuples."
    ],
    delete_effects: [
      type: {:list, @hddl_fact_schema},
      default: [],
      doc: "Facts retracted after this operator runs, as {predicate, args} tuples."
    ]
  ]

  @hddl_operator %Spark.Dsl.Entity{
    name: :hddl_operator,
    describe:
      "Declares this skill's HDDL :action operator (parameters/precondition/effect) for " <>
        "the deterministic, non-LLM planning path.",
    target: AshA2A.HddlOperator,
    schema: @hddl_operator_schema,
    identifier: {:auto, :unique_integer}
  }

  @skill %Spark.Dsl.Entity{
    name: :skill,
    describe: "Overrides A2A projection metadata for an existing public Ash action.",
    examples: ["skill :echo, :read", "skill :echo, MyResource, :read"],
    target: AshA2A.Skill,
    schema: @skill_schema,
    args: [:name, {:optional, :resource}, :action],
    identifier: :name,
    entities: [arguments: [@argument], hddl_operators: [@hddl_operator]]
  }

  @a2a %Spark.Dsl.Section{
    name: :a2a,
    describe:
      "Optional residual A2A overrides. Public Ash actions are exposed without declarations.",
    entities: [@skill],
    schema: [
      semantic_requests: [
        type: :boolean,
        default: false,
        doc: """
        Explicitly opts this resource/domain into the semantic-compilation A2A
        surface (`AshA2A.Semantic.Compiler`). This is deliberately NOT a
        silent fallback for an unrecognized skill name or arbitrary free
        text -- v26.9.14's design decision is that semantic compilation is
        an explicit production A2A surface, never a surprise LLM invocation
        a caller stumbles into. Two gates must both be true before a real
        dispatch reaches `Compiler.compile/3`: (1) this option is `true` on
        the target resource/domain, and (2) the caller's inbound
        `AshA2A.Protocol.Message.metadata` sets `:semantic_request`/`"semantic_request"`
        to `true` (the same atom-then-string caller-facing convention
        `:skill` metadata already uses, via `AshA2A.MetadataKey`) -- a
        normal skill-targeted or unflagged free-text message never reaches
        the semantic compiler
        regardless of this setting.
        """
      ]
    ]
  }

  @authority %Spark.Dsl.Section{
    name: :authority,
    describe: "Declarative two-port gate policies and lease constraints for A2A actions.",
    schema: [
      gate: [
        type: {:one_of, [:two_port, :open, :disabled]},
        default: :two_port,
        doc:
          "Default admission gate applied to consequence-bearing actions. Enforced " <>
            "value: `:disabled` (the dispatcher refuses every consequence-bearing " <>
            "skill with `:authority_gate_disabled`). `:two_port` leaves the sole-DO " <>
            "anchor and kernel fence as the gate. `:open` has no defined behavior and " <>
            "is refused at compile time by `AshA2A.Verify`."
      ],
      lease_duration_ms: [
        type: :pos_integer,
        default: 60_000,
        doc:
          "Default lease lifetime in milliseconds: `AshA2A.Authority.Lease.for_command/2` " <>
            "given `subject: module` sets `expires_at = issued_at + " <>
            "AshA2A.Info.lease_duration_ms(module)` (an explicit `:ttl_ms` wins)."
      ]
    ]
  }

  @hooks %Spark.Dsl.Section{
    name: :hooks,
    describe: "Declarative binding of GraphLaw knowledge hooks to action lifecycle points.",
    schema: [
      pre_dispatch: [
        type: {:list, :atom},
        default: [],
        doc:
          "Hook identifiers evaluated before action dispatch. Resolved at dispatch " <>
            "through `config :ash_a2a, :dispatch_hooks, %{id => {Module, :fun}}`; an " <>
            "unresolvable id fails the dispatch closed."
      ],
      post_dispatch: [
        type: {:list, :atom},
        default: [],
        doc:
          "Hook identifiers evaluated after action execution (resolved like " <>
            "`pre_dispatch`; a failure is logged, not returned)."
      ]
    ]
  }

  @agent_card %Spark.Dsl.Section{
    name: :agent_card,
    describe: "v27.1.1 signed capability card metadata (A2A v1.0).",
    schema: [
      agent_did: [type: :string, required: false],
      gleif_elf: [type: :string, required: false],
      odrl_policy_uri: [type: :string, required: false],
      pqc_profile: [type: :atom, required: false],
      signature_alg: [type: :atom, required: false],
      wire_calver: [type: :integer, required: false],
      pccf_envelope_bytes: [type: :integer, required: false],
      canonicalization: [type: :atom, required: false],
      enforce_aaif_foundry?: [type: :boolean, default: false]
    ]
  }

  @capabilities %Spark.Dsl.Section{
    name: :capabilities,
    describe: "v27.1.1 declared protocol capabilities (streaming, push, async tasks).",
    schema: [
      mcp_tasks: [type: :boolean, default: true],
      a2a_v1: [type: :boolean, default: true]
    ]
  }

  @tasks %Spark.Dsl.Section{
    name: :tasks,
    describe: "v27.1.1 bijective 8<->5 A2A/MCP task lifecycle projection settings.",
    schema: [
      projection_mode: [type: {:one_of, [:bijective_8_5]}, default: :bijective_8_5]
    ]
  }

  @interactions %Spark.Dsl.Section{
    name: :interactions,
    describe: "v27.1.1 INPUT_REQUIRED / AUTH_REQUIRED elicitation pause settings.",
    schema: [
      require_art14_oversight?: [type: :boolean, default: true]
    ]
  }

  @transport %Spark.Dsl.Entity{
    name: :transport,
    describe: "v27.1.1 wire transport binding entry.",
    target: AshA2A.Dsl.Transport,
    schema: [
      protocol_version: [type: :string, required: true]
    ],
    identifier: {:auto, :unique_integer}
  }

  @transports %Spark.Dsl.Section{
    name: :transports,
    describe: "v27.1.1 wire transport bindings (HTTP+JSON, JSON-RPC, GenStage SSE).",
    entities: [@transport],
    schema: [
      allow_notifications_progress?: [type: :boolean, default: false],
      protocol_version: [type: :string, required: false]
    ]
  }

  @saga_membrane %Spark.Dsl.Section{
    name: :saga_membrane,
    describe: "v27.1.1 POWL 2.0 saga frontier binding and clean-room membrane enforcement.",
    schema: [
      enforce_powl2_binding?: [type: :boolean, default: false],
      wire_profile: [
        type: {:one_of, [:v27_clean_room, :a2a_v0_3_0, :mcp_2025_11_25]},
        default: :v27_clean_room
      ],
      legacy_compat?: [
        type: :boolean,
        default: false,
        doc:
          "QUARANTINED (DIV-LOUPE-04, 0xE864): setting legacy_compat?: true is quarantined and rejected by VerifyPowl2ActionBinding."
      ],
      ash_ai_prompt_loop?: [type: :boolean, default: false]
    ]
  }

  def sections,
    do: [
      @a2a,
      @authority,
      @hooks,
      @agent_card,
      @capabilities,
      @tasks,
      @interactions,
      @transports,
      @saga_membrane
    ]
end
