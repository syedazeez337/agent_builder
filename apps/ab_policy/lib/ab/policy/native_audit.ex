defmodule AB.Policy.NativeAudit do
  @moduledoc """
  Detects dependencies that ship native code.

  agent_builder allows only the official OTP distribution and pure Erlang/Elixir
  packages (see `AGENTS.md` and `docs/plan/ladder.md`, decision D4). A dependency
  is flagged when it has any of:

    * a native source directory (`c_src/`, `native/`, `cpp_src/`)
    * a native build file at its root (`Makefile`, `CMakeLists.txt`, `Cargo.toml`, ...)
    * a Mix project that uses the `:elixir_make` compiler, Rustler or a precompiler
    * a rebar port specification or the `pc` plugin
    * a native binary under `priv/` (`.so`, `.dll`, `.dylib`, `.exe`, `.node`)
  """

  @native_dirs ~w(c_src native cpp_src)
  @native_build_files ~w(Makefile makefile GNUmakefile Makefile.win CMakeLists.txt Cargo.toml build.zig go.mod binding.gyp)
  @native_binary_exts ~w(.so .dll .dylib .exe .node)
  @mix_markers [
    {~r/:elixir_make\b/, "uses the :elixir_make compiler"},
    {~r/\bRustler\b|:rustler\b|rustler_precompiled/, "uses Rustler"},
    {~r/:cc_precompiler\b|CCPrecompiler/, "uses a C precompiler"}
  ]
  @rebar_markers [
    {~r/\bport_specs\b/, "declares rebar port_specs"},
    {~r/\{plugins,[^}]*\bpc\b/s, "uses the rebar pc plugin"}
  ]

  @typedoc "One reason a dependency was flagged."
  @type finding :: %{dep: atom(), reason: String.t()}

  @doc """
  Scans dependency directories and returns one finding per reason.

  `deps` maps a dependency name to its source directory, as returned by
  `Mix.Project.deps_paths/0`. Dependencies listed in `allowlist` are skipped.
  """
  @spec scan(%{atom() => Path.t()}, [atom()]) :: [finding()]
  def scan(deps, allowlist \\ []) when is_map(deps) and is_list(allowlist) do
    deps
    |> Enum.reject(fn {dep, _path} -> dep in allowlist end)
    |> Enum.sort_by(fn {dep, _path} -> dep end)
    |> Enum.flat_map(fn {dep, path} ->
      path |> reasons() |> Enum.map(&%{dep: dep, reason: &1})
    end)
  end

  @doc "Returns every reason the dependency at `path` ships native code."
  @spec reasons(Path.t()) :: [String.t()]
  def reasons(path) do
    dir_reasons(path) ++
      build_file_reasons(path) ++
      marker_reasons(Path.join(path, "mix.exs"), @mix_markers) ++
      marker_reasons(Path.join(path, "rebar.config"), @rebar_markers) ++
      binary_reasons(path)
  end

  defp dir_reasons(path) do
    for dir <- @native_dirs, File.dir?(Path.join(path, dir)), do: "has a #{dir}/ directory"
  end

  defp build_file_reasons(path) do
    for file <- @native_build_files,
        File.regular?(Path.join(path, file)),
        do: "has a #{file} at its root"
  end

  defp marker_reasons(file, markers) do
    case File.read(file) do
      {:ok, content} ->
        for {regex, reason} <- markers, Regex.match?(regex, content), do: reason

      {:error, _} ->
        []
    end
  end

  defp binary_reasons(path) do
    priv = Path.join(path, "priv")

    priv
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(
      &(File.regular?(&1) and String.downcase(Path.extname(&1)) in @native_binary_exts)
    )
    |> Enum.sort()
    |> Enum.map(&"ships a native binary: priv/#{Path.relative_to(&1, priv)}")
  end
end
