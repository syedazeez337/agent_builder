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

  # Matched against Makefile recipe lines only (lines that start with a tab).
  @makefile_compiler ~r/\$\((CC|CXX|LD)\)|\b(cc|c\+\+|gcc|g\+\+|clang|clang\+\+|cl|cl\.exe|link\.exe|cargo|zig|nmake)\b|\bgo\s+build\b/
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
  @type finding :: %{package: atom() | String.t(), reason: String.t()}

  @typedoc "Options for `audit_project/1`."
  @type option ::
          {:deps_path, Path.t()}
          | {:lockfile, Path.t()}
          | {:apps_path, Path.t()}
          | {:resolved, %{atom() => Path.t()}}
          | {:allowlist, [atom()]}

  @doc """
  Audits a whole Mix project.

  Covers every directory fetched into `:deps_path` (all environments), every
  locked dependency, every umbrella app under `:apps_path` (directories with a
  `mix.exs`), and every dependency Mix resolved for the current environment
  (`:resolved`, from `Mix.Project.deps_paths/0`), which includes `path:`
  dependencies outside `deps/`. Sources are deduplicated by path, never by name,
  so one source cannot hide another. `:allowlist` lists packages approved to ship
  native code.
  """
  @spec audit_project([option()]) :: [finding()]
  def audit_project(opts) do
    deps_path = Keyword.fetch!(opts, :deps_path)
    allowlist = Keyword.get(opts, :allowlist, [])
    resolved = Keyword.get(opts, :resolved, %{})
    {fetched, fetched_findings} = subdirs(deps_path)
    {raw_apps, app_findings} = opts |> Keyword.get(:apps_path) |> subdirs()
    apps = Map.filter(raw_apps, &mix_project?/1)

    {locked, lock_findings} = read_lock(Keyword.fetch!(opts, :lockfile))

    missing_locked =
      for dep <- locked, not Map.has_key?(fetched, dep), not allowlisted?(dep, allowlist) do
        %{package: dep, reason: "is in the lockfile but not fetched; run mix deps.get"}
      end

    missing_resolved =
      for {dep, path} <- Enum.sort(resolved),
          not File.dir?(path),
          not allowlisted?(dep, allowlist) do
        %{package: dep, reason: "is resolved by Mix but its source is missing: #{path}"}
      end

    sources =
      [fetched, apps, Map.filter(resolved, fn {_dep, path} -> File.dir?(path) end)]
      |> Enum.flat_map(&Map.to_list/1)
      |> Enum.uniq_by(fn {_name, path} -> dedupe_key(path) end)

    fetched_findings ++
      app_findings ++
      lock_findings ++ missing_locked ++ missing_resolved ++ scan(sources, allowlist)
  end

  defp mix_project?({_name, path}), do: File.regular?(Path.join(path, "mix.exs"))

  @doc """
  Scans package directories and returns one finding per reason.

  `packages` is a map or list of `{name, source_directory}`. Packages listed in
  `allowlist` are skipped. The same name may appear more than once with different
  sources; each source is scanned.
  """
  @spec scan(%{optional(atom() | String.t()) => Path.t()} | [{atom() | String.t(), Path.t()}], [
          atom()
        ]) :: [finding()]
  def scan(packages, allowlist \\ []) when is_list(allowlist) do
    packages
    |> Enum.reject(fn {name, _path} -> allowlisted?(name, allowlist) end)
    |> Enum.sort()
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
        recipes =
          content
          |> String.split(["\r\n", "\n"])
          |> Enum.filter(&String.starts_with?(&1, "\t"))
          |> Enum.map(&strip_line_comments(&1, ?#))

        if Enum.any?(recipes, &Regex.match?(@makefile_compiler, &1)),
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

  # String-aware line-comment stripper so `#` or `%` inside string literals
  # never hides a trailing native marker.
  defp strip_comments(content, "rebar.config"), do: strip_line_comments(content, ?%)
  defp strip_comments(content, _mix_exs), do: strip_line_comments(content, ?#)

  defp strip_line_comments(content, comment_char) do
    strip_scan(content, comment_char, :code, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp strip_scan(<<>>, _comment, _mode, acc), do: acc

  defp strip_scan(<<c, rest::binary>>, c, :code, acc) do
    strip_scan(skip_to_newline(rest), c, :code, acc)
  end

  defp strip_scan(<<"\"", rest::binary>>, comment, :code, acc) do
    strip_scan(rest, comment, :double_quote, ["\"" | acc])
  end

  defp strip_scan(<<"'", rest::binary>>, comment, :code, acc) do
    strip_scan(rest, comment, :single_quote, ["'" | acc])
  end

  defp strip_scan(<<"\\", ch, rest::binary>>, comment, :double_quote, acc) do
    strip_scan(rest, comment, :double_quote, [<<?\\, ch>> | acc])
  end

  defp strip_scan(<<"\"", rest::binary>>, comment, :double_quote, acc) do
    strip_scan(rest, comment, :code, ["\"" | acc])
  end

  defp strip_scan(<<"\\", ch, rest::binary>>, comment, :single_quote, acc) do
    strip_scan(rest, comment, :single_quote, [<<?\\, ch>> | acc])
  end

  defp strip_scan(<<"'", rest::binary>>, comment, :single_quote, acc) do
    strip_scan(rest, comment, :code, ["'" | acc])
  end

  defp strip_scan(<<ch, rest::binary>>, comment, mode, acc) do
    strip_scan(rest, comment, mode, [ch | acc])
  end

  defp skip_to_newline(<<>>), do: <<>>
  defp skip_to_newline(<<"\n", _::binary>> = rest), do: rest
  defp skip_to_newline(<<_, rest::binary>>), do: skip_to_newline(rest)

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

    uninspected =
      for {entry, why} <- errors,
          do: "could not inspect #{Path.relative_to(entry, path)} (#{why})"

    Enum.sort(native ++ uninspected)
  end

  # Returns {regular_files, [{path, why}]}. Symlinks are not followed: a link can
  # point outside the package, so it is reported instead of trusted.
  defp walk(dir, root?) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.reduce(entries, {[], []}, fn entry, {files, errors} ->
          full = Path.join(dir, entry)

          if entry in @skip_dirs or (root? and entry in @skip_root_dirs) do
            {files, errors}
          else
            case File.lstat(full) do
              {:ok, %File.Stat{type: :directory}} ->
                {sub_files, sub_errors} = walk(full, false)
                {sub_files ++ files, sub_errors ++ errors}

              {:ok, %File.Stat{type: :regular}} ->
                {[full | files], errors}

              {:ok, %File.Stat{type: :symlink}} ->
                {files, [{full, "symbolic link, not followed"} | errors]}

              {:ok, %File.Stat{type: type}} ->
                {files, [{full, "unexpected file type #{type}"} | errors]}

              {:error, reason} ->
                {files, [{full, :file.format_error(reason) |> to_string()} | errors]}
            end
          end
        end)

      {:error, reason} ->
        {[], [{dir, :file.format_error(reason) |> to_string()}]}
    end
  end

  @doc """
  Classifies one file by header and extension.

  Returns `:native` for ELF, Mach-O (thin or fat) and PE files, and for files with
  a native library extension; `:not_native` otherwise.
  """
  @spec native_binary(Path.t()) :: :native | :not_native | {:error, File.posix()}
  def native_binary(file) do
    if native_extension?(file), do: :native, else: classify(file)
  end

  # Versioned libraries such as libfoo.so.1 count as .so.
  defp native_extension?(file) do
    name = file |> Path.basename() |> String.downcase()
    String.ends_with?(name, @native_exts) or Regex.match?(~r/\.so(\.\d+)+$/, name)
  end

  defp classify(file) do
    case :file.open(file, [:read, :binary, :raw]) do
      {:ok, io} ->
        try do
          case :file.pread(io, 0, 64) do
            {:ok, header} -> if native_header?(header, io), do: :native, else: :not_native
            :eof -> :not_native
            {:error, reason} -> {:error, reason}
          end
        after
          :file.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp native_header?(<<0x7F, "ELF", _::binary>>, _io), do: true

  # "MZ" alone is not enough (plain text can start with it): a PE image stores the
  # offset of its "PE\0\0" signature at 0x3C.
  defp native_header?(<<"MZ", _::binary-size(58), pe_offset::little-32, _::binary>>, io) do
    pe_offset < 0x10000000 and :file.pread(io, pe_offset, 4) == {:ok, <<"PE", 0, 0>>}
  end

  # Thin Mach-O, 32 and 64 bit, both byte orders.
  defp native_header?(<<0xFE, 0xED, 0xFA, m, _::binary>>, _io) when m in [0xCE, 0xCF], do: true
  defp native_header?(<<m, 0xFA, 0xED, 0xFE, _::binary>>, _io) when m in [0xCE, 0xCF], do: true

  # 0xCAFEBABE is both a fat Mach-O and a Java class file. A fat binary stores a
  # small architecture count next; a class file stores its version (45 or more).
  defp native_header?(<<0xCA, 0xFE, 0xBA, 0xBE, count::32, _::binary>>, _io), do: count < 45

  # 0xCAFEBABF is the 64-bit fat Mach-O header.
  defp native_header?(<<0xCA, 0xFE, 0xBA, 0xBF, _::binary>>, _io), do: true
  defp native_header?(_header, _io), do: false

  defp subdirs(nil), do: {%{}, []}

  defp subdirs(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        found =
          for entry <- entries,
              File.dir?(Path.join(dir, entry)),
              into: %{},
              do: {safe_package_name(entry), Path.join(dir, entry)}

        {found, []}

      {:error, :enoent} ->
        {%{}, []}

      {:error, reason} ->
        {%{},
         [
           %{
             package: safe_package_name(Path.basename(dir)),
             reason: "directory #{dir} could not be read (#{:file.format_error(reason)})"
           }
         ]}
    end
  end

  defp read_lock(lockfile) do
    case File.read(lockfile) do
      {:ok, content} ->
        # mix.lock quotes every key, which would print a warning per entry.
        case Code.string_to_quoted(content, emit_warnings: false) do
          {:ok, {:%{}, _, pairs}} ->
            {for(
               {name, _} <- pairs,
               is_atom(name) or is_binary(name),
               do: safe_package_name(name)
             ), []}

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

  defp safe_package_name(name) when is_atom(name), do: name

  defp safe_package_name(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> name
  end

  defp allowlisted?(name, allowlist) do
    name in allowlist or
      (is_binary(name) and Enum.any?(allowlist, &(Atom.to_string(&1) == name)))
  end

  defp dedupe_key(path) do
    expanded = Path.expand(path)

    case :os.type() do
      {:unix, :linux} -> expanded
      _ -> String.downcase(expanded)
    end
  end
end
