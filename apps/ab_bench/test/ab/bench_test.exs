defmodule AB.BenchTest do
  use ExUnit.Case, async: false

  require Logger

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias AB.Bench.{Accuracy, Admission, Fixtures, Report, Source, State, Targets}

  defmodule TestAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def index(root) do
      ref = make_ref()

      case track_open(root, ref) do
        :ok -> {:ok, {root, ref, build_answers(root)}}
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def refresh({root, ref, _}, [%{kind: :renamed, from: from, to: to}]) do
      if File.regular?(Path.join(root, to)) and not File.exists?(Path.join(root, from)) do
        new_ref = make_ref()

        case track_refresh(root, ref, new_ref) do
          :ok -> {:ok, {root, new_ref, build_answers(root)}}
          {:error, reason} -> {:error, reason}
        end
      else
        {:error, :rename_not_applied}
      end
    end

    @impl true
    def query({_root, _ref, index}, %{kind: :definition, input: sym}) do
      {:ok, if(MapSet.member?(index.definitions, sym), do: [sym], else: [])}
    end

    def query({_root, _ref, index}, %{kind: :callees, input: sym}) do
      {:ok, Map.get(index.callees, sym, [])}
    end

    def query({_root, _ref, index}, %{kind: :dynamic_callers, input: mod}) do
      {:ok, Map.get(index.dynamic_callers, mod, [])}
    end

    def query({_root, _ref, index}, %{kind: :search, input: term}) do
      matches =
        index.docs
        |> Enum.filter(fn {_sym, doc} -> String.contains?(doc, term) end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      {:ok, matches}
    end

    def query({_root, _ref, _index}, _query), do: {:ok, []}

    @impl true
    def close({root, ref, _}), do: track_close(root, ref)

    @impl true
    def open_file(root, path), do: Source.open_file(root, path)

    defp build_answers(root) do
      # Parse materialized .ex and .erl files on disk directly without reading
      # Fixtures.accuracy/0 answer keys so fixture regressions fail CI.
      files =
        for folder <- ["src", "lib"],
            path <- Path.wildcard(Path.join([root, folder, "**", "*"])),
            File.regular?(path),
            do: path

      if Path.basename(root) == "scale" do
        true = length(files) == 2_000
        true = Enum.any?(files, &String.ends_with?(&1, "/bench_scale_1998.erl"))
        true = Enum.any?(files, &String.ends_with?(&1, "/mod_1999.ex"))
      end

      initial = %{
        definitions: MapSet.new(),
        raw_callees: %{},
        imports: %{},
        dynamic_callers: %{},
        docs: %{}
      }

      parsed =
        Enum.reduce(files, initial, fn path, acc ->
          source = File.read!(path)

          cond do
            String.ends_with?(path, ".ex") -> parse_elixir(source, acc)
            String.ends_with?(path, ".erl") -> parse_erlang(source, acc)
            true -> acc
          end
        end)

      callees =
        Map.new(parsed.raw_callees, fn {caller, calls} ->
          mod = symbol_module(caller)
          mod_imports = Map.get(parsed.imports, mod, [])

          resolved =
            calls
            |> Enum.flat_map(fn
              {:remote, sym} ->
                if MapSet.member?(parsed.definitions, sym), do: [sym], else: []

              {:local, fun, arity} ->
                candidates =
                  ["#{mod}.#{fun}/#{arity}", "#{mod}:#{fun}/#{arity}"] ++
                    Enum.map(mod_imports, &"#{&1}.#{fun}/#{arity}")

                Enum.filter(candidates, &MapSet.member?(parsed.definitions, &1))
            end)
            |> Enum.uniq()
            |> Enum.sort()

          {caller, resolved}
        end)

      %{
        definitions: parsed.definitions,
        callees: callees,
        dynamic_callers:
          Map.new(parsed.dynamic_callers, fn {mod, syms} ->
            {mod, syms |> Enum.uniq() |> Enum.sort()}
          end),
        docs: parsed.docs
      }
    end

    defp parse_elixir(source, acc) do
      ast = Code.string_to_quoted!(source)
      walk_elixir_top(ast, acc)
    end

    defp walk_elixir_top({:__block__, _, forms}, acc),
      do: Enum.reduce(forms, acc, &walk_elixir_top/2)

    defp walk_elixir_top({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, acc) do
      mod = Enum.join(parts, ".")

      statements =
        case body do
          {:__block__, _, list} -> list
          single -> [single]
        end

      {acc, _pending_doc} =
        Enum.reduce(statements, {acc, nil}, fn stmt, {state, doc} ->
          case stmt do
            {:import, _, [{:__aliases__, _, imp_parts}]} ->
              imp = Enum.join(imp_parts, ".")
              imports = Map.update(state.imports, mod, [imp], &[imp | &1])
              {%{state | imports: imports}, nil}

            {:@, _, [{:doc, _, [text]}]} when is_binary(text) ->
              {state, text}

            {kind, _, [head, [do: fn_body]]} when kind in [:def, :defp, :defmacro] ->
              {fun, arity} = elixir_head_sig(head)
              sym = "#{mod}.#{fun}/#{arity}"
              {calls, dynamic?} = extract_elixir_calls(fn_body)

              state = %{
                state
                | definitions: MapSet.put(state.definitions, sym),
                  raw_callees: Map.update(state.raw_callees, sym, calls, &(calls ++ &1)),
                  docs: if(doc, do: Map.put(state.docs, sym, doc), else: state.docs),
                  dynamic_callers:
                    if(dynamic?,
                      do: Map.update(state.dynamic_callers, mod, [sym], &[sym | &1]),
                      else: state.dynamic_callers
                    )
              }

              {state, nil}

            _ ->
              {state, doc}
          end
        end)

      acc
    end

    defp walk_elixir_top(_other, acc), do: acc

    defp elixir_head_sig({:when, _, [inner, _guard]}), do: elixir_head_sig(inner)
    defp elixir_head_sig({name, _, args}) when is_list(args), do: {name, length(args)}
    defp elixir_head_sig({name, _, nil}), do: {name, 0}

    defp extract_elixir_calls(ast) do
      {_, {calls, dynamic?}} =
        Macro.prewalk(ast, {[], false}, fn
          {:apply, _, [m, f, _a]} = node, {calls, dyn} ->
            if is_atom(m) and is_atom(f), do: {node, {calls, dyn}}, else: {node, {calls, true}}

          {{:., _, [{:__aliases__, _, parts}, fun]}, _, args} = node, {calls, dyn}
          when is_atom(fun) and is_list(args) ->
            sym = "#{Enum.join(parts, ".")}.#{fun}/#{length(args)}"
            {node, {[{:remote, sym} | calls], dyn}}

          {{:., _, [erl_mod, fun]}, _, args} = node, {calls, dyn}
          when is_atom(erl_mod) and is_atom(fun) and is_list(args) ->
            sym = "#{erl_mod}:#{fun}/#{length(args)}"
            {node, {[{:remote, sym} | calls], dyn}}

          {fun, _, args} = node, {calls, dyn}
          when is_atom(fun) and is_list(args) and
                 fun not in [
                   :.,
                   :+,
                   :-,
                   :*,
                   :/,
                   :|,
                   :=,
                   :==,
                   :quote,
                   :unquote,
                   :__aliases__,
                   :__block__,
                   :apply
                 ] ->
            {node, {[{:local, fun, length(args)} | calls], dyn}}

          node, acc ->
            {node, acc}
        end)

      {calls, dynamic?}
    end

    defp parse_erlang(source, acc) do
      macros =
        Regex.scan(~r/^-define\(([A-Z_][A-Z0-9_]*)\(([A-Za-z0-9_]+)\),\s*(.+)\)\.\s*$/m, source)
        |> Map.new(fn [_, name, param, body] -> {name, {param, body}} end)

      expanded =
        source
        |> String.replace(~r/^-define\(.*\)\.\s*$/m, "")
        |> then(fn text ->
          Enum.reduce(macros, text, fn {name, {param, body}}, s ->
            Regex.replace(~r/\?#{Regex.escape(name)}\(([^)]+)\)/, s, fn _, arg ->
              String.replace(body, ~r/\b#{Regex.escape(param)}\b/, arg)
            end)
          end)
        end)

      {:ok, tokens, _} = :erl_scan.string(String.to_charlist(expanded))
      forms = split_erl_forms(tokens, [], [])

      {mod, acc} =
        Enum.reduce(forms, {nil, acc}, fn form_tokens, {mod, state} ->
          case :erl_parse.parse_form(form_tokens) do
            {:ok, {:attribute, _, :module, mod_atom}} ->
              {Atom.to_string(mod_atom), state}

            {:ok, {:function, _, name, arity, clauses}} when is_binary(mod) ->
              sym = "#{mod}:#{name}/#{arity}"
              {calls, dynamic?} = extract_erlang_calls(clauses)

              next = %{
                state
                | definitions: MapSet.put(state.definitions, sym),
                  raw_callees: Map.update(state.raw_callees, sym, calls, &(calls ++ &1)),
                  dynamic_callers:
                    if(dynamic?,
                      do: Map.update(state.dynamic_callers, mod, [sym], &[sym | &1]),
                      else: state.dynamic_callers
                    )
              }

              {mod, next}

            _ ->
              {mod, state}
          end
        end)

      _ = mod
      acc
    end

    defp split_erl_forms([], [], acc), do: Enum.reverse(acc)
    defp split_erl_forms([], cur, acc), do: Enum.reverse([Enum.reverse(cur) | acc])

    defp split_erl_forms([{:dot, _} = dot | rest], cur, acc) do
      split_erl_forms(rest, [], [Enum.reverse([dot | cur]) | acc])
    end

    defp split_erl_forms([tok | rest], cur, acc), do: split_erl_forms(rest, [tok | cur], acc)

    defp extract_erlang_calls(term), do: walk_erlang(term, {[], false})

    defp walk_erlang({:call, _, callee, args}, {calls, dyn}) do
      {calls, dyn} =
        case callee do
          {:atom, _, fun} ->
            {[{:local, fun, length(args)} | calls], dyn}

          {:remote, _, {:atom, _, target_mod}, {:atom, _, fun}} ->
            sym =
              case Atom.to_string(target_mod) do
                "Elixir." <> ex_mod -> "#{ex_mod}.#{fun}/#{length(args)}"
                erl_mod -> "#{erl_mod}:#{fun}/#{length(args)}"
              end

            {[{:remote, sym} | calls], dyn}

          _dynamic ->
            {calls, true}
        end

      walk_erlang(args, {calls, dyn})
    end

    defp walk_erlang(list, acc) when is_list(list),
      do: Enum.reduce(list, acc, &walk_erlang/2)

    defp walk_erlang(tuple, acc) when is_tuple(tuple),
      do: tuple |> Tuple.to_list() |> walk_erlang(acc)

    defp walk_erlang(_other, acc), do: acc

    defp symbol_module(sym) do
      case String.split(sym, ":", parts: 2) do
        [mod, _] ->
          mod

        [_] ->
          sym
          |> String.split("/")
          |> hd()
          |> String.split(".")
          |> Enum.drop(-1)
          |> Enum.join(".")
      end
    end

    defp track_open(root, ref) do
      if Process.whereis(AB.BenchTest.Handles) do
        Agent.get_and_update(AB.BenchTest.Handles, fn state ->
          if Map.has_key?(state.open, root) do
            {{:error, :already_open}, state}
          else
            event = {:index, Path.basename(root)}
            next = %{open: Map.put(state.open, root, ref), events: [event | state.events]}
            {:ok, next}
          end
        end)
      else
        :ok
      end
    end

    defp track_refresh(root, old_ref, new_ref) do
      if Process.whereis(AB.BenchTest.Handles) do
        Agent.get_and_update(AB.BenchTest.Handles, fn state ->
          case Map.fetch(state.open, root) do
            {:ok, ^old_ref} ->
              event = {:refresh, Path.basename(root)}
              next = %{open: Map.put(state.open, root, new_ref), events: [event | state.events]}
              {:ok, next}

            _ ->
              {{:error, :handle_not_open}, state}
          end
        end)
      else
        :ok
      end
    end

    defp track_close(root, ref) do
      if Process.whereis(AB.BenchTest.Handles) do
        Agent.get_and_update(AB.BenchTest.Handles, fn state ->
          case Map.fetch(state.open, root) do
            {:ok, ^ref} ->
              event = {:close, Path.basename(root)}
              next = %{open: Map.delete(state.open, root), events: [event | state.events]}
              {:ok, next}

            _ ->
              {{:error, :handle_not_open}, state}
          end
        end)
      else
        :ok
      end
    end
  end

  defmodule OpenOnlyAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def open_file(root, path) do
      if Process.whereis(AB.BenchTest.OpenTracker) do
        files =
          root
          |> Path.join("**/*")
          |> Path.wildcard()
          |> Enum.filter(&File.regular?/1)
          |> Enum.map(&Path.relative_to(&1, root))
          |> Enum.sort()

        Agent.update(AB.BenchTest.OpenTracker, fn state ->
          %{calls: state.calls + 1, files: files}
        end)
      end

      Source.open_file(root, path)
    end
  end

  defmodule PartialIndexAdapter do
    def index(_root), do: {:ok, :partial}
    def open_file(root, path), do: Source.open_file(root, path)
  end

  defmodule StaleAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    defdelegate index(root), to: TestAdapter

    @impl true
    defdelegate query(index, query), to: TestAdapter

    @impl true
    def refresh(index, _changes), do: {:ok, index}
  end

  defmodule FailingRefreshAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    defdelegate index(root), to: TestAdapter

    @impl true
    defdelegate query(index, query), to: TestAdapter

    @impl true
    defdelegate close(index), to: TestAdapter

    @impl true
    def refresh(_index, _changes), do: {:error, :refresh_failed}
  end

  defmodule FailingCloseAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    defdelegate index(root), to: TestAdapter

    @impl true
    defdelegate query(index, query), to: TestAdapter

    @impl true
    defdelegate refresh(index, changes), to: TestAdapter

    @impl true
    def close(_index), do: {:error, "private close error text"}
  end

  defmodule WrongReturnAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    defdelegate index(root), to: TestAdapter

    @impl true
    defdelegate refresh(index, changes), to: TestAdapter

    @impl true
    def query(_, %{kind: :search}), do: {:error, "adapter private error text"}
    def query(index, query), do: TestAdapter.query(index, query)
  end

  defmodule AlwaysFailCloseJsonAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def index(root) do
      if Process.whereis(AB.BenchTest.JsonScratchTracker) do
        Agent.update(AB.BenchTest.JsonScratchTracker, fn _ -> Path.dirname(root) end)
      end

      {:ok, :always_fail_close}
    end

    @impl true
    def refresh(index, _changes), do: {:ok, index}

    @impl true
    def query(_index, _query), do: {:ok, []}

    @impl true
    def close(:always_fail_close), do: {:error, :ebusy}
  end

  defmodule BlockingJsonTaskAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def index(_root) do
      if Process.whereis(AB.BenchTest.BlockingJsonOwner) do
        owner = Agent.get(AB.BenchTest.BlockingJsonOwner, & &1)
        send(owner, {:blocking_json_started, self()})
      end

      receive do
        :release -> {:ok, :blocking_json}
      after
        10_000 -> {:ok, :blocking_json}
      end
    end

    @impl true
    def refresh(index, _changes), do: {:ok, index}

    @impl true
    def query(_index, _query), do: {:ok, []}

    @impl true
    def close(_index), do: :ok
  end

  defmodule NoisyOpenAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def open_file(root, path) do
      IO.puts("Opening source")
      Source.open_file(root, path)
    end
  end

  defmodule SlowOpenAdapter do
    @behaviour AB.Bench.Adapter

    @impl true
    def open_file(root, path) do
      receive do
        :never -> :ok
      after
        270 -> Source.open_file(root, path)
      end
    end
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "runs the full suite with an adapter, closes all handles and removes the workspace", %{
    tmp_dir: root
  } do
    start_handle_tracker()

    assert {:ok, report} = AB.Bench.run(tmp_dir: root, adapter: TestAdapter)
    assert report.status in [:passed, :failed]
    assert report.cleanup == :passed
    assert File.ls!(root) == []

    %{open: open_handles, events: reversed_events} = Agent.get(AB.BenchTest.Handles, & &1)

    assert open_handles == %{}
    events = Enum.reverse(reversed_events)
    assert Enum.count(events, &match?({:close, _}, &1)) == 7
    assert Enum.member?(events, {:close, "scale"})

    expected_cases =
      Enum.sum(
        for fixture <- Fixtures.accuracy(), do: length(fixture.before) + 2 * length(fixture.after)
      )

    assert %{
             status: :passed,
             totals: %{
               queries: ^expected_cases,
               passed: ^expected_cases,
               precision: 1.0,
               recall: 1.0
             },
             fixtures: fixtures
           } = report.accuracy

    assert Enum.map(fixtures, & &1.name) == ["elixir", "erlang", "mixed"]
    assert Enum.all?(fixtures, & &1.incremental_matches_rebuild)

    assert %{
             files: 2_000,
             elapsed_us: index_elapsed,
             probes: %{checked: 2_000, passed: 2_000, failed: 0, failures: []}
           } = report.timings.index

    assert_timing_completed(report.timings.index)
    assert is_integer(index_elapsed) and index_elapsed >= 0

    assert %{
             lines: 10_000,
             elapsed_us: open_elapsed,
             samples_us: samples_us,
             implementation: implementation
           } = report.timings.open_file

    assert_timing_completed(report.timings.open_file)
    assert length(samples_us) == 5
    assert open_elapsed == Enum.at(Enum.sort(samples_us), 2)
    assert implementation == inspect(TestAdapter)
    Enum.each(report.timings.render_graph, &assert_timing_completed/1)

    assert Report.text(report) =~ "precision 100.0%, recall 100.0%"
    assert {:ok, json} = Report.json(report)

    assert {:ok, %{"version" => 1, "status" => status, "cleanup" => "passed"}} =
             JSON.decode(json)

    assert status in ["passed", "failed"]
  end

  @tag :tmp_dir
  test "closes refreshed handle before rebuild and closes handles on refresh or close errors", %{
    tmp_dir: root
  } do
    start_handle_tracker()
    fixture = Enum.find(Fixtures.accuracy(), &(&1.name == "elixir"))

    assert %{status: :passed, incremental_matches_rebuild: true} =
             Accuracy.run(TestAdapter, Path.join([root, "ok", "elixir"]), fixture)

    assert %{open: open, events: reversed} = Agent.get(AB.BenchTest.Handles, & &1)
    assert open == %{}

    assert Enum.reverse(reversed) == [
             {:index, "elixir"},
             {:refresh, "elixir"},
             {:close, "elixir"},
             {:index, "elixir"},
             {:close, "elixir"}
           ]

    Agent.update(AB.BenchTest.Handles, fn _ -> %{open: %{}, events: []} end)
    bad_refresh_root = Path.join([root, "bad_refresh", "elixir"])

    assert %{status: :failed, error: %{kind: :adapter_error, callback: :refresh}} =
             Accuracy.run(FailingRefreshAdapter, bad_refresh_root, fixture)

    assert %{open: open_after_refresh, events: reversed_refresh} =
             Agent.get(AB.BenchTest.Handles, & &1)

    assert open_after_refresh == %{}
    assert Enum.reverse(reversed_refresh) == [{:index, "elixir"}, {:close, "elixir"}]

    Agent.update(AB.BenchTest.Handles, fn _ -> %{open: %{}, events: []} end)
    bad_close_root = Path.join([root, "bad_close", "elixir"])
    failed_close = Accuracy.run(FailingCloseAdapter, bad_close_root, fixture)

    assert %{status: :failed, error: %{kind: :adapter_error, callback: :close}} = failed_close

    assert %{events: reversed_close} = Agent.get(AB.BenchTest.Handles, & &1)
    assert Enum.reverse(reversed_close) == [{:index, "elixir"}, {:refresh, "elixir"}]
    assert {:ok, json} = Report.json(failed_close)
    refute json =~ "private close error text"
    assert AB.Bench.State.handle_count() == 0
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "accepts an open_file-only adapter, skips scale file fan-out and uses a warmed median", %{
    tmp_dir: root
  } do
    init = fn -> %{calls: 0, files: []} end

    start_supervised!(%{
      id: AB.BenchTest.OpenTracker,
      start: {Agent, :start_link, [init, [name: AB.BenchTest.OpenTracker]]}
    })

    assert {:ok, report} = AB.Bench.run(tmp_dir: root, adapter: OpenOnlyAdapter)
    assert report.status in [:partial, :failed]
    assert report.cleanup == :passed
    assert report.adapter == inspect(OpenOnlyAdapter)
    assert report.accuracy == %{status: :skipped, reason: :index_adapter_required}
    assert report.timings.index.status == :skipped

    assert %{
             implementation: implementation,
             elapsed_us: elapsed_us,
             samples_us: samples_us
           } = report.timings.open_file

    assert_timing_completed(report.timings.open_file)
    assert implementation == inspect(OpenOnlyAdapter)
    assert length(samples_us) == 5
    assert elapsed_us == Enum.at(Enum.sort(samples_us), 2)
    Enum.each(report.timings.render_graph, &assert_timing_completed/1)

    assert %{calls: 6, files: ["lib/open_sample.ex"]} = Agent.get(AB.BenchTest.OpenTracker, & &1)
  end

  test "measure_samples discards warmup, takes median across outliers and stops on errors" do
    target = %{lines: 10_000, target_ms: 250}
    counter = :counters.new(1, [])
    timings = {400_000, 300_000, 12_000, 15_000, 11_000, 14_000}

    timer = fn fun ->
      :counters.add(counter, 1, 1)
      idx = :counters.get(counter, 1)
      {elem(timings, idx - 1), fun.()}
    end

    passed =
      AB.Bench.measure_samples(
        target,
        1,
        5,
        fn -> {:ok, "source"} end,
        fn "source" -> {:ok, %{bytes: 6}} end,
        timer
      )

    assert passed.status == :passed
    assert passed.elapsed_us == 14_000
    assert passed.samples_us == [300_000, 12_000, 15_000, 11_000, 14_000]
    assert :counters.get(counter, 1) == 6

    slow_counter = :counters.new(1, [])
    slow_timings = {10_000, 260_000, 270_000, 280_000, 10_000, 12_000}

    slow_timer = fn fun ->
      :counters.add(slow_counter, 1, 1)
      idx = :counters.get(slow_counter, 1)
      {elem(slow_timings, idx - 1), fun.()}
    end

    over =
      AB.Bench.measure_samples(
        target,
        1,
        5,
        fn -> {:ok, "source"} end,
        fn "source" -> {:ok, %{bytes: 6}} end,
        slow_timer
      )

    assert over.status == :failed
    assert over.error == :over_target
    assert over.elapsed_us == 260_000

    fail_counter = :counters.new(1, [])

    warmup_failed =
      AB.Bench.measure_samples(
        target,
        1,
        5,
        fn ->
          :counters.add(fail_counter, 1, 1)
          {:error, :enoent}
        end,
        fn _ -> {:ok, %{}} end,
        fn fun -> {1_000, fun.()} end
      )

    assert warmup_failed.status == :failed
    assert warmup_failed.error == :enoent
    assert warmup_failed.elapsed_us == nil
    assert :counters.get(fail_counter, 1) == 1
  end

  @tag :tmp_dir
  test "catches stale incremental results and exact disagreements", %{tmp_dir: root} do
    fixture = Enum.find(Fixtures.accuracy(), &(&1.name == "elixir"))
    fixture_root = Path.join(root, fixture.name)

    assert %{status: :failed, incremental_matches_rebuild: false, cases: cases} =
             Accuracy.run(StaleAdapter, fixture_root, fixture)

    assert Enum.any?(
             cases,
             &(&1.phase == :refreshed and &1.name == "old-symbol-removed" and
                 &1.unexpected == ["Fixture.Elixir.Legacy.run/1"])
           )

    assert Enum.any?(
             cases,
             &(&1.phase == :refreshed and &1.name == "old-symbol-callees-removed" and
                 &1.unexpected == ["Fixture.Elixir.Walk.sum/1"])
           )

    assert Enum.any?(
             cases,
             &(&1.phase == :refreshed and &1.name == "cross-file-caller-after" and
                 &1.unexpected == ["Fixture.Elixir.Legacy.run/1"])
           )

    assert Enum.all?(Enum.filter(cases, &(&1.phase == :rebuilt)), &(&1.status == :passed))
  end

  @tag :tmp_dir
  test "adapter errors are explicit and omit private adapter details", %{tmp_dir: root} do
    fixture = Enum.find(Fixtures.accuracy(), &(&1.name == "elixir"))

    assert %{status: :failed, cases: cases} =
             Accuracy.run(WrongReturnAdapter, Path.join(root, fixture.name), fixture)

    assert [%{error: %{kind: :adapter_error, callback: :query}} | _] =
             Enum.filter(cases, &(&1.name == "elixir-doc-search"))

    assert {:ok, json} = Report.json(%{cases: cases})
    refute json =~ "adapter private error text"
  end

  @tag :tmp_dir
  test "returns input and filesystem failures as tagged errors", %{tmp_dir: root} do
    assert {:error, :invalid_options} = AB.Bench.run(%{})
    assert {:error, :invalid_options} = AB.Bench.run(unknown: true)
    assert {:error, :invalid_adapter} = AB.Bench.run(adapter: Targets)
    assert {:error, :invalid_adapter} = AB.Bench.run(adapter: PartialIndexAdapter)
    assert {:error, :invalid_adapter} = AB.Bench.run(adapter: "external input")
    assert {:error, {:workspace, :enoent}} = AB.Bench.run(tmp_dir: Path.join(root, "missing"))
    assert File.ls!(root) == []
  end

  @tag timeout: 180_000
  test "CI benchmark task reports real accuracy, graph and source timings as JSON" do
    partial_output = capture_io(fn -> assert :ok = Mix.Tasks.Ab.Bench.run(["--json"]) end)
    assert {:ok, partial} = JSON.decode(partial_output)
    assert partial["status"] in ["partial", "failed"]
    assert partial["cleanup"] == "passed"

    assert partial["accuracy"] == %{
             "status" => "skipped",
             "reason" => "index_adapter_required"
           }

    assert %{"status" => "skipped", "files" => 2_000, "elapsed_us" => nil} =
             partial["timings"]["index"]

    assert %{"lines" => 10_000, "elapsed_us" => file_us, "samples_us" => samples_us} =
             partial["timings"]["open_file"]

    assert_timing_completed(partial["timings"]["open_file"])
    assert is_integer(file_us) and file_us >= 0
    assert length(samples_us) == 5
    assert Enum.all?(samples_us, &(is_integer(&1) and &1 >= 0))

    graphs = partial["timings"]["render_graph"]
    assert Enum.map(graphs, & &1["engine"]) == ~w(layered tidy_tree force treemap)

    for graph <- graphs do
      assert %{
               "nodes" => 2_000,
               "target_ms" => 5_000,
               "svg_bytes" => bytes,
               "elapsed_us" => elapsed_us
             } = graph

      assert_timing_completed(graph)
      assert bytes > 0
      assert is_integer(elapsed_us) and elapsed_us >= 0
    end

    app_spec =
      {:application, :ab_bench_test_adapter,
       [
         description: ~c"Temporary test adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [AB.BenchTest.TestAdapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_adapter) end)

    full_output =
      capture_io(fn ->
        assert :ok =
                 Mix.Tasks.Ab.Bench.run(["--json", "--adapter", "AB.BenchTest.TestAdapter"])
      end)

    IO.puts(full_output)
    assert {:ok, full} = JSON.decode(full_output)
    assert full["status"] in ["passed", "failed"]
    assert full["cleanup"] == "passed"
    assert full["accuracy"]["status"] == "passed"
    assert full["accuracy"]["totals"]["precision"] == 1.0
    assert full["accuracy"]["totals"]["recall"] == 1.0
    assert full["accuracy"]["totals"]["queries"] == full["accuracy"]["totals"]["planned"]

    assert Enum.all?(full["accuracy"]["fixtures"], fn fixture ->
             fixture["status"] == "passed" and fixture["incremental_matches_rebuild"] == true
           end)

    assert %{"files" => 2_000, "elapsed_us" => index_us} = full["timings"]["index"]
    assert_timing_completed(full["timings"]["index"])
    assert is_integer(index_us) and index_us >= 0
    assert_timing_completed(full["timings"]["open_file"])
    Enum.each(full["timings"]["render_graph"], &assert_timing_completed/1)
  end

  @tag :tmp_dir
  test "preserves refreshed discrepancies when rebuild or close fails or raises", %{tmp_dir: root} do
    defmodule StaleThenFailRebuildAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if File.exists?(Path.join(dir, "lib/current.ex")) do
          {:error, :rebuild_boom}
        else
          TestAdapter.index(dir)
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query(index, query), do: TestAdapter.query(index, query)

      @impl true
      def close(_index), do: :ok
    end

    defmodule StaleThenRaiseRebuildAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if File.exists?(Path.join(dir, "lib/current.ex")) do
          raise "rebuild exploded"
        else
          TestAdapter.index(dir)
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query(index, query), do: TestAdapter.query(index, query)

      @impl true
      def close(_index), do: :ok
    end

    fixture = Enum.find(Fixtures.accuracy(), &(&1.name == "elixir"))
    failed = Accuracy.run(StaleThenFailRebuildAdapter, Path.join(root, "elixir"), fixture)
    assert failed.status == :failed
    assert failed.error == %{kind: :adapter_error, callback: :index}
    assert Enum.any?(failed.cases, &(&1.phase == :refreshed and &1.status == :failed))
    assert Accuracy.totals(failed.cases).precision < 1.0

    raised =
      Accuracy.run(StaleThenRaiseRebuildAdapter, Path.join([root, "raise", "elixir"]), fixture)

    assert raised.status == :failed
    assert raised.error == %{kind: :adapter_exception, callback: :index}
    assert Enum.any?(raised.cases, &(&1.phase == :refreshed and &1.status == :failed))
    assert Accuracy.totals(raised.cases).precision < 1.0
  end

  test "valid_graph_svg?/3 rejects empty, commented or rect-less SVG documents" do
    valid =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></svg>\n)

    assert AB.Bench.valid_graph_svg?(2, valid, 2)
    refute AB.Bench.valid_graph_svg?(2, "<svg viewBox=\"0 0 10 10\"></svg>\n", 2)

    duplicate_ids =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, duplicate_ids, 2)

    hidden_in_defs =
      ~s(<svg viewBox="0 0 10 10"><defs><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></defs></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_in_defs, 2)

    hidden_display_none =
      ~s(<svg viewBox="0 0 10 10"><g display="none"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_display_none, 2)

    hidden_style_display_none =
      ~s(<svg viewBox="0 0 10 10"><g style="display:none"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_style_display_none, 2)

    hidden_style_opacity =
      ~s(<svg viewBox="0 0 10 10"><g style="opacity: 0; color: red"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_style_opacity, 2)

    hidden_style_important =
      ~s(<svg viewBox="0 0 10 10"><g style="opacity: 0 !important"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_style_important, 2)

    hidden_display_important =
      ~s(<svg viewBox="0 0 10 10"><g style="display: none !important"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, hidden_display_important, 2)

    commented =
      ~s(<svg viewBox="0 0 10 10"><!-- <g class="ab-graph-nodes"><g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect"/></g></g> --></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, commented, 1)

    empty_groups =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes"><g class="ab-graph-node" data-node-id="n0001"></g></g></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, empty_groups, 1)

    zero_size =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="0" height="0"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="0" height="0"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, zero_size, 2)

    zero_width =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="0.0" height="10"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(2, zero_width, 2)

    zero_height =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="0"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, zero_height, 1)

    negative_size =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="-10" height="10"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, negative_size, 1)

    missing_dimensions =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, missing_dimensions, 1)

    css_zero_size =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10" style="width: 0"/></g>) <>
        ~s(</g></svg>\n)

    refute AB.Bench.valid_graph_svg?(1, css_zero_size, 1)

    decimal_positive =
      ~s(<svg viewBox="0 0 10 10"><g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect ab-graph-heat-0" width="0.5" height="2.25"/></g>) <>
        ~s(</g></svg>\n)

    assert AB.Bench.valid_graph_svg?(1, decimal_positive, 1)
  end

  test "valid_graph_svg?/3 rejects zero-size, negative or missing root SVG viewports" do
    body =
      ~s(<g class="ab-graph-nodes">) <>
        ~s(<g class="ab-graph-node" data-node-id="n0001"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(<g class="ab-graph-node" data-node-id="n0002"><rect class="ab-graph-node-rect" width="10" height="10"/></g>) <>
        ~s(</g></svg>\n)

    assert AB.Bench.valid_graph_svg?(
             2,
             ~s(<svg viewBox="0 0 10 10" width="10" height="10">) <> body,
             2
           )

    for invalid_root <- [
          ~s(<svg viewBox="0 0 0 0" width="0" height="0">),
          ~s(<svg viewBox="0 0 0 10" width="10" height="10">),
          ~s(<svg viewBox="0 0 10 0" width="10" height="10">),
          ~s(<svg viewBox="0 0 -10 10" width="10" height="10">),
          ~s(<svg width="10" height="10">),
          ~s(<svg viewBox="0 0 10 10" width="0" height="10">),
          ~s(<svg viewBox="0 0 10 10" width="10" height="0.0">),
          ~s(<svg viewBox="0 0 10 10" width="0px" height="10px">),
          ~s(<svg viewBox="0 0 10 10" width="-10" height="10">),
          ~s(<svg viewBox="0 0 10 10" style="width: 0; height: 10">),
          ~s(<svg viewBox="0 0 10 10" style="height: 0px !important">)
        ] do
      refute AB.Bench.valid_graph_svg?(2, invalid_root <> body, 2)
    end
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "scale benchmark fails when an adapter skips group_7 directories", %{tmp_dir: root} do
    defmodule SkipGroup7Adapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if Path.basename(dir) == "scale" do
          defs =
            for folder <- ["src", "lib"],
                path <- Path.wildcard(Path.join([dir, folder, "**", "*"])),
                File.regular?(path),
                not String.contains?(Path.relative_to(path, dir), "group_7"),
                into: MapSet.new() do
              scale_symbol(path)
            end

          {:ok, {:scale, defs}}
        else
          TestAdapter.index(dir)
        end
      end

      @impl true
      def refresh(index, changes), do: TestAdapter.refresh(index, changes)

      @impl true
      def query({:scale, defs}, %{kind: :definition, input: sym}) do
        {:ok, if(MapSet.member?(defs, sym), do: [sym], else: [])}
      end

      def query(index, query), do: TestAdapter.query(index, query)

      @impl true
      def close({:scale, _defs}), do: :ok
      def close(index), do: TestAdapter.close(index)

      defp scale_symbol(path) do
        base = Path.basename(path)

        cond do
          base == "open_sample.ex" ->
            "Bench.Scale.OpenSample.rows/1"

          String.ends_with?(base, ".erl") ->
            "#{Path.rootname(base)}:run/1"

          true ->
            "mod_" <> num = Path.rootname(base)
            "Bench.Scale.Mod#{num}.run/1"
        end
      end
    end

    assert {:ok, report} = AB.Bench.run(tmp_dir: root, adapter: SkipGroup7Adapter)
    assert report.status == :failed
    assert report.timings.index.status == :failed
    assert report.timings.index.error == :index_probe_failed

    assert %{checked: 2_000, passed: 1_900, failed: 100, failures: failures} =
             report.timings.index.probes

    assert length(failures) == 20
    assert Enum.all?(failures, &(&1.status == :failed))
  end

  @tag :tmp_dir
  @tag timeout: 180_000
  test "scale benchmark fails when an adapter skips high-numbered group_7 files", %{
    tmp_dir: root
  } do
    defmodule SkipHighGroup7Adapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if Path.basename(dir) == "scale" do
          defs =
            for folder <- ["src", "lib"],
                path <- Path.wildcard(Path.join([dir, folder, "**", "*"])),
                File.regular?(path),
                not skip_high_group7?(dir, path),
                into: MapSet.new() do
              scale_symbol(path)
            end

          {:ok, {:scale, defs}}
        else
          TestAdapter.index(dir)
        end
      end

      @impl true
      def refresh(index, changes), do: TestAdapter.refresh(index, changes)

      @impl true
      def query({:scale, defs}, %{kind: :definition, input: sym}) do
        {:ok, if(MapSet.member?(defs, sym), do: [sym], else: [])}
      end

      def query(index, query), do: TestAdapter.query(index, query)

      @impl true
      def close({:scale, _defs}), do: :ok
      def close(index), do: TestAdapter.close(index)

      defp skip_high_group7?(dir, path) do
        rel = Path.relative_to(path, dir)
        base = Path.basename(path)

        if String.contains?(rel, "group_7") do
          case Regex.run(~r/(\d+)\.(?:ex|erl)\z/, base, capture: :all_but_first) do
            [num] -> String.to_integer(num) >= 1_000
            _ -> false
          end
        else
          false
        end
      end

      defp scale_symbol(path) do
        base = Path.basename(path)

        cond do
          base == "open_sample.ex" ->
            "Bench.Scale.OpenSample.rows/1"

          String.ends_with?(base, ".erl") ->
            "#{Path.rootname(base)}:run/1"

          true ->
            "mod_" <> num = Path.rootname(base)
            "Bench.Scale.Mod#{num}.run/1"
        end
      end
    end

    assert {:ok, report} = AB.Bench.run(tmp_dir: root, adapter: SkipHighGroup7Adapter)
    assert report.status == :failed
    assert report.timings.index.status == :failed
    assert report.timings.index.error == :index_probe_failed

    assert %{checked: 2_000, passed: 1_950, failed: 50, failures: failures} =
             report.timings.index.probes

    assert length(failures) == 20
    assert Enum.all?(failures, &(&1.status == :failed))
  end

  @tag :tmp_dir
  test "an incomplete suite where one fixture raises never reports precision or recall 1.0", %{
    tmp_dir: root
  } do
    defmodule RaisingErlangAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(dir) do
        if Path.basename(dir) == "erlang" do
          raise "erlang boom"
        else
          TestAdapter.index(dir)
        end
      end

      @impl true
      def refresh(index, changes), do: TestAdapter.refresh(index, changes)

      @impl true
      def query(index, query), do: TestAdapter.query(index, query)

      @impl true
      def close(index), do: TestAdapter.close(index)
    end

    assert {:ok, report} = AB.Bench.run(tmp_dir: root, adapter: RaisingErlangAdapter)
    assert report.accuracy.status == :failed
    assert report.accuracy.totals.unevaluated > 0
    assert report.accuracy.totals.errors >= report.accuracy.totals.unevaluated
    assert report.accuracy.totals.precision < 1.0
    assert report.accuracy.totals.recall < 1.0
  end

  test "the Mix task rejects unknown, duplicate switches and uninstalled adapter names" do
    assert_raise Mix.Error, ~r/usage:/, fn -> Mix.Tasks.Ab.Bench.run(["--unknown"]) end
    assert_raise Mix.Error, ~r/usage:/, fn -> Mix.Tasks.Ab.Bench.run(["--json", "--no-json"]) end

    assert_raise Mix.Error, ~r/usage:/, fn ->
      Mix.Tasks.Ab.Bench.run(["--enforce-targets", "--no-enforce-targets"])
    end

    assert_raise Mix.Error, ~r/usage:/, fn ->
      Mix.Tasks.Ab.Bench.run(["--adapter", "A", "--adapter", "B"])
    end

    assert_raise Mix.Error, ~r/loaded application/, fn ->
      Mix.Tasks.Ab.Bench.run(["--adapter", "Unknown.BenchAdapter"])
    end
  end

  @tag timeout: 120_000
  test "Mix.Tasks.Ab.Bench enforces timing targets only with --enforce-targets" do
    app_spec =
      {:application, :ab_bench_test_slow_open,
       [
         description: ~c"Temporary slow open_file adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [AB.BenchTest.SlowOpenAdapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_slow_open) end)

    default_args = ["--json", "--adapter", "AB.BenchTest.SlowOpenAdapter"]

    default_output =
      capture_io(fn ->
        assert :ok = Mix.Tasks.Ab.Bench.run(default_args)
      end)

    assert {:ok, default_report} = JSON.decode(default_output)
    assert default_report["status"] == "failed"
    assert default_report["cleanup"] == "passed"
    assert default_report["timings"]["open_file"]["status"] == "failed"
    assert default_report["timings"]["open_file"]["error"] == "over_target"

    enforced_args = ["--json", "--enforce-targets", "--adapter", "AB.BenchTest.SlowOpenAdapter"]

    enforced_output =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/Explorer benchmark failed/, fn ->
          Mix.Tasks.Ab.Bench.run(enforced_args)
        end
      end)

    assert {:ok, enforced_report} = JSON.decode(enforced_output)
    assert enforced_report["status"] == "failed"
    assert enforced_report["cleanup"] == "passed"
    assert enforced_report["timings"]["open_file"]["status"] == "failed"
    assert enforced_report["timings"]["open_file"]["error"] == "over_target"
  end

  @tag :tmp_dir
  test "measures index build separately from bounded probe verification", %{tmp_dir: root} do
    owner = self()
    init = fn -> %{owner: owner, mode: :pass_over_build_budget} end

    start_supervised!(%{
      id: AB.BenchTest.ProbeControl,
      start: {Agent, :start_link, [init, [name: AB.BenchTest.ProbeControl]]}
    })

    defmodule ProbeTimingAdapter do
      @behaviour AB.Bench.Adapter

      @impl true
      def index(_root) do
        mode = Agent.get(AB.BenchTest.ProbeControl, & &1.mode)

        case mode do
          :pass_over_build_budget ->
            receive do
              :never -> :ok
            after
              250 -> {:ok, {:slow_probes, :counters.new(1, [])}}
            end

          :slow_each_probe ->
            receive do
              :never -> :ok
            after
              60 -> {:ok, :slow_each_probe}
            end

          :hanging_probe ->
            receive do
              :never -> :ok
            after
              60 -> {:ok, :hanging_probe}
            end

          :fail_then_hang ->
            receive do
              :never -> :ok
            after
              60 -> {:ok, {:fail_then_hang, :counters.new(1, [])}}
            end

          :hanging_build ->
            receive do
              :never -> {:ok, :unused}
            after
              10_000 -> {:ok, :unused}
            end
        end
      end

      @impl true
      def refresh(index, _changes), do: {:ok, index}

      @impl true
      def query({:slow_probes, counter}, %{kind: :definition, input: sym}) do
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) == 1 do
          receive do
            :never -> {:ok, [sym]}
          after
            450 -> {:ok, [sym]}
          end
        else
          {:ok, [sym]}
        end
      end

      def query(:slow_each_probe, %{kind: :definition, input: sym}) do
        receive do
          :never -> {:ok, [sym]}
        after
          20 -> {:ok, [sym]}
        end
      end

      def query(:hanging_probe, _query) do
        receive do
          :never -> {:ok, []}
        after
          10_000 -> {:ok, []}
        end
      end

      def query({:fail_then_hang, counter}, _query) do
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) <= 2 do
          {:ok, []}
        else
          receive do
            :never -> {:ok, []}
          after
            10_000 -> {:ok, []}
          end
        end
      end

      @impl true
      def close({:fail_then_hang, _counter}) do
        receive do
          :never -> :ok
        after
          400 ->
            send(
              Agent.get(AB.BenchTest.ProbeControl, & &1.owner),
              {:probe_timing_closed, :fail_then_hang}
            )

            :ok
        end
      end

      def close(handle) do
        tag = if match?({:slow_probes, _}, handle), do: :slow_probes, else: handle
        send(Agent.get(AB.BenchTest.ProbeControl, & &1.owner), {:probe_timing_closed, tag})
        :ok
      end
    end

    target = %{files: 2_000, target_ms: 1_000}
    assert {:ok, lease} = Admission.acquire(1_000)

    try do
      # Build (250ms) + probes (450ms) exceed build_timeout_ms (600ms) combined,
      # but each fits its own deadline so the completed build passes.
      passed =
        AB.Bench.measure_index(
          root,
          ProbeTimingAdapter,
          target,
          lease,
          build_timeout_ms: 600,
          probe_timeout_ms: 2_000,
          close_timeout_ms: 1_000
        )

      assert passed.status == :passed
      assert is_integer(passed.elapsed_us)
      assert passed.elapsed_us >= 200_000 and passed.elapsed_us < 600_000
      assert is_integer(passed.probe_elapsed_us) and passed.probe_elapsed_us >= 400_000
      assert passed.elapsed_us + passed.probe_elapsed_us > 600_000
      assert %{checked: 2_000, passed: 2_000, failed: 0, failures: []} = passed.probes
      assert_received {:probe_timing_closed, :slow_probes}

      text =
        Report.text(%{
          status: :passed,
          accuracy: %{status: :skipped},
          timings: %{
            index: passed,
            open_file: %{
              lines: 10_000,
              target_ms: 250,
              status: :passed,
              elapsed_us: 1_000,
              implementation: "AB.Bench.Source"
            },
            render_graph: []
          },
          cleanup: :passed
        })

      assert text =~ "probes 2000/2000 in "

      # Slow probes hit the bounded probe deadline without erasing build elapsed_us.
      Agent.update(AB.BenchTest.ProbeControl, &%{&1 | mode: :slow_each_probe})

      slow_probes =
        AB.Bench.measure_index(
          root,
          ProbeTimingAdapter,
          target,
          lease,
          build_timeout_ms: 2_000,
          probe_timeout_ms: 200,
          close_timeout_ms: 1_000
        )

      assert slow_probes.status == :failed
      assert slow_probes.error == :probe_timeout
      assert is_integer(slow_probes.elapsed_us)
      assert slow_probes.elapsed_us >= 40_000 and slow_probes.elapsed_us < 500_000
      assert is_integer(slow_probes.probe_elapsed_us)
      assert slow_probes.probe_elapsed_us >= 150_000

      assert %{checked: checked, passed: passed_probes, failed: 0, failures: []} =
               slow_probes.probes

      assert checked == passed_probes and checked > 0 and checked < 2_000
      assert_received {:probe_timing_closed, :slow_each_probe}

      timeout_report = %{
        status: :failed,
        accuracy: %{status: :skipped},
        timings: %{
          index: slow_probes,
          open_file: %{
            lines: 10_000,
            target_ms: 250,
            status: :passed,
            elapsed_us: 1_000,
            implementation: "AB.Bench.Source"
          },
          render_graph: []
        },
        cleanup: :passed
      }

      timeout_text = Report.text(timeout_report)
      assert timeout_text =~ "probes #{checked}/2000 in "
      assert timeout_text =~ ":probe_timeout"
      assert {:ok, timeout_json} = Report.json(timeout_report)
      assert {:ok, decoded} = JSON.decode(timeout_json)
      assert decoded["timings"]["index"]["elapsed_us"] == slow_probes.elapsed_us
      assert decoded["timings"]["index"]["probes"]["checked"] == checked

      # A single hanging query is killed at probe_timeout_ms while preserving
      # the completed build time and closing the handle via Watcher.
      Agent.update(AB.BenchTest.ProbeControl, &%{&1 | mode: :hanging_probe})

      hanging_probe =
        AB.Bench.measure_index(
          root,
          ProbeTimingAdapter,
          target,
          lease,
          build_timeout_ms: 2_000,
          probe_timeout_ms: 150,
          close_timeout_ms: 1_000
        )

      assert hanging_probe.status == :failed
      assert hanging_probe.error == :probe_timeout
      assert is_integer(hanging_probe.elapsed_us)
      assert hanging_probe.elapsed_us >= 40_000 and hanging_probe.elapsed_us < 500_000
      assert is_integer(hanging_probe.probe_elapsed_us)
      assert hanging_probe.probe_elapsed_us >= 100_000
      assert %{checked: 0, passed: 0, failed: 0, failures: []} = hanging_probe.probes
      assert_received {:probe_timing_closed, :hanging_probe}
      assert State.handle_count() == 0

      # Timeout after earlier failed probes includes those failure rows and
      # computes probe_elapsed_us before the 400ms close/1 teardown runs.
      Agent.update(AB.BenchTest.ProbeControl, &%{&1 | mode: :fail_then_hang})

      fail_then_hang =
        AB.Bench.measure_index(
          root,
          ProbeTimingAdapter,
          target,
          lease,
          build_timeout_ms: 2_000,
          probe_timeout_ms: 150,
          close_timeout_ms: 1_000
        )

      assert fail_then_hang.status == :failed
      assert fail_then_hang.error == :probe_timeout
      assert is_integer(fail_then_hang.elapsed_us)
      assert fail_then_hang.elapsed_us >= 40_000 and fail_then_hang.elapsed_us < 500_000
      assert is_integer(fail_then_hang.probe_elapsed_us)
      assert fail_then_hang.probe_elapsed_us >= 100_000
      assert fail_then_hang.probe_elapsed_us < 350_000

      assert %{checked: 2, passed: 0, failed: 2, failures: [f1, f2]} = fail_then_hang.probes
      assert f1.status == :failed and f1.actual == []
      assert f2.status == :failed and f2.actual == []
      assert_received {:probe_timing_closed, :fail_then_hang}
      assert State.handle_count() == 0

      # A hanging index build still times out at build_timeout_ms, not build + probe.
      Agent.update(AB.BenchTest.ProbeControl, &%{&1 | mode: :hanging_build})
      t0 = System.monotonic_time(:millisecond)

      hanging_build =
        AB.Bench.measure_index(
          root,
          ProbeTimingAdapter,
          target,
          lease,
          build_timeout_ms: 150,
          probe_timeout_ms: 5_000,
          close_timeout_ms: 1_000
        )

      assert hanging_build.status == :failed
      assert hanging_build.error == :timeout
      assert hanging_build.elapsed_us == nil
      assert System.monotonic_time(:millisecond) - t0 < 2_000
    after
      Admission.release(lease)
    end
  end

  @tag timeout: 180_000
  test "--json suppresses Watcher retry-exhaustion logs and emits one JSON object" do
    owner = self()

    start_supervised!(%{
      id: AB.BenchTest.JsonScratchTracker,
      start: {Agent, :start_link, [fn -> nil end, [name: AB.BenchTest.JsonScratchTracker]]}
    })

    handler = make_ref()

    assert :ok =
             :telemetry.attach(
               handler,
               [:ab, :bench, :cleanup_failed],
               &__MODULE__.capture_cleanup_event/4,
               owner
             )

    on_exit(fn -> :telemetry.detach(handler) end)

    app_spec =
      {:application, :ab_bench_test_json_fail_close,
       [
         description: ~c"Temporary failing-close adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [AB.BenchTest.AlwaysFailCloseJsonAdapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_json_fail_close) end)

    args = ["--json", "--adapter", "AB.BenchTest.AlwaysFailCloseJsonAdapter"]

    try do
      {output, log} =
        with_log([level: :debug], fn ->
          capture_io(fn ->
            assert_raise Mix.Error, ~r/Explorer benchmark failed/, fn ->
              Mix.Tasks.Ab.Bench.run(args)
            end
          end)
        end)

      assert log == ""
      assert_received {:cleanup_failed, %{resource: :adapter_handle}}
      assert {:ok, decoded} = JSON.decode(output)
      assert decoded["status"] == "failed"
      assert decoded["cleanup"] == %{"status" => "failed", "error" => "handle_close_failed"}
      assert State.handle_count() == 0
      assert State.workspace_count() == 1
      scratch = Agent.get(AB.BenchTest.JsonScratchTracker, & &1)
      assert [{_, _, ^scratch, :retained, _}] = State.list_retained_workspaces()
      assert File.dir?(scratch)

      restored_log =
        capture_log([level: :debug], fn ->
          Logger.debug("logger-restored-check")
        end)

      assert restored_log =~ "logger-restored-check"
    after
      send(Process.whereis(AB.Bench.Admission), :retry_retained)

      wait_for(
        fn -> State.workspace_count() == 0 end,
        System.monotonic_time(:millisecond) + 5_000
      )

      if scratch = Agent.get(AB.BenchTest.JsonScratchTracker, & &1) do
        _ = File.rm_rf(scratch)
      end
    end
  end

  @tag timeout: 30_000
  test "killing Mix.Tasks.Ab.Bench never disables VM logging or mutates global Logger levels" do
    owner = self()
    supervisor = start_supervised!(Task.Supervisor)

    start_supervised!(%{
      id: AB.BenchTest.BlockingJsonOwner,
      start: {Agent, :start_link, [fn -> owner end, [name: AB.BenchTest.BlockingJsonOwner]]}
    })

    app_spec =
      {:application, :ab_bench_test_blocking_json,
       [
         description: ~c"Temporary blocking adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [AB.BenchTest.BlockingJsonTaskAdapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_blocking_json) end)

    primary_before = :logger.get_primary_config().level
    handlers_before = Map.new(:logger.get_handler_config(), &{&1.id, &1.level})
    args = ["--json", "--adapter", "AB.BenchTest.BlockingJsonTaskAdapter"]

    caller =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Mix.Tasks.Ab.Bench.run(args)
      end)

    assert_receive {:blocking_json_started, worker_pid}, 5_000
    worker_mon = Process.monitor(worker_pid)

    assert :logger.get_primary_config().level == primary_before
    assert Map.new(:logger.get_handler_config(), &{&1.id, &1.level}) == handlers_before

    during_log =
      capture_log([level: :debug], fn ->
        Logger.info("other-app-during-run")
      end)

    assert during_log =~ "other-app-during-run"

    Process.exit(caller.pid, :kill)
    assert {:exit, :killed} = Task.yield(caller, 2_000)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, :killed}, 2_000

    wait_for(
      fn -> State.handle_count() == 0 and State.workspace_count() == 0 end,
      System.monotonic_time(:millisecond) + 5_000
    )

    assert :logger.get_primary_config().level == primary_before
    assert Map.new(:logger.get_handler_config(), &{&1.id, &1.level}) == handlers_before

    after_other =
      capture_log([level: :debug], fn ->
        Logger.info("other-app-after-kill")
      end)

    assert after_other =~ "other-app-after-kill"

    after_bench =
      capture_log([level: :debug], fn ->
        Logger.debug("bench-after-kill", rung: 19)
      end)

    assert after_bench =~ "bench-after-kill"
  end

  @tag timeout: 60_000
  test "--json redirects adapter stdout away from the JSON stream" do
    owner = self()

    app_spec =
      {:application, :ab_bench_test_noisy_open,
       [
         description: ~c"Temporary noisy open_file adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [AB.BenchTest.NoisyOpenAdapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_noisy_open) end)

    args = ["--json", "--adapter", "AB.BenchTest.NoisyOpenAdapter"]

    stderr =
      capture_io(:stderr, fn ->
        stdout =
          capture_io(fn ->
            assert :ok = Mix.Tasks.Ab.Bench.run(args)
          end)

        send(owner, {:noisy_json_stdout, stdout})
      end)

    assert_received {:noisy_json_stdout, stdout}
    refute stdout =~ "Opening source"
    assert stderr =~ "Opening source"
    assert {:ok, decoded} = JSON.decode(stdout)
    assert decoded["status"] in ["partial", "failed"]
    assert_timing_completed(decoded["timings"]["open_file"])
  end

  @tag timeout: 60_000
  test "--adapter accepts Erlang modules and rejects unknown names without creating atoms" do
    app_spec =
      {:application, :ab_bench_test_erlang_adapter,
       [
         description: ~c"Temporary Erlang open_file adapter app for Mix.Tasks.Ab.Bench",
         vsn: ~c"0.1.0",
         modules: [:ab_bench_test_erlang_open_adapter]
       ]}

    assert :ok = :application.load(app_spec)
    on_exit(fn -> _ = :application.unload(:ab_bench_test_erlang_adapter) end)

    args = ["--json", "--adapter", "ab_bench_test_erlang_open_adapter"]

    output =
      capture_io(fn ->
        assert :ok = Mix.Tasks.Ab.Bench.run(args)
      end)

    assert {:ok, decoded} = JSON.decode(output)
    assert decoded["status"] in ["partial", "failed"]
    assert decoded["adapter"] == ":ab_bench_test_erlang_open_adapter"
    open_file = decoded["timings"]["open_file"]
    assert_timing_completed(open_file)
    assert open_file["implementation"] == ":ab_bench_test_erlang_open_adapter"

    missing = "ab_bench_missing_adapter_#{System.unique_integer([:positive])}"

    assert_raise Mix.Error, ~r/not a module in a loaded application/, fn ->
      Mix.Tasks.Ab.Bench.run(["--adapter", missing])
    end

    assert_raise ArgumentError, fn -> String.to_existing_atom(missing) end
    assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> missing) end

    unloaded = :ab_bench_unloaded_atom_adapter

    assert_raise Mix.Error, ~r/not a module in a loaded application/, fn ->
      Mix.Tasks.Ab.Bench.run(["--adapter", Atom.to_string(unloaded)])
    end
  end

  defp assert_timing_completed(%{status: :passed}), do: :ok
  defp assert_timing_completed(%{status: :failed, error: :over_target}), do: :ok
  defp assert_timing_completed(%{"status" => "passed"}), do: :ok
  defp assert_timing_completed(%{"status" => "failed", "error" => "over_target"}), do: :ok

  defp assert_timing_completed(entry) do
    flunk("expected timing entry to pass or only exceed target, got: #{inspect(entry)}")
  end

  def capture_cleanup_event([:ab, :bench, :cleanup_failed], _measurements, meta, pid) do
    send(pid, {:cleanup_failed, meta})
  end

  defp wait_for(predicate, deadline) do
    unless predicate.() do
      assert System.monotonic_time(:millisecond) < deadline
      :erlang.yield()
      wait_for(predicate, deadline)
    end
  end

  defp start_handle_tracker do
    init = fn -> %{open: %{}, events: []} end

    start_supervised!(%{
      id: AB.BenchTest.Handles,
      start: {Agent, :start_link, [init, [name: AB.BenchTest.Handles]]}
    })
  end
end

defmodule :ab_bench_test_erlang_open_adapter do
  @behaviour AB.Bench.Adapter

  @impl true
  def open_file(root, path), do: AB.Bench.Source.open_file(root, path)
end
