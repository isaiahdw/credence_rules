defmodule CredenceRules.Pattern.TryRescueWithSafeAlternative do
  @moduledoc """
  Safety rule: a `try/rescue` whose body calls a function
  that ships a non-raising sibling (`String.to_integer/1` →
  `Integer.parse/1`, `Jason.decode!/1` → `Jason.decode/1`, `Map.fetch!/2`
  → `Map.fetch/2`, etc.) is an "I don't know Elixir's API" tell.

  Using the safe alternative makes the failure case visible in the
  return type and removes the cost of building / unwinding an exception.

  ## Bad

      try do
        String.to_integer(value)
      rescue
        _ -> nil
      end

  ## Good

      case Integer.parse(value) do
        {int, ""} -> int
        _ -> nil
      end

  ## Detection

  Each top-level statement of the `try` body is read, the first match
  wins. A statement matches when it is a recognised call, written
  directly, bound (`_ = String.to_integer(value)`), or as the last
  stage of a pipe (`params |> Map.get("page") |> String.to_integer()`).
  Calls nested deeper — an argument of another call, a branch of a
  `case` — are not read.

  ## Recognised pairs

  | Raising                  | Safe alternative              |
  |--------------------------|-------------------------------|
  | `String.to_integer/1`    | `Integer.parse/1`             |
  | `String.to_float/1`      | `Float.parse/1`               |
  | `String.to_atom/1`       | `String.to_existing_atom/1`   |
  | `Jason.decode!/1,2`      | `Jason.decode/1,2`            |
  | `JSON.decode!/1`         | `JSON.decode/1`               |
  | `Map.fetch!/2`           | `Map.fetch/2`                 |
  | `Keyword.fetch!/2`       | `Keyword.fetch/2`             |
  | `Enum.fetch!/2`          | `Enum.fetch/2` or `Enum.at/2` |
  | `File.read!/1`           | `File.read/1`                 |
  | `File.write!/2,3`        | `File.write/2,3`              |

  Ported from
  [`ExSlop.Check.Refactor.TryRescueWithSafeAlternative`](https://hex.pm/packages/ex_slop).
  """

  use CredenceRules.Rule

  @do_not "Do not pipe into the raising call or wrap its result in a tuple inside the `try`: the exception is still used for control flow."

  alias CredenceRules.AstKeyword

  @raising %{
    {:String, :to_integer, 1} => "Integer.parse/1",
    {:String, :to_float, 1} => "Float.parse/1",
    {:String, :to_atom, 1} => "String.to_existing_atom/1",
    {:Jason, :decode!, 1} => "Jason.decode/1",
    {:Jason, :decode!, 2} => "Jason.decode/2",
    {:JSON, :decode!, 1} => "JSON.decode/1",
    {:Map, :fetch!, 2} => "Map.fetch/2",
    {:Keyword, :fetch!, 2} => "Keyword.fetch/2",
    {:Enum, :fetch!, 2} => "Enum.fetch/2 (or Enum.at/2)",
    {:File, :read!, 1} => "File.read/1",
    {:File, :write!, 2} => "File.write/2",
    {:File, :write!, 3} => "File.write/3"
  }

  @impl true
  def priority, do: 600

  @impl true
  def check(ast, _opts) do
    {_ast, issues} =
      Macro.prewalk(ast, [], fn
        {:try, meta, [kw]} = node, acc when is_list(kw) ->
          if AstKeyword.has_key?(kw, :rescue) do
            case find_raising(AstKeyword.get(kw, :do)) do
              {raising, safe} -> {node, [build_issue(meta, raising, safe) | acc]}
              nil -> {node, acc}
            end
          else
            {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(issues)
  end

  defp find_raising(nil), do: nil
  defp find_raising({:__block__, _, exprs}), do: Enum.find_value(exprs, &raising_statement/1)
  defp find_raising(expr), do: raising_statement(expr)

  defp raising_statement({:=, _, [_lhs, rhs]}), do: raising_statement(rhs)

  # The last stage of a pipe takes the piped value as its first argument.
  defp raising_statement({:|>, _, [_lhs, rhs]}), do: raising_call(rhs, 1)
  defp raising_statement(expr), do: raising_call(expr, 0)

  defp raising_call({{:., _, [{:__aliases__, _, [mod]}, fun]}, _, args}, piped)
       when is_list(args) and is_atom(mod) and is_atom(fun) do
    arity = length(args) + piped

    case Map.fetch(@raising, {mod, fun, arity}) do
      {:ok, safe} -> {"#{mod}.#{fun}/#{arity}", safe}
      :error -> nil
    end
  end

  defp raising_call(_expr, _piped), do: nil

  defp build_issue(meta, raising, safe) do
    %Issue{
      rule: :try_rescue_with_safe_alternative,
      message: "`try/rescue` around `#{raising}` — use `#{safe}` instead.",
      meta: %{line: Keyword.get(meta, :line)}
    }
  end
end
