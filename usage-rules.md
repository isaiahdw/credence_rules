# credence_rules usage rules

`credence_rules` is a static-analysis catalog for Elixir, run with
`mix credence.check`. Write code that passes it.

## Working with the check

- Run `mix credence.check --changed` before finishing a change. It
  reports findings on the lines that differ from the default branch.
  `mix credence.check` reports the whole project.
- `--format ai` prints JSON. Each finding carries `hint` (the fix),
  `carve_outs` (the cases where the rule is wrong) and `docs_url`.
- Fix the code a finding points at. Read `carve_outs` first: when one
  applies, the finding is a false positive and the code stays.
- Do not rewrite code into a different shape only to stop a rule from
  matching. The defect is still there.
- Suppress a false positive with a comment on the line above,
  stating why: `# credence:<rule> — <reason>`. A whole file takes
  `# credence-file:<rule> — <reason>`. A directive without a reason,
  with an unknown rule name, or that suppresses nothing is itself
  reported.
- Do not add a finding to the baseline file to make a run pass.

## Concurrency

- `application_get_env_at_compile_time`: `Application.get_env/2,3` evaluated at module-level (in an `@attribute` or alongside `defdelegate to:`) captures the *build-time* value, not the runtime value.
- `application_put_env_in_code`: `Application.put_env/2,3,4` belongs in config files (`config/*.exs`, `config/runtime.exs`) and test setup, not in `lib/` source code.
- `conditional_supervisor_child`: Don't conditionally include children in a supervisor's child list via `if`/`unless`/`case`/`cond`.
- `ets_extract_then_enum`: `:ets.tab2list/1 |> Enum.{filter,map,sort,...}` pulls the entire table into the calling process's heap and then filters there.
- `ets_owner_lifecycle_mismatch`: An `init/1` that creates an ETS table and then returns `:ignore` destroys the table the moment it returns.
- `genserver_as_kv_store`: A `use GenServer` module whose entire public API is `get/put/delete/...` is a key-value store implemented as a process — almost always the wrong tool.
- `genserver_handle_call_explosion`: A GenServer with many `handle_call` clauses handling unrelated subjects is doing too many things in one process.
- `genserver_receive_block`: A bare `receive do … end` inside a `use GenServer` module bypasses the framework's message dispatch.
- `genserver_self_call_deadlock`: `GenServer.call(self(), …)` (or `__MODULE__`) inside a GenServer callback is a guaranteed deadlock.
- `genserver_with_immutable_state`: Targets the "calculator wrapped in a GenServer" pattern — a module that `use GenServer` but never mutates state and doesn't own a runtime resource.
- `no_genserver_callback_missing_impl`: Requires `@impl true` (or `@impl GenServer`) on every GenServer callback definition.
- `no_send_self_in_init`: `send(self(), msg)` inside `init/1` should be `{:ok, state, {:continue, msg}}` instead.
- `persistent_term_abuse`: Inside a `use GenServer` module, `:persistent_term.put/2,3` anywhere other than `init/1` treats `:persistent_term` like a mutable dictionary.
- `process_dict_in_genserver`: `Process.put/2` and `Process.get/1,2` inside a module that `use GenServer` is state-management-by-side-channel.
- `process_whereis_for_liveness`: `Process.whereis/1` used as an "is process alive?" check has a time-of-check-vs-time-of-use race.
- `sleep_in_genserver_callback`: `Process.sleep/1` / `:timer.sleep/1` inside a GenServer callback blocks the *entire* mailbox.
- `task_await_in_genserver_callback`: `Task.await/1,2`, `Task.await_many/1,2`, and `Task.yield/1,2` inside a GenServer callback are thread/join thinking.
- `task_supervisor_without_down_handling`: `Task.Supervisor.async_nolink/2,3` inside a GenServer module requires `handle_info/2` clauses for both the success message (`{ref, result}`) and the failure message (`{:DOWN, ref, :process, _, reason}`).
- `unnamed_registry_or_dynamic_supervisor`: A `Registry`, `DynamicSupervisor`, `Task.Supervisor` or `Phoenix.PubSub` started under a supervisor needs a `name:`.
- `unsupervised_spawn`: Bare `spawn*` and bare `Task.start*` create unsupervised processes that escape OTP lifecycle management.

