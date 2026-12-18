defmodule AB.Agent.RepoGrounding do
  @moduledoc """
  Turn-0 repository and build-convention grounding (#175, v10-D).

  Inspects `worktree` (and up to 16 depth-1 subdirectories when the root has no
  build markers, e.g. `/app/caffe/`) once at session start using pure-Elixir
  file checks (zero OS spawns, <2 ms) and emits a compact, deterministic,
  KV-cache-stable summary (<= 600 bytes) of build systems, build precedence
  (e.g., `Makefile.config` + `Makefile` vs `CMakeLists.txt`), detected test
  runners, and README build hints.
  """

  @max_readme_bytes 16_384
  @max_subdirs 16
  @max_summary_bytes 600
  @ignored_subdirs MapSet.new([
                     ".git",
                     "_build",
                     "deps",
                     "node_modules",
                     ".venv",
                     "venv",
                     "target",
                     "dist",
                     "build",
                     "__pycache__",
                     "tmp",
                     "logs"
                   ])

  @doc """
  Returns a compact, deterministic summary string of detected build systems and
  test runners in `worktree`, or `nil` if no recognized project markers exist.
  """
  @spec summarize(String.t()) :: String.t() | nil
  def summarize(worktree) when is_binary(worktree) do
    case summarize_dir(worktree, nil) do
      nil -> summarize_depth_one_subdirs(worktree)
      summary -> bound_summary(summary)
    end
  end

  defp summarize_depth_one_subdirs(worktree) do
    worktree
    |> list_root_entries()
    |> Enum.reject(fn name ->
      String.starts_with?(name, ".") or MapSet.member?(@ignored_subdirs, name)
    end)
    |> Enum.filter(fn name -> File.dir?(Path.join(worktree, name)) end)
    |> Enum.take(@max_subdirs)
    |> Enum.flat_map(fn name ->
      case summarize_dir(Path.join(worktree, name), name <> "/") do
        nil -> []
        text -> [text]
      end
    end)
    |> case do
      [] -> nil
      parts -> parts |> Enum.join("\n") |> bound_summary()
    end
  end

  defp summarize_dir(dir, prefix) do
    entries = list_root_entries(dir)

    if entries == [] do
      nil
    else
      entry_set = MapSet.new(entries)
      build_systems = detect_build_systems(entry_set)
      test_runners = detect_test_runners(entry_set)
      readme_hint = extract_readme_build_hint(dir, entries)
      tag = if is_binary(prefix), do: " (#{prefix})", else: ""

      lines =
        []
        |> maybe_append(
          build_systems != [],
          "build_conventions#{tag}: " <> Enum.join(build_systems, "; ")
        )
        |> maybe_append(
          test_runners != [],
          "test_runners#{tag}: " <> Enum.join(test_runners, ", ")
        )
        |> maybe_append(
          is_binary(readme_hint),
          "readme_build_hint#{tag}: " <> to_string(readme_hint)
        )

      case lines do
        [] -> nil
        _ -> Enum.join(lines, "\n")
      end
    end
  end

  defp bound_summary(text) when byte_size(text) <= @max_summary_bytes, do: text

  defp bound_summary(text) do
    String.slice(text, 0, @max_summary_bytes - 3) <> "..."
  end

  defp list_root_entries(worktree) do
    case File.ls(worktree) do
      {:ok, names} -> Enum.sort(names)
      _ -> []
    end
  end

  defp detect_build_systems(entries) do
    has? = &MapSet.member?(entries, &1)
    has_makefile? = has?.("Makefile") or has?.("GNUmakefile")
    has_makefile_cfg? = has?.("Makefile.config") or has?.("Makefile.config.example")
    has_cmake? = has?.("CMakeLists.txt")

    []
    |> maybe_append(
      has_makefile? and has_makefile_cfg? and has_cmake?,
      "Makefile + Makefile.config (primary documented build; prefer over CMakeLists.txt unless instructed)"
    )
    |> maybe_append(
      has_makefile? and not (has_makefile_cfg? and has_cmake?),
      if(has_makefile_cfg?, do: "Makefile + Makefile.config", else: "Makefile")
    )
    |> maybe_append(
      has_cmake? and not (has_makefile? and has_makefile_cfg?),
      "CMake (CMakeLists.txt)"
    )
    |> maybe_append(has?.("mix.exs"), "Elixir/Mix (mix.exs)")
    |> maybe_append(has?.("Cargo.toml"), "Rust/Cargo (Cargo.toml)")
    |> maybe_append(has?.("pyproject.toml"), "Python (pyproject.toml)")
    |> maybe_append(has?.("setup.py") and not has?.("pyproject.toml"), "Python (setup.py)")
    |> maybe_append(has?.("package.json"), "Node.js (package.json)")
    |> maybe_append(has?.("go.mod"), "Go (go.mod)")
    |> maybe_append(has?.("configure") or has?.("configure.ac"), "Autotools (configure)")
    |> maybe_append(has?.("pom.xml"), "Maven (pom.xml)")
    |> maybe_append(has?.("build.gradle") or has?.("build.gradle.kts"), "Gradle")
  end

  defp detect_test_runners(entries) do
    has? = &MapSet.member?(entries, &1)

    []
    |> maybe_append(has?.("mix.exs"), "mix test")
    |> maybe_append(
      has?.("pytest.ini") or has?.("pyproject.toml") or has?.("conftest.py") or has?.("tests"),
      "pytest"
    )
    |> maybe_append(has?.("Cargo.toml"), "cargo test")
    |> maybe_append(has?.("go.mod"), "go test ./...")
    |> maybe_append(has?.("package.json"), "npm test")
    |> maybe_append(has?.("CMakeLists.txt"), "ctest")
  end

  defp extract_readme_build_hint(worktree, entries) do
    readme =
      Enum.find(entries, fn name ->
        String.downcase(name) in ["readme.md", "readme.rst", "readme.txt", "readme"]
      end)

    with name when is_binary(name) <- readme,
         path <- Path.join(worktree, name),
         {:ok, raw} <- read_bounded(path, @max_readme_bytes) do
      raw
      |> String.split(~r/\r?\n/)
      |> Enum.find(fn line ->
        trimmed = String.trim(line)

        byte_size(trimmed) in 6..140 and
          Regex.match?(
            ~r/\A(?:\$\s*)?(?:make\b|cmake\b|mix\s+(?:compile|test)\b|cargo\s+(?:build|test)\b|pytest\b|\.\/configure\b|cp\s+Makefile\.config)/,
            trimmed
          )
      end)
      |> case do
        nil -> nil
        line -> String.trim(line)
      end
    else
      _ -> nil
    end
  end

  defp read_bounded(path, limit) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, limit) do
            data when is_binary(data) -> {:ok, data}
            _ -> {:error, :empty}
          end
        after
          File.close(io)
        end

      err ->
        err
    end
  end

  defp maybe_append(list, true, item), do: list ++ [item]
  defp maybe_append(list, false, _item), do: list
end
