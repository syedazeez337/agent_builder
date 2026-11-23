defmodule AB.Bench.Fixtures do
  @moduledoc "Deterministic plain-file repositories and their named query expectations."

  alias AB.Bench.{Adapter, Targets}

  @type files :: [{Path.t(), iodata()}]
  @type query_case :: %{
          name: String.t(),
          query: Adapter.query(),
          expected: [Adapter.symbol()]
        }
  @type fixture :: %{
          name: String.t(),
          files: files(),
          rename: %{change: Adapter.change(), source: binary()},
          before: [query_case()],
          after: [query_case()]
        }

  @open_path "lib/open_sample.ex"

  @doc "Returns baseline files, a rename and query expectations for each language mix."
  @spec accuracy() :: [fixture()]
  def accuracy, do: [elixir(), erlang(), mixed()]

  @doc "Returns the generated source files for the mixed-language indexing workload."
  @spec scale_files(pos_integer()) :: Enumerable.t()
  def scale_files(count \\ Targets.all().index.files) when is_integer(count) and count >= 3 do
    Stream.concat([open_sample()], Stream.map(1..(count - 1), &scale_module/1))
  end

  @doc "Returns the path and exact bytes for the file-open workload."
  @spec open_sample() :: {Path.t(), binary()}
  def open_sample do
    lines = Targets.all().open_file.lines

    body =
      for line <- 1..(lines - 6) do
        "      {#{line}, offset + #{line}, \"sample #{line}\"},\n"
      end

    source =
      IO.iodata_to_binary([
        "defmodule Bench.Scale.OpenSample do\n  def rows(offset) do\n    [\n",
        body,
        "    ]\n  end\nend\n"
      ])

    {@open_path, source}
  end

  @doc "Returns definition probes covering every generated scale file to verify the timed index scanned the repo."
  @spec scale_probes(pos_integer()) :: [query_case()]
  def scale_probes(count \\ Targets.all().index.files) when is_integer(count) and count >= 3 do
    [definition("scale-open-sample", "Bench.Scale.OpenSample.rows/1")] ++
      for i <- 1..(count - 1) do
        {number, id} = probe_entry(i)
        definition("scale-#{number}", id)
      end
  end

  defp probe_entry(i) when rem(i, 2) == 0, do: {i, "bench_scale_#{i}:run/1"}
  defp probe_entry(i), do: {i, "Bench.Scale.Mod#{i}.run/1"}

  defp elixir do
    old = "Fixture.Elixir.Legacy.run/1"
    new = "Fixture.Elixir.Current.execute/1"

    rename =
      rename(
        "lib/legacy.ex",
        "lib/current.ex",
        """
        defmodule Fixture.Elixir.Current do
          def execute(value), do: Fixture.Elixir.Walk.sum([value])
        end
        """
      )

    fixture = %{
      name: "elixir",
      files: [
        {"lib/macros.ex",
         """
         defmodule Fixture.Elixir.Macros do
           defmacro twice(value), do: quote(do: 2 * unquote(value))
         end
         """},
        {"lib/walk.ex",
         """
         defmodule Fixture.Elixir.Walk do
           import Fixture.Elixir.Macros

           def sum([]), do: 0
           def sum([head | tail]), do: twice(head) + sum(tail)

           @doc "Computes the quuxchecksum."
           def checksum(values), do: sum(values)

           def dispatch(module, function, value), do: apply(module, function, [value])
         end
         """},
        {"lib/caller.ex",
         """
         defmodule Fixture.Elixir.Caller do
           def delegate(value), do: Fixture.Elixir.Legacy.run(value)
         end
         """},
        {rename.change.from,
         """
         defmodule Fixture.Elixir.Legacy do
           def run(value), do: Fixture.Elixir.Walk.sum([value])
         end
         """}
      ],
      rename: rename,
      queries: [
        definition("elixir-recursive-definition", "Fixture.Elixir.Walk.sum/1"),
        query("elixir-recursive-call", :callees, "Fixture.Elixir.Walk.sum/1", [
          "Fixture.Elixir.Walk.sum/1",
          "Fixture.Elixir.Macros.twice/1"
        ]),
        definition("elixir-macro-definition", "Fixture.Elixir.Macros.twice/1"),
        query("elixir-unresolved-apply", :callees, "Fixture.Elixir.Walk.dispatch/3", []),
        query("elixir-dynamic-call-recorded", :dynamic_callers, "Fixture.Elixir.Walk", [
          "Fixture.Elixir.Walk.dispatch/3"
        ]),
        query("elixir-doc-search", :search, "quuxchecksum", ["Fixture.Elixir.Walk.checksum/1"])
      ]
    }

    snapshots(
      fixture,
      old,
      new,
      [
        query("old-symbol-callees", :callees, old, ["Fixture.Elixir.Walk.sum/1"]),
        query("cross-file-caller-before", :callees, "Fixture.Elixir.Caller.delegate/1", [old])
      ],
      [
        query("renamed-symbol-callees", :callees, new, ["Fixture.Elixir.Walk.sum/1"]),
        query("old-symbol-callees-removed", :callees, old, []),
        query("cross-file-caller-after", :callees, "Fixture.Elixir.Caller.delegate/1", [])
      ]
    )
  end

  defp erlang do
    old = "bench_erl_legacy:run/1"
    new = "bench_erl_current:execute/1"

    rename =
      rename(
        "src/bench_erl_legacy.erl",
        "src/bench_erl_current.erl",
        """
        -module(bench_erl_current).
        -export([execute/1]).
        execute(Value) -> bench_erl_walk:even(Value).
        """
      )

    fixture = %{
      name: "erlang",
      files: [
        {"src/bench_erl_walk.erl",
         """
         -module(bench_erl_walk).
         -export([even/1, odd/1, dispatch/2]).
         -define(NEXT(N), odd(N - 1)).

         even(0) -> true;
         even(N) when N > 0 -> ?NEXT(N).
         odd(0) -> false;
         odd(N) when N > 0 -> even(N - 1).

         dispatch(Fun, Value) -> Fun(Value).
         """},
        {"src/bench_erl_caller.erl",
         """
         -module(bench_erl_caller).
         -export([delegate/1]).

         delegate(Value) -> bench_erl_legacy:run(Value).
         """},
        {rename.change.from,
         """
         -module(bench_erl_legacy).
         -export([run/1]).
         run(Value) -> bench_erl_walk:even(Value).
         """}
      ],
      rename: rename,
      queries: [
        definition("erlang-recursive-definition", "bench_erl_walk:even/1"),
        query("erlang-macro-expansion", :callees, "bench_erl_walk:even/1", [
          "bench_erl_walk:odd/1"
        ]),
        query("erlang-mutual-recursion", :callees, "bench_erl_walk:odd/1", [
          "bench_erl_walk:even/1"
        ]),
        query("erlang-unresolved-fun", :callees, "bench_erl_walk:dispatch/2", []),
        query("erlang-dynamic-call-recorded", :dynamic_callers, "bench_erl_walk", [
          "bench_erl_walk:dispatch/2"
        ])
      ]
    }

    snapshots(
      fixture,
      old,
      new,
      [
        query("old-symbol-callees", :callees, old, ["bench_erl_walk:even/1"]),
        query("cross-file-caller-before", :callees, "bench_erl_caller:delegate/1", [old])
      ],
      [
        query("renamed-symbol-callees", :callees, new, ["bench_erl_walk:even/1"]),
        query("old-symbol-callees-removed", :callees, old, []),
        query("cross-file-caller-after", :callees, "bench_erl_caller:delegate/1", [])
      ]
    )
  end

  defp mixed do
    old = "Fixture.Mixed.Legacy.run/1"
    new = "Fixture.Mixed.Current.execute/1"

    rename =
      rename(
        "lib/legacy.ex",
        "lib/current.ex",
        "defmodule Fixture.Mixed.Current do\n  def execute(n), do: :bench_mixed_math.twice(n)\nend\n"
      )

    fixture = %{
      name: "mixed",
      files: [
        {"lib/bridge.ex",
         """
         defmodule Fixture.Mixed.Bridge do
           def from_elixir(n), do: :bench_mixed_math.twice(n)
           def increment(n), do: n + 1
         end
         """},
        {"src/bench_mixed_math.erl",
         """
         -module(bench_mixed_math).
         -export([twice/1, from_erlang/1, call_legacy/1]).

         twice(N) -> N * 2.
         from_erlang(N) -> 'Elixir.Fixture.Mixed.Bridge':increment(N).
         call_legacy(N) -> 'Elixir.Fixture.Mixed.Legacy':run(N).
         """},
        {rename.change.from,
         "defmodule Fixture.Mixed.Legacy do\n  def run(n), do: :bench_mixed_math.twice(n)\nend\n"}
      ],
      rename: rename,
      queries: [
        query("elixir-calls-erlang", :callees, "Fixture.Mixed.Bridge.from_elixir/1", [
          "bench_mixed_math:twice/1"
        ]),
        query("erlang-calls-elixir", :callees, "bench_mixed_math:from_erlang/1", [
          "Fixture.Mixed.Bridge.increment/1"
        ])
      ]
    }

    snapshots(
      fixture,
      old,
      new,
      [
        query("old-symbol-callees", :callees, old, ["bench_mixed_math:twice/1"]),
        query("cross-file-caller-before", :callees, "bench_mixed_math:call_legacy/1", [old])
      ],
      [
        query("renamed-elixir-calls-erlang", :callees, new, ["bench_mixed_math:twice/1"]),
        query("old-symbol-callees-removed", :callees, old, []),
        query("cross-file-caller-after", :callees, "bench_mixed_math:call_legacy/1", [])
      ]
    )
  end

  defp scale_module(i) when rem(i, 2) == 0 do
    module = "bench_scale_#{i}"
    path = "src/group_#{rem(div(i, 2), 20)}/#{module}.erl"
    source = "-module(#{module}).\n-export([run/1]).\nrun(Value) -> Value + #{i}.\n"
    {path, source}
  end

  defp scale_module(i) do
    path = "lib/group_#{rem(div(i, 2), 20)}/mod_#{i}.ex"
    source = "defmodule Bench.Scale.Mod#{i} do\n  def run(value), do: value + #{i}\nend\n"
    {path, source}
  end

  defp rename(from, to, source),
    do: %{change: %{kind: :renamed, from: from, to: to}, source: source}

  defp snapshots(fixture, old, new, before_only, after_only) do
    {queries, fixture} = Map.pop!(fixture, :queries)

    Map.merge(fixture, %{
      before:
        queries ++
          before_only ++
          [
            definition("old-symbol-present", old),
            query("new-symbol-absent", :definition, new, [])
          ],
      after:
        queries ++
          after_only ++
          [
            definition("new-symbol-present", new),
            query("old-symbol-removed", :definition, old, [])
          ]
    })
  end

  defp definition(name, symbol), do: query(name, :definition, symbol, [symbol])

  defp query(name, kind, input, expected),
    do: %{name: name, query: %{kind: kind, input: input}, expected: expected}
end
