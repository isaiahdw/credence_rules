defmodule CredenceRules.Pattern.LiveviewDbCallsOutsideMount do
  @moduledoc """
  Architecture rule: a Phoenix LiveView (or LiveComponent) module
  shouldn't call `Repo.*`, HTTP clients, or `Mailer` modules
  **directly** from any callback or helper function. Direct
  data-access calls in the view layer skip the context boundary —
  the same anti-pattern as `fat_controller`, but for LiveView.

  Companion to `liveview_query_in_mount`, which targets the
  specific `mount/3` double-fire performance bug. This rule
  targets the broader SRP concern: data loading belongs in a
  context (`MyApp.Accounts.list_users/0`), not inlined into a
  `handle_event/3` clause or a private LiveView helper.

  ## Bad

      defmodule MyAppWeb.UserLive do
        use Phoenix.LiveView

        def handle_event("delete", %{"id" => id}, socket) do
          # Repo call inlined into the view layer — skips Accounts context.
          user = Repo.get!(User, id)
          Repo.delete!(user)
          {:noreply, socket}
        end

        def handle_info({:user_updated, id}, socket) do
          # HTTP client called from the view — should be a context fn.
          {:ok, profile} = Req.get!("https://profiles/" <> id)
          {:noreply, assign(socket, profile: profile)}
        end
      end

  ## Good — delegate to a context

      defmodule MyAppWeb.UserLive do
        use Phoenix.LiveView

        def handle_event("delete", %{"id" => id}, socket) do
          :ok = MyApp.Accounts.delete_user(id)
          {:noreply, socket}
        end

        def handle_info({:user_updated, id}, socket) do
          {:ok, profile} = MyApp.Profiles.fetch(id)
          {:noreply, assign(socket, profile: profile)}
        end
      end

  ## Detection

  Inside a LiveView/LiveComponent module (detected via
  `use Phoenix.LiveView`, `use Phoenix.LiveComponent`, or the
  `use MyAppWeb, :live_view` / `:live_component` shape), any
  `def` / `defp` body that contains a call to a configured loader
  module is flagged. Defaults match `liveview_query_in_mount`:

  - `Repo`
  - `HTTPoison`, `Req`, `Finch`, `Tesla`
  - `Oban`

  Override via `:loader_modules`. Match is by trailing alias
  segment (so `MyApp.Repo` matches `Repo`).

  ## Why this is separate from `liveview_query_in_mount`

  - `liveview_query_in_mount` exists because `mount/3` fires
    **twice** — it's a performance-bug rule, gated on the
    `connected?(socket)` exemption.
  - This rule is about **SRP** — LiveView shouldn't talk to the
    persistence layer directly anywhere. No `connected?` exemption
    applies: a `Repo.delete!` inside `handle_event/3` is fine
    *performance-wise* (only fires when the event triggers) but
    skips the context boundary regardless.

  Both rules can fire on the same line (mount with a Repo call
  without connected?). They report different concerns; both reads
  are useful.

  ## Why advisory

  Some LiveViews legitimately own a small bit of state with no
  context wrapper (admin tools, internal dashboards). Treat
  findings as "should this load go through a context?" — not a
  hard cap.
  """

  use CredenceRules.Rule

  @do_not "Do not alias the loader under another name or call it through a pass-through wrapper module: the view still does its own data access."

  alias CredenceRules.LiveViewModule

  @impl true
  def priority, do: 451

  @impl true
  def check(ast, opts), do: LiveViewModule.scan(ast, opts, &scan_functions/2)

  # Every top-level def/defp of the module is in scope — the LiveView
  # callbacks (handle_event, handle_info, handle_params, render) and
  # any private helpers — except `mount/3` and `mount/4`, which belong
  # to `liveview_query_in_mount` (with its `connected?` exemption).
  # Within a module the last function's issue comes first.
  defp scan_functions(clauses, loaders) do
    clauses
    |> Enum.reject(&match?(%{name: :mount, arity: arity} when arity in [3, 4], &1))
    |> Enum.flat_map(&flag_if_loader_call(&1.body, &1.name, &1.arity, loaders))
    |> Enum.reverse()
  end

  defp flag_if_loader_call(nil, _name, _arity, _loaders), do: []

  defp flag_if_loader_call(body, name, arity, loaders) do
    case find_loader_calls(body, loaders) do
      [] -> []
      calls -> [build_issue(name, arity, calls, body)]
    end
  end

  defp find_loader_calls(body, loaders) do
    {_ast, calls} =
      Macro.prewalk(body, [], fn
        {{:., _, [{:__aliases__, _, segs}, fun]}, _, args} = node, acc
        when is_atom(fun) and is_list(args) ->
          if LiveViewModule.loader_alias?(segs, loaders),
            do: {node, [{segs, fun} | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    calls
    |> Enum.uniq()
    |> Enum.map(fn {segs, fun} ->
      "#{Enum.map_join(segs, ".", &Atom.to_string/1)}.#{fun}"
    end)
  end

  defp build_issue(name, arity, calls, body) do
    sample = calls |> Enum.take(3) |> Enum.join(", ")

    %Issue{
      rule: :liveview_db_calls_outside_mount,
      message:
        "LiveView function `#{name}/#{arity}` calls #{sample} directly. Data " <>
          "access belongs in a context module — delegate via a context fn " <>
          "(`MyApp.Accounts.list_users/0`) so the LiveView stays a view-layer " <>
          "concern. `mount/3` is exempt (see `liveview_query_in_mount`).",
      meta: %{
        line: body_line(body),
        function: name,
        arity: arity,
        calls: calls
      }
    }
  end

  # First metadata line we can find in the body — close enough to
  # point a reviewer at the right neighbourhood.
  defp body_line(body) do
    {_ast, lines} =
      Macro.prewalk(body, [], fn
        {_form, meta, _args} = node, acc when is_list(meta) ->
          case Keyword.get(meta, :line) do
            nil -> {node, acc}
            line -> {node, [line | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    case lines do
      [] -> nil
      _ -> Enum.min(lines)
    end
  end
end
