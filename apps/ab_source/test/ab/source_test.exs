defmodule AB.SourceTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AB.Bench
  alias AB.Source
  alias AB.Source.{HTML, Lexer}

  test "snapshot tests highlighting across all supported languages and plain-text fallback" do
    samples = [
      {"lib/app.ex", ~s|defmodule App do @doc "hi" def run(1), do: :ok # note|,
       [
         {:keyword, "defmodule"},
         {:module, "App"},
         {:keyword, "do"},
         {:attr, "@doc"},
         {:string, ~s("hi")},
         {:number, "1"},
         {:atom, ":ok"},
         {:comment, "# note"}
       ]},
      {"src/app.erl", ~s|run(X) when X > 0 -> "ok". % comment|,
       [{:keyword, "when"}, {:number, "0"}, {:string, ~s("ok")}, {:comment, "% comment"}]},
      {"lib/page.heex", ~s|<div class="a"><%= @name %></div>|,
       [{:tag, ~s(<div class="a">)}, {:keyword, "<%= @name %>"}, {:tag, "</div>"}]},
      {"index.html", ~s|<!-- c --><p>hi</p>|,
       [{:comment, "<!-- c -->"}, {:tag, "<p>"}, {:text, "hi"}, {:tag, "</p>"}]},
      {"data.json", ~s|{"key": 42, "ok": true}|,
       [{:attr, ~s("key")}, {:number, "42"}, {:attr, ~s("ok")}, {:keyword, "true"}]},
      {"patch.diff", "+added line", [{:diff_add, "+added line"}]},
      {"query.sql", "SELECT id FROM users WHERE active = 1 -- filter",
       [{:keyword, "SELECT"}, {:keyword, "FROM"}, {:keyword, "WHERE"}, {:comment, "-- filter"}]},
      {"main.c", ~s|#include <stdio.h> int main() { return 0; } // end|,
       [{:keyword, "#include"}, {:keyword, "int"}, {:keyword, "return"}, {:comment, "// end"}]},
      {"app.js", ~s|const x = "hi"; // js|,
       [{:keyword, "const"}, {:string, ~s("hi")}, {:comment, "// js"}]},
      {"notes.txt", "plain text <script>", [{:text, "plain text <script>"}]}
    ]

    for {path, line, expected_subset} <- samples do
      lang = Lexer.detect_language(path)
      tokens = Lexer.tokenize_line(line, lang)

      # Lossless reconstruction
      reconstructed = tokens |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
      assert reconstructed == line, "Lossy tokenization for #{path}"

      for expected <- expected_subset do
        assert expected in tokens,
               "Expected #{inspect(expected)} in #{inspect(tokens)} for #{path}"
      end
    end
  end

  test "computes folding ranges, line tags, snapshot tags, and XSS-safe HTML" do
    source = """
    # comment line 1
    # comment line 2
    defmodule Demo do
      def run do
        "<script>alert(1)</script>"
      end
    end
    """

    {:ok, doc} = Source.build("lib/demo.ex", source, viewport: :all)
    assert doc.language == :elixir
    assert doc.total_lines == 7
    assert String.starts_with?(doc.snapshot_tag, "sha256:")

    assert Enum.any?(
             doc.folding_ranges,
             &(&1.kind == :comment and &1.start_line == 1 and &1.end_line == 2)
           )

    assert Enum.any?(
             doc.folding_ranges,
             &(&1.kind == :block and &1.start_line == 3 and &1.end_line == 7)
           )

    assert Enum.any?(
             doc.folding_ranges,
             &(&1.kind == :block and &1.start_line == 4 and &1.end_line == 6)
           )

    rendered = Source.render_range(doc, 5, 5)
    assert [%{number: 5, html: html}] = rendered
    refute String.contains?(html, "<script>")
    assert String.contains?(html, "&lt;script&gt;")
  end

  test "rejects path traversal in open_file/2" do
    root = System.tmp_dir!()
    assert {:error, :outside_root} = Source.open_file(root, "../outside_secret.txt")
  end

  test "HTML.escape_html/1 escapes all special characters" do
    assert HTML.escape_html(~s(<a href="x">&'</a>)) ==
             "&lt;a href=&quot;x&quot;&gt;&amp;&#39;&lt;/a&gt;"
  end

  test "10,000-line file opens and highlights within Rung 19 target (250 ms)" do
    assert {:ok, report} = Bench.run(adapter: Source)
    assert report.timings.open_file.status == :passed
  end

  property "all lexers are 100% lossless on arbitrary printable UTF-8 lines" do
    langs = [:elixir, :erlang, :heex, :html, :json, :diff, :sql, :c, :javascript, :text]

    check all(
            lang <- StreamData.member_of(langs),
            line <- StreamData.string(:printable, max_length: 120)
          ) do
      clean = String.replace(line, ["\r", "\n"], " ")
      tokens = Lexer.tokenize_line(clean, lang)
      reconstructed = tokens |> Enum.map(&elem(&1, 1)) |> IO.iodata_to_binary()
      assert reconstructed == clean
    end
  end
end
