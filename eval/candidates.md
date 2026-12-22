# Rule candidates

Problems the catalog does not report, found by reading ten `lib` files
each in `glamscribe` and `snap_vault` at the commits in `corpus.json`.
Locations are file name and line in those projects. Counts cover the
files read. No candidate has been prototyped: "decidable" is a
judgement from the shape of the code.

## Candidate rules, ranked by occurrences

Decidable: **1F** = one file's AST, **XF** = needs cross-file, **T** = needs types or runtime.

| # | Name | Detects | Count | Locations | Decidable | Main false-positive risk |
|---|---|---|---|---|---|---|
| 1 | `stringly_error_reason` | `{:error, "text #{x}"}`: an interpolated string as the error reason | 13 | search.ex 128, 133, 138, 344, 348, 366, 370; content_extractor.ex 159, 164, 177, 182, 196, 201 | 1F | Functions whose contract is a user-facing message |
| 2 | `inspect_rescued_exception` | `inspect(e)` where `e` is bound by `rescue`; use `Exception.message/1` or `Exception.format/3` | 13 | search.ex 84, 137, 138, 348; content_extractor.ex 163, 164, 181, 182, 200, 201; image_captioning.ex 212, 245; text_embedding.ex 168 | 1F | Debug logs that want the struct |
| 3 | `unused_public_function` | public `def` with no call, capture or behaviour reference in the project | 11 | content_extractor.ex 116, 140; file_uploader.ex 4, 25, 29; search.ex 180, 198; text_embedding.ex 52, 106; image_captioning.ex 85, 122 | XF | Library APIs, behaviour callbacks, `apply`, calls from templates and config |
| 4 | `try_wraps_function_body` | `def f do try do … rescue … end end`; use the function-level `rescue` | 9 | search.ex 326; content_extractor.ex 150, 169, 187, 237, 275; image_captioning.ex 201, 219; index.ex 1320 | 1F | None of note |
| 5 | `case_error_passthrough` | `case` with one `{:ok, _}` arm and an arm returning its match unchanged (`error -> error`, `{:error, r} -> {:error, r}`); a `with` | 8 | content_extractor.ex 50, 62; image_captioning.ex 207; text_embedding.ex 38, 92; download_limiter.ex 41; library.ex 65; manifest_requests.ex 442 | 1F | Three-or-more-arm cases where the explicit arm documents the contract |
| 6 | `multi_write_without_transaction` | one function with two or more `Repo` writes (or a write plus `Oban.insert`) outside `Repo.transaction`/`Ecto.Multi` | 8 | library.ex 137, 233; manifest_requests.ex 292, 305, 448, 586; institutions.ex 179, 190 | 1F (XF to see writes behind context calls) | Idempotent upserts and writes that are meant to be independent |
| 7 | `manual_assigns_before_heex` | `assigns = %{...}` followed by `~H` in the same function | 7 | index.ex 1088, 1108, 1164, 1189, 1211, 1229, 1257 | 1F | Near zero; `assigns = assign(assigns, …)` must stay allowed |
| 8 | `test_only_code_in_lib` | public function or branch whose comment/doc says "test helper", "(tests)", "in test mode", or that reads a `mock_*` config flag | 7 | response_cache.ex 79, 94; manifest_store.ex 214; viewer_demand.ex 47, 57; download_limiter.ex 48; image_captioning.ex 130; text_embedding.ex 114 | 1F (comment text) | Relies on wording; dependency-injection options are legitimate |
| 9 | `conditional_rebind_else_self` | `x = if c, do: f(x), else: x` and `\|> then(fn x -> if c, do: f(x), else: x end)` | 6 | download_controller.ex 195, 198; institutions.ex 328, 365; search.ex 387; content_extractor.ex 302 | 1F | Accepted idiom in Ecto query composition |
| 10 | `utc_now_then_truncate` | `DateTime.utc_now() \|> DateTime.truncate(u)`; `utc_now(u)` exists since 1.15 | 3 read (8 in glamscribe) | institutions.ex 171; manifest_store.ex 48, 189 | 1F | Projects supporting Elixir < 1.15 |
| 11 | `doc_example_arity_mismatch` | `iex>` example in a `@doc` calls the documented function with an arity the function does not have | 4 | vault.ex 85, 123, 147, 169 | 1F | Default arguments (must count them) |
| 12 | `check_then_insert` | `Repo.get_by`/`Repo.exists?` as a condition with `Repo.insert` in the taken branch, no `on_conflict`, lock or constraint handling | 3 | manifest_requests.ex 91, 94, 521 | 1F | A unique index plus an accepted crash |
| 13 | `file_exists_then_use` | `File.exists?(p)` guarding `File.read`/`rm`/`send_file` on the same path | 3 | file_controller.ex 13; image_captioning.ex 50; index.ex 1280 | 1F | Guarding a call that has no error tuple (`send_file`) |
| 14 | `ok_only_return` | function whose every return is `{:ok, _}` | 3 | file_uploader.ex 4; index.ex 978; search.ex 152 | 1F | Behaviour callbacks and uniform-interface clauses |
| 15 | `error_arm_returns_empty_default` | `{:error, _} -> nil / [] / "" / %{}` | 3 | index.ex 1308; search.ex 80; institutions.ex 62 | 1F | Documented "or nil" lookups |
| 16 | `aliased_module_written_in_full` | module (or its child) referenced fully-qualified in a file that aliases it | 3 | index.ex 729, 798; manifest_store.ex 83 | 1F | Deliberate disambiguation (`File` vs `Vault.File`) |
| 17 | `send_self_in_spawned_fn` | `self()` inside a `fn` passed to `Task.start/async`, `spawn*`, `Task.Supervisor.*`; it is the new process | 2 | index.ex 803, 806 | 1F | Code that really wants the child pid |
| 18 | `unescaped_like_pattern` | `"%#{x}%"` used as a `like`/`ilike` argument without escaping `%`, `_`, `\` | 2 | search.ex 280, 294 | 1F | Interpolating an already-escaped variable (name heuristic) |
| 19 | `nested_else_if` | `if a do … else if b do … else … end end`; a `cond` or `with` | 2 (+1 three-deep pyramid) | image_captioning.ex 133; text_embedding.ex 117; image_captioning.ex 50 | 1F | None of note |
| 20 | `validate_change_reimplements_builtin` | `validate_change` whose function is `x in list` or a numeric comparison | 2 | file.ex 49, 59 | 1F | Custom error shapes |
| 21 | `is_struct_guard_for_known_module` | `x when is_struct(x, Mod)` with a literal module in a `case` or function head | 2 | index.ex 798, 1040 | 1F | Guards combined with `or` |
| 22 | `explicit_else_nil` | `if c do v else nil end` | 2 | index.ex 1291, 1300 | 1F | None of note (could extend `if_value_else_nil`) |
| 23 | `handle_event_only_navigates` | `handle_event` clause whose body is `{:noreply, push_navigate/push_patch(socket, to: literal)}` | 2 | landing.ex 52, 57 | 1F | Events fired from JS hooks |
| 24 | `repo_insert_without_changeset` | `Repo.insert/insert!` on `struct(Mod, …)` or a struct literal | 2 | manifest_requests.ex 525, 529 | 1F | Internal rows with no constraints, seeds |
| 25 | `trivial_wrapper_function` | public function that only calls a sibling with the same arguments, or `f(a)` → `f(a, nil)` where a default argument fits | 2 | vault.ex 56; image_captioning.ex 30 | 1F | Deprecation shims, behaviour arities |
| 26 | `bind_then_case` | variable bound and used once, as the next statement's `case` subject | 2 | search.ex 109, 119 | 1F | Long expressions named for readability |
| 27 | `error_arm_returns_ok` | `{:error, _} -> … {:ok, _}` | 2 | search.ex 337; content_extractor.ex 84 | 1F | Intended degraded mode (overlaps `failure_as_success`) |
| 28 | `section_banner_comment` | `# Private functions`, `# Private helper functions`, `# Helpers` | 4 | search.ex 247; content_extractor.ex 147; image_captioning.ex 124; text_embedding.ex 108 | 1F | None of note |
| 29 | `ignored_fallible_result` | non-bang `File.*`/`Repo.*`/`Oban.insert` call as a non-final statement with the result unbound | 2 | index.ex 735; library.ex 238 (via a local wrapper) | 1F for stdlib; XF otherwise | Best-effort cleanup |
| 30 | `inspect_in_flash` | `inspect/1` inside a `put_flash` message | 2 | ingest_live.ex 206, 227 | 1F (direct), XF (via helper) | Admin-only pages |
| 31 | `with_inline_if_validation` | `with` clause of the form `:ok <- if(c, do: :ok, else: {:error, r})` | 1 site, 6 clauses | institutions.ex 84-91 | 1F | Compact validators some teams like |
| 32 | `send_socket_into_task` | `socket` referenced inside a `fn` passed to `Task.*`/`start_async`/`assign_async` | 1 | index.ex 801 | 1F | None of note (Phoenix docs warn against it) |
| 33 | `raw_html_from_dynamic_value` | `Phoenix.HTML.raw/1` on a non-literal | 1 | index.ex 1269 | 1F | Sanitised HTML |
| 34 | `secret_literal_fallback` | `x[:secret…/…key…/…token…] \|\| "literal"` | 1 | manifest_requests.ex 183 | 1F | Dev-only defaults |
| 35 | `doc_default_mismatch` | `@doc` states "(default: X)" for an option whose `Keyword.get/3` default is not X | 1 | search.ex 34 vs 47 | 1F | Free-form doc wording |
| 36 | `single_clause_case` | `case` with one non-wildcard clause | 1 | index.ex 762 | 1F | None of note |
| 37 | `index_loop_over_list` | `Enum.*(0..(length(l) - 1), …)` with `Enum.at(l, i)` in the body | 1 | text_embedding.ex 79 | 1F | None of note |
| 38 | `unsanitized_content_disposition` | interpolated value in a `content-disposition` header | 1 | file_controller.ex 25 | 1F | Value sanitised under another name |
| 39 | `blocking_call_in_handle_event` | HTTP or long work reached from `handle_event` without `start_async`/Task | 2 | index.ex 628, 762 | XF | Fast local calls misread as slow |
| 40 | `repeated_literal_collection` | the same string list or path literal in several modules | 5 lists, 7 paths | file.ex 5; index.ex 957, 733, 984, 1277; content_extractor.ex 72, 117; search.ex 105, 355, 406; file_controller.ex 11; file_uploader.ex 2 | XF | Small coincidental lists |
| 41 | `static_assign_in_mount` | `assign(socket, :k, <literal list/map>)` in `mount/3` | 2 | landing.ex 11, 33 | 1F | Initial state that changes later |

