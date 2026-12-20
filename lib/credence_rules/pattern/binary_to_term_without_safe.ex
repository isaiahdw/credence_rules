defmodule CredenceRules.Pattern.BinaryToTermWithoutSafe do
  @moduledoc """
  Safety rule: `:erlang.binary_to_term/1,2` without the `:safe` option is
  a remote-code-execution risk on untrusted input.

  An attacker who controls the input bytes can craft a term that creates
  arbitrary atoms (atom-table exhaustion → permanent VM degradation),
  references arbitrary funs (with side effects on deserialization), or
  forges PIDs/refs to spoof intra-cluster messages. The `:safe` option
  rejects the dangerous shapes.

  This rule catches:

  - `:erlang.binary_to_term(bin)` — no opts at all
  - `:erlang.binary_to_term(bin, opts)` — opts list lacks `:safe`, or
    is not a literal list
  - the same calls as a pipe stage (`bin |> :erlang.binary_to_term()`)
  - a capture (`&:erlang.binary_to_term/1`)

  ## Not flagged

  - **Test code** — a file under a `test` directory or named
    `*_test.exs` decodes what the application itself produced.
  - **Input read from the process environment** — a call whose input
    expression contains `System.fetch_env!/1`, `System.fetch_env/1` or
    `System.get_env/1,2`. The environment is set by whoever starts the
    node.

  ## Bad

      :erlang.binary_to_term(payload)
      :erlang.binary_to_term(payload, [:used])

  ## Good

      :erlang.binary_to_term(payload, [:safe])
  """

  use CredenceRules.Rule

  alias CredenceRules.TestPath

  @env_readers [:fetch_env!, :fetch_env, :get_env]

  @impl true
  def priority, do: 480

  @impl true
  def check(ast, opts) do
    if TestPath.test_file?(opts), do: [], else: scan(ast)
  end

  defp scan(ast) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        # A pipe stage: the piped value is the first argument.
        {:|>, _, [input, {{:., _, [:erlang, :binary_to_term]}, meta, args}]}, acc when is_list(args) ->
          {input, flag_call(meta, [input | args], acc)}

        {:&, _, [{:/, _, [{{:., _, [:erlang, :binary_to_term]}, meta, _}, arity]}]}, acc ->
          {[], [build_issue(meta, arity) | acc]}

        {{:., _, [:erlang, :binary_to_term]}, meta, args} = node, acc when is_list(args) ->
          {node, flag_call(meta, args, acc)}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp flag_call(meta, [input | _] = args, acc) do
    if safe_opts?(args) or from_environment?(input),
      do: acc,
      else: [build_issue(meta, length(args)) | acc]
  end

  defp flag_call(meta, [], acc), do: [build_issue(meta, 0) | acc]

  defp safe_opts?([_bin, opts]) when is_list(opts), do: :safe in opts
  # No opts, or opts that are not a literal list.
  defp safe_opts?(_), do: false

  defp from_environment?(input) do
    {_ast, found?} =
      Macro.prewalk(input, false, fn
        {{:., _, [{:__aliases__, _, [:System]}, fun]}, _, _} = node, _ when fun in @env_readers ->
          {node, true}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp build_issue(meta, arity) do
    %Issue{
      rule: :binary_to_term_without_safe,
      message:
        "`:erlang.binary_to_term/#{arity}` without `[:safe]` opts is " <>
          "an RCE / atom-table-exhaustion risk on untrusted input. Pass " <>
          "`[:safe]` (or extend the existing opts list) unless the input " <>
          "is known-trusted (e.g. from your own ETS table).",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
