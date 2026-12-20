# credence-file:hub_module — the Rule behaviour is the shared contract every
#   catalog rule `use`s, so its high fan-in is the catalog scaling by design
#   rather than a god-module
# credence-file:doc_false_on_public_function — the accessors are injected into
#   each rule module by `__before_compile__` for the analyser to call; they are
#   not part of any rule's documented API
defmodule CredenceRules.Rule do
  @moduledoc """
  Thin wrapper around `Credence.Pattern.Rule` for this catalog.

  Responsibilities:

  1. **Default `fix_patches/2`.** Every rule here is check-only —
     no auto-fixes — so without the default, every rule module
     triggers `function fix_patches/2 required by behaviour
     Credence.Pattern.Rule is not implemented` at compile time. CI
     runs with `--warnings-as-errors`, so each rule needs the
     callback present. Marked `defoverridable` so a rule that
     wants auto-fix support later can override.

  2. **`@severity` / `@confidence` module attributes.** Rules can
     declare per-rule severity/confidence overrides that the
     wrapper exposes as `severity/0` / `confidence/0` functions.
     The analyser reads these to build the enriched finding
     shape. Without the attributes, defaults come from
     `CredenceRules.Finding`.

  3. **`@hint` / `@carve_outs` module attributes.** Rules can
     declare a structured fix recommendation and a list of
     well-known carve-outs (cases where the rule would be wrong).
     The AI format surfaces these alongside `:message` so an LLM
     agent can act on the finding without re-parsing English from
     the prose message. The text and github formats stay terse —
     hints are agent-targeted, message stays human-targeted.

     `@do_not` names the rewrite that would stop the rule from matching
     while leaving the defect in place (`"Do not switch to Map.get/2:
     a missing key still yields nil"`), so an agent does not silence
     the finding that way.

  4. **`@upstream_equivalents` module attribute.** A list of upstream
     Credence rule atoms that report the same defect with the same
     advice. When one of them reports a line, the analyser drops this
     rule's finding on that line, so the defect is reported once. The
     rule still reports the shapes the upstream rule does not match. A
     finding that sets `meta.last_line` yields to an upstream report on
     any line from `meta.line` through it.

         @upstream_equivalents [:no_list_append_in_reduce]

  5. **`@supersedes` module attribute.** A list of rules of this
     catalog that report the same defect in more general terms. Where
     this rule reports a line, the analyser drops their findings on
     that line, so the specific finding is the one reported. Name a
     rule here only when this rule's severity and confidence are at
     least as high as its own.

         @supersedes [:raise_without_module]

  Usage:

      defmodule CredenceRules.Pattern.Foo do
        use CredenceRules.Rule

        @severity :high
        @confidence :medium

        @hint \"""
        Split the GenServer by concern: extract the cache handlers
        into `MyApp.Cache` and the config handlers into `MyApp.Config`.
        Each new GenServer registers with its own `name: __MODULE__`.
        \"""

        @carve_outs [
          "Per-instance GenServers (registered via {:via, Registry, ...}) — see :max_handle_call_per_instance",
          "ETS-owning GenServers whose reads bypass the mailbox — see :max_handle_call_read_bypass"
        ]

        @impl true
        def check(ast, _opts), do: []
      end

  Every attribute is optional. When absent, the analyser
  uses defaults (severity from category, confidence from heuristic
  table, hint/do_not/carve_outs/upstream_equivalents/supersedes left as nil/[]).
  """

  defmacro __using__(opts) do
    quote do
      use Credence.Pattern.Rule, unquote(opts)

      # Pick up module attributes. Defaults to `nil` (severity /
      # confidence / hint) or `[]` (carve_outs); the wrapper
      # treats nil/[] as "no per-rule override, use the default."
      Module.register_attribute(__MODULE__, :severity, persist: false)
      Module.register_attribute(__MODULE__, :confidence, persist: false)
      Module.register_attribute(__MODULE__, :hint, persist: false)
      Module.register_attribute(__MODULE__, :carve_outs, persist: false)
      Module.register_attribute(__MODULE__, :do_not, persist: false)
      Module.register_attribute(__MODULE__, :upstream_equivalents, persist: false)
      Module.register_attribute(__MODULE__, :supersedes, persist: false)

      @before_compile CredenceRules.Rule

      @impl Credence.Pattern.Rule
      def fix_patches(_ast, _opts), do: []

      defoverridable fix_patches: 2
    end
  end

  defmacro __before_compile__(env) do
    severity = Module.get_attribute(env.module, :severity)
    confidence = Module.get_attribute(env.module, :confidence)
    hint = Module.get_attribute(env.module, :hint)
    carve_outs = Module.get_attribute(env.module, :carve_outs) || []
    do_not = Module.get_attribute(env.module, :do_not)
    upstream_equivalents = Module.get_attribute(env.module, :upstream_equivalents) || []
    supersedes = Module.get_attribute(env.module, :supersedes) || []

    quote do
      @doc false
      def severity, do: unquote(severity)

      @doc false
      def confidence, do: unquote(confidence)

      @doc false
      def hint, do: unquote(hint)

      @doc false
      def carve_outs, do: unquote(carve_outs)

      @doc false
      def do_not, do: unquote(do_not)

      @doc false
      def upstream_equivalents, do: unquote(upstream_equivalents)

      @doc false
      def supersedes, do: unquote(supersedes)
    end
  end
end