## Safety

- `alternative_return_types`: A function should return a single, consistent shape.
- `atom_interpolation`: `:"prefix_#{value}"` mints a new atom for every distinct interpolated value.
- `bang_function_that_doesnt_raise`: A function defined as `def foo!(...)` must be able to raise on failure.
- `binary_to_term_without_safe`: `:erlang.binary_to_term/1,2` without the `:safe` option is a remote-code-execution risk on untrusted input.
- `dual_key_access`: `map[:k] || map["k"]` — accessing the same map with both an atom key AND its string equivalent as a fallback — is a signal that the data shape at this boundary isn't normalized.
- `empty_map_pattern_as_shape_claim`: `%{}` in a pattern position matches **every map**, including ones missing the keys the body assumes exist.
- `failure_as_success`: A handler that catches every failure must not answer with a bare success value.
- `false_success_error`: A validation function must not answer "success" on the branch where the thing it checked failed.
- `function_level_else`: A function body must not carry an `else` block on its own.
- `jason_decode_atom_keys`: A JSON decoder must not turn every object key into a new atom.
- `missing_external_resource`: A module that reads a file while it compiles must declare the file with `@external_resource`.
- `mix_shell_outside_mix_task`: `Mix.shell()` and `Mix.raise/1,2` belong inside Mix tasks.
- `non_assertive_map_access`: `map[:atom_key]` with a literal atom key silently returns `nil` when the key is missing — usually a bug.
- `path_expand_priv`: `Path.expand` applied to a `:code.priv_dir/1` result is fragile in releases, and so is reaching `priv/` from `__DIR__` at runtime.
- `raise_without_module`: `raise "some string"` becomes a `RuntimeError`.
- `reraise_without_stacktrace`: `reraise/2,3` exists to re-throw an exception while **preserving its original stack trace**.
- `rescue_catch_all`: `rescue _` or `rescue _name -> …` matches every exception, including ones that the code wasn't designed to handle (OOM, KeyError on a typo, atom-table exhaustion, programmer bugs).
- `rescue_without_reraise`: A `rescue` clause that calls `Logger.<level>` (or similar) but neither re-raises nor returns the exception is swallowing the failure.
- `string_to_atom_unsafe`: `String.to_atom/1` and `:erlang.binary_to_atom/1,2` silently grow the atom table.
- `struct_modified_before_changeset`: A field must not be written onto the struct on its way into a changeset function.
- `stub_function`: A function that only raises "not implemented", or only returns a placeholder value under a TODO comment, is unwritten.
- `tagged_tuple_elem_access`: Code that destructures `{:ok, value}` / `{:error, reason}` style tuples via `elem/2` is almost always doing it the wrong way.
- `truthy_guard_non_boolean`: A `when` guard must evaluate to the **literal boolean `true`** for the clause to match.
- `try_rescue_with_safe_alternative`: A `try/rescue` whose body calls a function that ships a non-raising sibling (`String.to_integer/1` → `Integer.parse/1`, `Jason.decode!/1` → `Jason.decode/1`, `Map.fetch!/2` → `Map.fetch/2`, etc.) is an "I don't know Elixir's API" tell.
- `unsafe_assertive_match_on_fallible_result`: A top-level `{:ok, value} = fallible_call()` match crashes with `MatchError` when the call returns `{:error, _}`.
- `useless_try`: `try do ...

## Test Quality

- `assert_element_never_fails`: `assert element(view, selector)` passes whether or not the selector matches anything.
- `assert_enum_all`: Test-quality rule (advisory): `assert Enum.all?(enum, fun)` collapses every element's truth value into a single boolean, so the failure message tells you nothing about which element failed.
- `assert_match_question`: `assert match?(pattern, expr)` should be `assert pattern = expr` when there's only one pattern being asserted.
- `conditional_assertion`: An assertion that holds on more than one outcome, or that runs on one outcome only.
- `no_test_without_assertion`: Flags `test "..." do ...
- `no_trivially_truthy_assertion`: Flags `assert`/`refute` calls whose argument is statically truthy (or falsy) — the macro will pass regardless of the system under test.
- `process_sleep_in_test`: Flags `Process.sleep/1` inside files that `use ExUnit.Case` (or `ExUnit.CaseTemplate`).
- `real_external_client_in_test`: A `test "..."` block that calls a real external HTTP client (`Req`, `HTTPoison`, `Finch`, `Tesla`, `Mint`, `Hackney`) without any Mox setup in the file.
- `rescue_swallow_in_test`: A `try` inside a test whose catch-all clause returns a value, so a crash in the code under test passes.
- `test_name_body_mismatch`: The test name promises a behaviour the body has no way to observe.
- `vacuous_test`: A test whose body never calls application code.
- `vague_test_name`: A `test "..."` whose name is too vague to tell a reader what's being verified.
- `weak_type_assertion`: The only assertion a test makes about a value is its type.

