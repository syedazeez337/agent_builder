defmodule AB.Platform.ExecutablePropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag capture_log: true

  alias AB.Platform
  alias AB.Platform.Executable
  alias AB.Platform.Executable.Adapter

  @tag :tmp_dir
  property "native lookup and preparation preserve generated names, argv and stdin", %{
    tmp_dir: root
  } do
    windows? = Platform.os_family() == :windows

    check all(
            directory <- name(),
            program <- name(),
            argv <- list_of(text(), max_length: 8),
            input <- binary(max_length: 256),
            max_runs: 40
          ) do
      location = Path.join(root, directory)
      File.mkdir_p!(location)
      path = Path.join(location, program <> if(windows?, do: ".exe", else: ""))
      File.write!(path, "")
      if not windows?, do: File.chmod!(path, 0o755)
      search_path = if windows?, do: ~s("#{location}"), else: location

      assert {:ok, %Executable{path: ^path, kind: :native} = executable} =
               Executable.resolve(program, path: search_path, pathext: ".EXE")

      assert {:ok, launch} = Executable.prepare(executable, argv, [input])
      expected = if windows?, do: String.replace(path, "/", "\\"), else: path
      assert launch.executable == expected
      assert launch.args == argv
      assert launch.stdin == input
      assert launch.env == []
    end
  end

  @tag :tmp_dir
  property "batch preparation rejects generated shell metacharacters and non-ASCII argv", %{
    tmp_dir: root
  } do
    executable = %Executable{path: Path.join(root, "tool.cmd"), kind: :batch}

    adapter =
      struct(Adapter,
        os_family: fn -> :windows end,
        get_env: fn _ -> flunk("unsafe argv should be rejected before probing for cmd") end
      )

    forbidden =
      member_of([
        "&",
        "|",
        "^",
        "%",
        "!",
        "<",
        ">",
        "(",
        ")",
        "\"",
        ";",
        ",",
        "=",
        " ",
        "\t",
        "\r",
        "\n",
        "é",
        "中"
      ])

    check all(
            before <- safe_arg_fragment(),
            token <- forbidden,
            trailing <- safe_arg_fragment(),
            input <- binary(max_length: 64)
          ) do
      args = ["--stdin", before <> token <> trailing]

      assert {:error, :unsafe_batch_argument} =
               Executable.prepare(executable, args, input, adapter: adapter)
    end
  end

  defp name do
    ["a", "Z", "é", "中", " ", "&", "(", ")", "%", "!", ";", "^", "$"]
    |> member_of()
    |> list_of(min_length: 1, max_length: 8)
    |> map(&("fixture-" <> Enum.join(&1) <> "-name"))
  end

  defp text do
    ["a", "Z", "é", "中", " ", "&", "<", "|", "%", "\"", ";", "\r", "\n"]
    |> member_of()
    |> list_of(max_length: 16)
    |> map(&Enum.join/1)
  end

  defp safe_arg_fragment do
    ["a", "Z", "2", "_", ".", "/", ":", "+", "-"]
    |> member_of()
    |> list_of(max_length: 8)
    |> map(&Enum.join/1)
  end
end
