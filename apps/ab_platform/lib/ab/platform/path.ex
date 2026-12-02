defmodule AB.Platform.Path do
  @moduledoc """
  Native path normalization, comparison and containment.

  Comparison uses the host's default case convention. Pass
  `case_sensitive: true` on a case-sensitive Windows or macOS volume.
  Case-insensitive comparisons use Unicode case folding. macOS comparisons
  account for canonical equivalence. UNC server and share names stay
  case-insensitive when the path inside the share is case-sensitive.
  """

  alias AB.Platform
  alias Elixir.Path, as: NativePath

  @windows_invalid ~r/[\x00-\x1F<>:"|?*]/u
  @windows_device ~r/\A(?:con|prn|aux|nul|conin\$|conout\$|(?:com|lpt)[0-9¹²³]) *(?:\.|\z)/iu
  @windows_separators [?/, ?\\]

  @type options :: [case_sensitive: boolean()]
  @type reason :: :invalid_path | :invalid_options | :outside_root | File.posix()

  @doc """
  Resolves a UTF-8 path against an absolute base or the current directory.

  Collapses dot segments lexically and preserves the drive or UNC share root
  on Windows. A leading tilde is literal. Volume-relative names and ambiguous
  Win32 aliases are invalid.
  """
  @spec normalize(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, reason()}
  def normalize(path, base \\ nil) do
    os = Platform.os_family()

    with :ok <- validate(path, os) do
      case NativePath.type(path) do
        :absolute ->
          normalize_absolute(path, os)

        :relative ->
          with {:ok, base} <- absolute_base(base, os) do
            normalize_absolute(NativePath.join(base, path), os)
          end

        :volumerelative ->
          {:error, :invalid_path}
      end
    end
  end

  @doc "Checks whether a normalized absolute host path is a filesystem root."
  @spec root?(String.t()) :: boolean()
  def root?(path) do
    match?({:ok, _, []}, split_root(NativePath.split(path), Platform.os_family()))
  end

  @doc """
  Validates a single path component for the selected OS without filesystem I/O.

  Accepts a filename or directory name. Separators and dot traversal
  components are invalid.
  """
  @spec validate_segment(String.t(), Platform.os_family()) ::
          {:ok, String.t()} | {:error, :invalid_path}
  def validate_segment(segment, os) do
    separators = if os == :windows, do: ["/", "\\"], else: ["/"]

    with :ok <- validate(segment, os),
         false <- segment in [".", ".."] or String.contains?(segment, separators),
         :ok <- validate_segments([segment], os) do
      {:ok, segment}
    else
      _ -> {:error, :invalid_path}
    end
  end

  @doc "Compares two normalized paths using the selected case convention."
  @spec equal?(String.t(), String.t(), options()) :: {:ok, boolean()} | {:error, reason()}
  def equal?(left, right, opts \\ []) do
    with {:ok, left, right} <- comparison_parts(left, right, opts) do
      {:ok, left == right}
    end
  end

  @doc """
  Checks whether a normalized path is equal to or a descendant of a root.

  This is a lexical check. Use `resolve_within/2` for a relative path that
  must stay below the specified root throughout traversal.
  """
  @spec within?(String.t(), String.t(), options()) :: {:ok, boolean()} | {:error, reason()}
  def within?(root, path, opts \\ []) do
    with {:ok, root, path} <- comparison_parts(root, path, opts) do
      {:ok, List.starts_with?(path, root)}
    end
  end

  @doc """
  Resolves a relative path under a supplied root.

  Rejects absolute inputs and any attempt to traverse above the root, even
  if later components would return to it. This is lexical and works before
  the directory exists. For file operations, callers need a trusted tree
  where links and filesystem aliases cannot redirect the path.
  """
  @spec resolve_within(String.t(), String.t()) :: {:ok, String.t()} | {:error, reason()}
  def resolve_within(root, relative) do
    os = Platform.os_family()

    with {:ok, root} <- normalize(root),
         :ok <- validate(relative, os),
         :relative <- NativePath.type(relative),
         segments <- NativePath.split(relative),
         :ok <- validate_segments(segments, os),
         {:ok, safe} <- collapse_segments(segments, :reject) do
      {:ok, NativePath.join([root | safe])}
    else
      type when type in [:absolute, :volumerelative] -> {:error, :outside_root}
      {:error, reason} -> {:error, reason}
    end
  end

  defp absolute_base(nil, os) do
    with {:ok, cwd} <- File.cwd(),
         :ok <- validate(cwd, os) do
      normalize_absolute(cwd, os)
    end
  end

  defp absolute_base(base, os) do
    with :ok <- validate(base, os),
         :absolute <- NativePath.type(base) do
      normalize_absolute(base, os)
    else
      _ -> {:error, :invalid_path}
    end
  end

  defp normalize_absolute(path, os) do
    with {:ok, root, segments} <- split_root(NativePath.split(path), os),
         :ok <- validate_segments(segments, os),
         {:ok, normalized} <- collapse_segments(segments, :clamp) do
      {:ok, NativePath.join([root | normalized])}
    end
  end

  defp split_root(["//", server, share | rest], :windows) do
    with true <- server not in [".", ".."] and share not in [".", ".."],
         :ok <- validate_segments([server, share], :windows) do
      {:ok, "//" <> server <> "/" <> share, rest}
    else
      _ -> {:error, :invalid_path}
    end
  end

  defp split_root(["/" | rest], os) when os != :windows, do: {:ok, "/", rest}

  defp split_root([<<drive, ?:, ?/>> = root | rest], :windows) when drive in ?a..?z,
    do: {:ok, root, rest}

  defp split_root(_parts, _os), do: {:error, :invalid_path}

  defp validate(path, os) when is_binary(path) and byte_size(path) > 0 do
    if String.valid?(path) and not String.contains?(path, <<0>>) and valid_prefix?(path, os),
      do: :ok,
      else: {:error, :invalid_path}
  end

  defp validate(_path, _os), do: {:error, :invalid_path}

  defp valid_prefix?(<<first, second, rest::binary>>, :windows)
       when first in @windows_separators and second in @windows_separators do
    case rest do
      <<server, _::binary>> -> first == second and server not in @windows_separators
      "" -> false
    end
  end

  defp valid_prefix?(_path, _os), do: true

  defp validate_segments(segments, :windows) do
    if Enum.all?(segments, &windows_segment?/1), do: :ok, else: {:error, :invalid_path}
  end

  defp validate_segments(_segments, _os), do: :ok

  defp windows_segment?(segment) when segment in [".", ".."], do: true

  defp windows_segment?(segment) do
    not String.ends_with?(segment, [".", " "]) and
      not Regex.match?(@windows_invalid, segment) and
      not Regex.match?(@windows_device, segment)
  end

  defp collapse_segments(segments, boundary) do
    reversed =
      Enum.reduce_while(segments, [], fn
        ".", parent -> {:cont, parent}
        "..", [_ | parent] -> {:cont, parent}
        "..", [] when boundary == :reject -> {:halt, {:error, :outside_root}}
        "..", [] -> {:cont, []}
        segment, parent -> {:cont, [segment | parent]}
      end)

    case reversed do
      {:error, reason} -> {:error, reason}
      segments -> {:ok, Enum.reverse(segments)}
    end
  end

  defp comparison_parts(left, right, opts) do
    with {:ok, sensitive?} <- case_sensitive(opts),
         {:ok, left} <- normalize(left),
         {:ok, right} <- normalize(right) do
      {:ok, comparison_key(left, sensitive?), comparison_key(right, sensitive?)}
    end
  end

  @doc """
  Returns a canonical lookup key for `path` matching the host OS path-equality
  rules (case-folding on Windows; NFD -> casefold -> NFC + normalize on macOS).
  """
  @spec case_key(String.t(), Platform.os_family()) :: {:ok, String.t()} | {:error, term()}
  def case_key(path, os \\ Platform.os_family()) when is_binary(path) do
    case os do
      :windows ->
        {:ok, :string.casefold(path) |> IO.iodata_to_binary()}

      :macos ->
        path
        |> String.normalize(:nfd)
        |> :string.casefold()
        |> IO.iodata_to_binary()
        |> String.normalize(:nfc)
        |> normalize()

      _other ->
        {:ok, path}
    end
  end

  defp case_sensitive(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, opts} <-
           Keyword.validate(opts, case_sensitive: Platform.case_sensitive_paths?()),
         value when is_boolean(value) <- Keyword.fetch!(opts, :case_sensitive) do
      {:ok, value}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp comparison_key(path, sensitive?) do
    os = Platform.os_family()

    case NativePath.split(path) do
      ["//", server, share | rest] when os == :windows ->
        [
          "//",
          :string.casefold(server),
          :string.casefold(share) | Enum.map(rest, &comparison_segment(&1, os, sensitive?))
        ]

      parts ->
        Enum.map(parts, &comparison_segment(&1, os, sensitive?))
    end
  end

  defp comparison_segment(segment, :macos, false) do
    segment
    |> String.normalize(:nfd)
    |> :string.casefold()
    |> String.normalize(:nfc)
  end

  defp comparison_segment(segment, :macos, true), do: String.normalize(segment, :nfc)
  defp comparison_segment(segment, _os, false), do: :string.casefold(segment)
  defp comparison_segment(segment, _os, true), do: segment
end