## Architecture

- `circular_module_dependency`: Detects cycles in the module dependency graph.
- `fat_controller`: A Phoenix controller is a thin glue layer between HTTP and a context.
- `forbidden_module_dependency`: Config-driven layer enforcement.
- `hub_module`: A module that's depended on by many other modules (high fan-in) becomes a bottleneck for change.
- `iosp_mixed_function`: Integration / Operation Segregation Principle (Ralf Westphal's Flow Design).
- `iosp_normalizer_side_effects`: A function whose name signals "normalise / parse / convert this value" — `normalize_*`, `parse_*`, `to_*`, `from_*`, `cast_*`, `serialize_*`, `deserialize_*`, `format_*` — should be a **pure transformation** from its arguments to its return value.
- `iosp_predicate_side_effects`: A function whose name ends in `?` is a predicate.
- `large_defstruct`: A `defstruct` that conflates multiple sub-entities under one struct.
- `layer_violation`: Named layers with one allowed dependency direction.
- `liveview_db_calls_outside_mount`: A Phoenix LiveView (or LiveComponent) module shouldn't call `Repo.*`, HTTP clients, or `Mailer` modules **directly** from any callback or helper function.
- `liveview_query_in_mount`: Architecture / performance rule: a Phoenix LiveView's `mount/3` is called **twice** — once for the initial HTTP render and once when the WebSocket reconnects.
- `logger_call_in_mix_task`: `Logger.<level>` calls inside `Mix.Tasks.*` modules are usually wrong-tool-for-the-layer.
- `module_instability`: A module's **instability** is `fan_out / (fan_in + fan_out)`.
- `module_that_re_exports_only`: A module whose every public function is a one-line delegation to another module exists solely to flatten a namespace.
- `module_with_many_use_statements`: A `defmodule` with five or more `use Foo` statements is the LLM "kitchen sink" tell — pull in everything and hope something sticks.
- `no_internal_module_crossing`: A module named `*.Internal.*` is a deliberate internal API for its parent context.
- `option_branched_function`: A function whose `opts` argument is doing manual dispatch via `case opts[:mode]` (or equivalent keyword lookup) is two or three functions in a trench coat.
- `oversized_message_handler_module`: A module that defines too many message-handler clauses — `handle_info` + `handle_call` + `handle_cast` + `handle_event` summed — is doing too many things.
- `schema_with_business_logic`: An Ecto schema module (one that has a `schema "table" do ...
- `unguarded_subscribe_in_mount`: `mount/3` must subscribe to PubSub topics only on the connected socket.

## DRY

- `cross_file_duplicate_block`: The same normalised code appearing in two or more scanned files.
- `cross_file_near_duplicate`: Two functions in different files that are almost, but not exactly, the same — a copy that was then edited in a few places.
- `repeated_case_arm_body`: Within a single `case`, two (or more) clauses whose bodies are structurally identical signal that the clauses can be merged.
- `repeated_subtree_in_function`: Within a single function body, the same normalised AST subtree appearing 2+ times signals an extract-a-helper opportunity.
- `repeated_subtree_in_module`: Within a single module, the same normalised AST subtree appearing across two or more `def` / `defp` bodies signals an extract-a-private-function opportunity.
- `wildcard_import`: `import Foo` without `:only` brings every public function from `Foo` into local scope.

## Documentation

- `boilerplate_doc_params`: Flags `@doc` strings with a `## Parameters` / `## Args` section that lists conventional Phoenix arg names (`conn`, `params`, `socket`, `assigns`) alongside stock descriptions that merely restate the signature.
- `doc_false_on_public_function`: Multiple `@doc false` on public `def`s inside one module is cargo-culted hiding — typically copy-pasted from Phoenix generators or LLM output that's trying to "make the API look private without committing to `defp`."
- `io_inspect_in_lib`: `IO.inspect/1,2` in `lib/` code is almost always a debugging artifact that was meant to be removed.
- `narrator_comment`: Flags inline narration in first-person plural ("we") or with "Let's" / "Here we" — a hallmark of LLM-generated code that describes what the next line does instead of why it does it.
- `narrator_doc`: Flags `@moduledoc` / `@doc` strings whose first line is the shape *"This <noun> <verb> …"* — narrator docs that restate the name.
- `no_todo_or_roadmap_comment`: Flags **forward-looking** work markers — TODO / FIXME / HACK / "Phase N" / "follow-up" / "we'll add … later" — that turn source files into informal project trackers.
- `obvious_comment`: Flags short verb-then-article comments that restate the next line of code with no technical detail.
- `placeholder_elision_comment`: A comment must not stand in for code that was left out.
- `spec_returns_any`: `@spec` declarations whose return type is `any()` (or the equivalent alias `term()`) carry no information.
- `stale_reference_comment`: Flags backward-looking references that decay as the codebase evolves — PR/issue/commit numbers, version markers, "fixed in / regression from / previously / originally" narration.
- `step_comment`: Flags `# Step N: …` bookkeeping inside a single function.

## Naming

- `def_is_prefix`: The `is_` prefix on a function name is reserved for guards.
- `manager_service_module_name`: Discourages OOP-style "service / manager / helper / utility / common / shared" module-name suffixes.
- `unaliased_module_use`: A fully-qualified module name used **3+ times in one function body** without an `alias` is noise.

## Idioms

- `boolean_case_over_value_case`: `case <boolean-predicate>(value) do true -> use(value); false -> default end` is a strong LLM tell.
- `boolean_flag_argument`: A function with a **boolean flag parameter** — a default argument whose default is `true` or `false` — usually does two things bolted together behind a switch.
- `case_arg_could_be_function_clauses`: A function that immediately `case`s on one of its arguments — and does NOTHING else — is just function-head pattern matching with extra ceremony.
- `case_destructure_should_be_function_clause`: A function whose whole body is a two-arm `case` that destructures one input and falls through to a simple error — the LLM habit of writing pattern-matching as a `case` instead of using function-head clauses.
- `case_with_single_wildcard_arm`: A `case` with a single `_ -> body` arm is unconditional and should be `body` (with the subject expression evaluated for side effects if needed).
- `cond_shape_checks_should_case`: A `cond` whose branches test the SHAPE of a value (`is_*` predicates, `Map.has_key?`, etc.) and then extract from that value is a `case` written backwards.
- `enum_each_assigned`: `Enum.each/2` always returns `:ok`.
- `enum_into_for_map_new`: `Enum.into(pairs, %{})` (and the 3-arg `Enum.into(source, %{}, fun)`) is just `Map.new/1,2` with extra ceremony.
- `filter_then_first`: `Enum.filter/2` only to take the first match scans the **whole** collection and builds the full result list, then keeps one element.
- `flat_map_filter`: `Enum.flat_map(fn x -> if cond, do: [x], else: [] end)` is `Enum.filter/2` wearing a costume.
- `hd_or_tl_call`: `hd/1` and `tl/1` are remnants of the imperative "get-the-first-element / get-the-rest-of-the-list" mental model.
- `identity_passthrough`: A `case` whose every clause returns exactly what it matched is a no-op — just return the expression directly.
- `if_value_else_nil`: `if value, do: value, else: nil` (or `if value, do: value`, which is equivalent at the AST level after macro expansion) is almost always redundant.
- `length_list_for_emptiness`: `length(list) == 0` (or any comparison against literal `0`) walks the entire list to compute a value that pattern matching answers in constant time.
- `list_append_in_reduce`: `acc ++ [x]` inside `Enum.reduce` is quadratic.
- `list_check_then_head_tail`: Code that checks "is this list non-empty?" then reaches for `hd/1`, `tl/1`, `List.first/1`, or `Enum.at(list, 0)` is doing in two steps what `[head | tail]` pattern matching does in one — and with better error messages.
- `magic_timeout_literal`: Integer literals in timer / timeout positions should be module attributes (or function args), not magic numbers.
- `map_has_key_then_get`: `if Map.has_key?(map, key), do: Map.get(map, key)` is an imperative-style lookup that Elixir's pattern matching handles cleaner.
- `match_test_then_extract`: `match?/2` is for **testing** whether a value matches a pattern.
- `nested_calls_should_pipe`: Three or more function calls nested through the **first argument** thread one value inside-out.
- `nested_ok_error_cases_could_with`: Nested `case` chains over `{:ok, _}` / `{:error, _}` are exactly the shape `with` was designed for.
- `nil_check_else_uses_value`: Explicit nil checks (`if is_nil(x)`, `if x == nil`, `if x != nil`) followed by a branch that uses `x` as a value is the verbose form of pattern matching.
- `nil_predicate_lambda`: `Enum.filter` / `Enum.reject` whose lambda just checks `x == nil` / `x != nil` / `is_nil(x)` should use the `is_nil/1` guard capture directly.
- `query_in_enum_map`: Performance / boundary rule: a `Repo.<fun>` call inside an `Enum.map`/`Enum.each`/`Enum.flat_map`/etc.
- `reduce_as_map`: `Enum.reduce(enum, [], fn x, acc -> [f(x) | acc] end)` reinvents `Enum.map/2` — and `Enum.reduce(enum, [], fn x, acc -> acc ++ [f(x)] end)` reinvents it badly (O(n²) list concatenation).
- `repo_all_then_filter`: Performance / boundary rule: `Repo.all(query) |> Enum.filter(...)` loads every row from the database into the BEAM heap and then filters in-process.
- `side_effect_in_pipe`: A `Logger.*` or `IO.puts`/`write`/`warn` call used as a **non-terminal** stage in a pipe.
- `single_stage_pipe`: `x |> foo()` with no further pipe stages is a pipe in costume.
- `sort_then_take_first`: Sorting a collection just to grab one end of it is `O(n log n)` to answer an `O(n)` question.
- `static_apply`: `apply/3` whose module *and* function are compile-time literals should be a direct call.
- `string_concat_in_reduce`: `acc <> str` inside `Enum.reduce` is quadratic.
- `string_length_for_emptiness`: `String.length(s) == 0` (or any comparison against literal `0`) walks the entire string to compute a value that `byte_size(s) == 0` answers in constant time.
- `truthy_access_reused_in_body`: An `if` that gates on a value, then the body re-reads the same value.
- `unused_enum_operation`: An `Enum.map`/`Enum.filter`/`Enum.reduce`/etc.
- `with_complex_else`: Idiomatic rule (advisory): a `with` block whose `else` has many arms is doing too many unrelated things in one chain.
- `with_identity_do`: A `with` whose `do` block just returns the value the final `<-` matched is ceremony around a function call.
- `with_identity_else`: A `with` whose `else` clauses all return exactly what they matched is doing nothing — drop the `else`.