Not turned into candidates: emoji in flash strings (index.ex, five places),
hand-rolled CSV parsing, pipe chains starting with a call, `Map.put` of an
unknown key on a struct (needs types), inconsistent scope argument position.

## Gaps in existing rules

| Rule | Gap | Occurrences |
|---|---|---|
| `unsafe_assertive_match_on_fallible_result` | (a) piped RHS `{:ok, x} = v \|> Repo.update()` at top level; (b) matches nested in `case`/`if`/`cond`/`for`/`fn`/`try` (excluded by design); (c) local or context callees | (a) library.ex 152; manifest_requests.ex 153; institutions.ex 180, 191. (b) library.ex 87, 125, 182, 192; manifest_requests.ex 374, 459; manifest_store.ex 154, 195; ingest_live.ex 149, 156, 163; download_controller.ex 132 |
| `rescue_catch_all` | `rescue error ->` is exempt whenever the binding is referenced, even if only inside `inspect` or a log call; `catch kind, reason` is not covered | search.ex 83, 136, 347; content_extractor.ex 162, 180, 199; image_captioning.ex 244; text_embedding.ex 167; manifest_requests.ex 397; manifest_store.ex 137 |
| `rescue_without_reraise` | only walks `try` nodes, so function-level `rescue` is skipped; "generic return" is `:error`/`nil`/`{:error, literal}` only, so `[]` passes | image_captioning.ex 244; text_embedding.ex 167; manifest_requests.ex 397; search.ex 83 |
| `failure_as_success` | does not cover a `case` arm `{:error, _} -> {:ok, fallback}` or a rescue returning `[]` | search.ex 85, 340; content_extractor.ex 87 |
| `obvious_comment` | requires an article after the verb; "Generate embeddings", "Extract content", "Update file record" pass | about 70 in the snap_vault files read (heuristic count) |
| `boilerplate_doc_params` | only `conn`/`params`/`socket`/`assigns`; `## Parameters` + `## Returns` sections restating any signature pass | search.ex 27, 92, 145, 174, 192, 221; content_extractor.ex 20; image_captioning.ex 19, 40, 77 |
| `no_todo_or_roadmap_comment` | misses "For now, …", "can be added later", "could be improved with" | search.ex 314-315; content_extractor.ex 277 |
| `nested_ok_error_cases_could_with` | requires passthrough error arms; nested cases that re-wrap the reason pass | search.ex 116, 328, 358 |
| `cross_file_near_duplicate` / `repeated_subtree_in_module` | no near-duplicate detection inside one module; identical multi-clause functions with small clauses fall under the node threshold; duplicated blocks inside larger differing functions are missed across files | search.ex 278/292; content_extractor.ex 149/168/186; index.ex 995/999; image_captioning.ex 127 vs text_embedding.ex 111 |
| `liveview_query_in_mount` | does not follow context calls | index.ex 569; ingest_live.ex 31-32 |
| `hd_or_tl_call` | piped zero-arg form `\|> hd()` | institutions.ex 131 |
| `ets_extract_then_enum` | `t \|> :ets.tab2list() \|> Enum.*` (piped table argument) | response_cache.ex 129 |
| `list_append_in_reduce` | accumulator inside a tuple: `{:ok, items} -> {:cont, {:ok, items ++ [item]}}` | library.ex 73 |
| `tagged_tuple_elem_access` | `elem(fallible_call(), 1)` outside an `if`/`case` discriminator | institutions.ex 151 |
| `unused_enum_operation` | `for` comprehension run for side effects with the list discarded | library.ex 127; manifest_requests.ex 313 |
| `identity_passthrough` | piped subject `\|> case do "" -> ""; x -> x end` | index.ex 1373 |
| `if_value_else_nil` | `if cond do value else nil end` where the condition is not the value | index.ex 1291, 1300 |
| `map_has_key_then_get` | `Map.has_key?(m, :k)` then `m.k` | search.ex 388 |
| `reduce_as_map` | each `if` branch prepends one element, then `Enum.reverse` | text_embedding.ex 79 |
| `try_rescue_with_safe_alternative` | `Base.decode64!` → `Base.decode64` pair missing | image_captioning.ex 220 |
| `path_expand_priv` | literal relative `"priv/…"` path used at runtime | file_uploader.ex 2; search.ex 105 |
| `repo_all_then_filter` | query behind a local function (`list_all() \|> Enum.filter`) | institutions.ex 268 |
| `stub_function` | function that ignores a parameter under a "For now" comment | search.ex 313 |
