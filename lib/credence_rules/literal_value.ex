defmodule CredenceRules.LiteralValue do
  @moduledoc """
  Predicates for expressions that are a constant written out in the
  source, for rules that ask whether a branch or a function body does
  any work (`stub_function`, `failure_as_success`).
  """

  @doc """
  True for an atom (booleans and `nil` included), a number, a string
  without interpolation, `[]` and `%{}`.
  """
  @spec scalar_or_empty?(Macro.t()) :: boolean()
  def scalar_or_empty?(value) when is_atom(value) or is_number(value) or is_binary(value),
    do: true

  def scalar_or_empty?(value), do: empty_collection?(value)

  @doc "True for `[]` and `%{}`."
  @spec empty_collection?(Macro.t()) :: boolean()
  def empty_collection?([]), do: true
  def empty_collection?({:%{}, _, []}), do: true
  def empty_collection?(_value), do: false

  @doc """
  True for a tuple tagged `:ok` whose other elements all satisfy
  `scalar_or_empty?/1`: `{:ok, nil}`, `{:ok, []}`, `{:ok, 0, "none"}`.
  """
  @spec ok_tuple?(Macro.t()) :: boolean()
  def ok_tuple?({:ok, value}), do: scalar_or_empty?(value)

  def ok_tuple?({:{}, _, [:ok | [_ | _] = rest]}), do: Enum.all?(rest, &scalar_or_empty?/1)
  def ok_tuple?(_value), do: false
end
