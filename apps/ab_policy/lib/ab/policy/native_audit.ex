defmodule AB.Policy.NativeAudit do
  @moduledoc """
  Detects packages that ship native code.

  agent_builder allows only the official OTP distribution and pure Erlang/Elixir
  packages (`AGENTS.md`, `docs/plan/ladder.md` decision D4). `audit_project/1`
  checks every fetched dependency for every Mix environment, every locked
  dependency, and every umbrella app. It needs nothing compiled, so it can run on
  a clean checkout right after `mix deps.get`.

  A package is flagged when it has any of:

    * a native source directory (`c_src/`, `native/`, `cpp_src/`)
    * a native build file at its root (`CMakeLists.txt`, `Cargo.toml`, `build.zig`,
      `go.mod`, `binding.gyp`), or a Makefile that invokes a native compiler
    * a Mix project that declares the `:elixir_make` compiler, Rustler, or a C
      precompiler, ignoring comments
    * a rebar port specification or the `pc` plugin
    * a native executable or library anywhere in its tree, detected by file
      header (ELF, Mach-O, PE) or by extension (`.so`, `.dll`, `.dylib`, `.node`)

  A package whose source is missing or cannot be read is a finding too: the audit
  never treats what it could not inspect as clean.
  """

  @native_dirs ~w(c_src native cpp_src)
  @always_native_files ~w(cmakelists.txt cargo.toml build.zig go.mod binding.gyp)
  @makefiles ~w(makefile gnumakefile makefile.win)
  @native_exts ~w(.so .dll .dylib .node)
  @skip_dirs ~w(.git)
  # Build and test output at a package's root (umbrella apps hold test fixtures in tmp/).
  @skip_root_dirs ~w(_build deps tmp)

  @makefile_compiler ~r/\$\((CC|CXX)\)|\b(gcc|g\+\+|clang|clang\+\+|cl\.exe|cargo|zig)\b|\bgo\s+build\b/
  @mix_markers [
    {~r/compilers:\s*\[[^\]]*:elixir_make\b/s, "declares the :elixir_make compiler"},
    {~r/\{\s*:elixir_make\s*,/, "depends on elixir_make"},
    {~r/\buse\s+Rustler\b/, "uses Rustler"},
    {~r/\{\s*:(rustler|rustler_precompiled)\s*,/, "depends on Rustler"},
    {~r/\{\s*:cc_precompiler\s*,/, "depends on a C precompiler"}
  ]
  @rebar_markers [
    {~r/\bport_specs\b/, "declares rebar port_specs"},
    {~r/\{\s*(project_)?plugins\s*,[^}]*\bpc\b/s, "uses the rebar pc plugin"}
  ]

  @typedoc "One reason a package was flagged."
  @type finding :: %{package: atom(), reason: String.t()}

  @typedoc "Options for `audit_project/1`."
  @type option ::
          {:deps_path, Path.t()}
          | {:lockfile, Path.t()}
          | {:apps_path, Path.t()}
          | {:allowlist, [atom()]}

  @doc """
  Audits a whole Mix project: fetched deps, locked deps and umbrella apps.

  Options: `:deps_path` (required), `:lockfile` (required), `:apps_path` (optional,
  for umbrellas) and `:allowlist` (packages approved to ship native code).
  """
  @spec audit_project([option()]) :: [finding()]
  def audit_project(opts) do
    deps_path = Keyword.fetch!(opts, :deps_path)
    allowlist = Keyword.get(opts, :allowlist, [])
    fetched = subdirs(deps_path)
    apps = opts |> Keyword.get(:apps_path) |> subdirs()

    {locked, lock_findings} = read_lock(Keyword.fetch!(opts, :lockfile))

    missing =
      for dep <- locked, not Map.has_key?(fetched, dep), dep not in allowlist do
        %{package: dep, reason: "is in the lockfile but not fetched; run mix deps.get"}
      end

    lock_findings ++ missing ++ scan(Map.merge(fetched, apps), allowlist)
  end

  @doc """
  Scans package directories and returns one finding per reason.

  `packages` maps a package name to its source directory. Packages listed in
  `allowlist` are skipped.
  """
  @spec scan(%{atom() => Path.t()}, [atom()]) :: [finding()]
  def scan(packages, allowlist \\ []) when is_map(packages) and is_list(allowlist) do
    packages
    |> Enum.reject(fn {name, _path} -> name in allowlist end)
    |> Enum.sort_by(fn {name, _path} -> name end)
    |> Enum.flat_map(fn {name, path} ->
      path |> reasons() |> Enum.map(&%{package: name, reason: &1})
    end)
  end

  @doc "Returns every reason the package at `path` ships native code or could not be inspected."
  @spec reasons(Path.t()) :: [String.t()]
  def reasons(path) do
    case File.ls(path) do
      {:ok, entries} ->
        dir_reasons(path, entries) ++
          build_file_reasons(path, entries) ++
          marker_reasons(path, "mix.exs", @mix_markers) ++
          marker_reasons(path, "rebar.config", @rebar_markers) ++
          binary_reasons(path)

      {:error, reason} ->
        ["source directory could not be read (#{:file.format_error(reason)})"]
    end
  end

  defp dir_reasons(path, entries) do
    for entry <- entries,
        String.downcase(entry) in @native_dirs,
        File.dir?(Path.join(path, entry)),
        do: "has a #{entry}/ directory"
  end

  defp build_file_reasons(path, entries) do
    Enum.flat_map(entries, fn entry ->
      file = Path.join(path, entry)
      name = String.downcase(entry)

      cond do
        not File.regular?(file) -> []
        name in @always_native_files -> ["has a #{entry} at its root"]
        name in @makefiles -> makefile_reasons(file, entry)
        true -> []
      end
    end)
  end

  defp makefile_reasons(file, entry) do
    case File.read(file) do
      {:ok, content} ->
        if Regex.match?(@makefile_compiler, content),
          do: ["has a #{entry} that invokes a native compiler"],
          else: []

      {:error, reason} ->
        ["#{entry} could not be read (#{:file.format_error(reason)})"]
    end
  end

  defp marker_reasons(path, file, markers) do
    full = Path.join(path, file)

    case File.read(full) do
      {:ok, content} ->
        code = strip_comments(content, file)
        for {regex, reason} <- markers, Regex.match?(regex, code), do: reason

      {:error, :enoent} ->
        []

      {:error, reason} ->
        ["#{file} could not be read (#{:file.format_error(reason)})"]
    end
  end

  # Approximate: drops line comments so a mention in a comment is not a finding.
  defp strip_comments(content, "rebar.config"), do: Regex.replace(~r/%.*$/m, content, "")
  defp strip_comments(content, _mix_exs), do: Regex.replace(~r/#.*$/m, content, "")

  defp binary_reasons(path) do
    {files, errors} = walk(path, true)

    native =
      files
      |> Enum.flat_map(fn file ->
        relative = Path.relative_to(file, path)

        case native_binary(file) do
          :native -> ["ships a native binary: #{relative}"]
          :not_native -> []
          {:error, reason} -> ["could not inspect #{relative} (#{:file.format_error(reason)})"]
        end
      end)

    unreadable =
      for {dir, reason} <- errors,
          do:
            "could not read directory #{Path.relative_to(dir, path)} (#{:file.format_error(reason)})"

    Enum.sort(native ++ unreadable)
  end

  defp walk(dir, root?) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, {[], []}, fn entry, {files, errors} ->
          full = Path.join(dir, entry)

          cond do
            entry in @skip_dirs or (root? and entry in @skip_root_dirs) ->
              {files, errors}

            File.dir?(full) ->
              {sub_files, sub_errors} = walk(full, false)
              {sub_files ++ files, sub_errors ++ errors}

            File.regular?(full) ->
              {[full | files], errors}

            true ->
              {files, errors}
          end
        end)

      {:error, reason} ->
        {[], [{dir, reason}]}
    end
  end

  @doc """
  Classifies one file by header and extension.

  Returns `:native` for ELF, Mach-O (thin or fat) and PE files, and for files with
  a native library extension; `:not_native` otherwise.
  """
  @spec native_binary(Path.t()) :: :native | :not_native | {:error, File.posix()}
  def native_binary(file) do
    if native_extension?(file) do
      :native
    else
      case read_header(file) do
        {:ok, header} -> if native_header?(header), do: :native, else: :not_native
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # Versioned libraries such as libfoo.so.1 count as .so.
  defp native_extension?(file) do
    name = file |> Path.basename() |> String.downcase()
    String.ends_with?(name, @native_exts) or Regex.match?(~r/\.so(\.\d+)+$/, name)
  end

  defp read_header(file) do
    case File.open(file, [:read, :binary], &IO.binread(&1, 8)) do
      {:ok, data} when is_binary(data) -> {:ok, data}
      {:ok, :eof} -> {:ok, <<>>}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp native_header?(<<0x7F, "ELF", _::binary>>), do: true
  defp native_header?(<<"MZ", _::binary>>), do: true
  defp native_header?(<<0xFE, 0xED, 0xFA, m, _::binary>>) when m in [0xCE, 0xCF], do: true
  defp native_header?(<<m, 0xFA, 0xED, 0xFE, _::binary>>) when m in [0xCE, 0xCF], do: true
  # 0xCAFEBABE is both a fat Mach-O and a Java class file. A fat binary stores a
  # small architecture count next; a class file stores its version (45 or more).
  defp native_header?(<<0xCA, 0xFE, 0xBA, 0xBE, count::32, _::binary>>), do: count < 45
  defp native_header?(_), do: false

  defp subdirs(nil), do: %{}

  defp subdirs(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        for entry <- entries,
            File.dir?(Path.join(dir, entry)),
            into: %{},
            do: {String.to_atom(entry), Path.join(dir, entry)}

      {:error, :enoent} ->
        %{}

      {:error, reason} ->
        raise File.Error, reason: reason, action: "list directory", path: dir
    end
  end

  defp read_lock(lockfile) do
    case File.read(lockfile) do
      {:ok, content} ->
        # mix.lock quotes every key, which would print a warning per entry.
        case Code.string_to_quoted(content, emit_warnings: false) do
          {:ok, {:%{}, _, pairs}} ->
            {for({name, _} <- pairs, is_atom(name) or is_binary(name), do: to_atom(name)), []}

          _ ->
            {[], [%{package: :"mix.lock", reason: "lockfile could not be parsed"}]}
        end

      {:error, :enoent} ->
        {[], []}

      {:error, reason} ->
        {[],
         [%{package: :"mix.lock", reason: "could not be read (#{:file.format_error(reason)})"}]}
    end
  end

  defp to_atom(name) when is_atom(name), do: name
  defp to_atom(name) when is_binary(name), do: String.to_atom(name)
end
