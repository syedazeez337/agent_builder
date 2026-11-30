# AB.Process owns this helper and its descendants. The envelope supplies the
# working directory and the argument vector without constructing a shell command.
[encoded] = System.argv()
{:ok, json} = Base.url_decode64(encoded, padding: false)
[dir, program | args] = JSON.decode!(json)

case program do
  "mix" ->
    File.cd!(dir)
    System.argv(args)
    Mix.start()
    Mix.CLI.main()

  _ ->
    case System.find_executable(program) do
      nil ->
        System.halt(127)

      executable ->
        {_, status} =
          System.cmd(executable, args,
            cd: dir,
            into: IO.binstream(:stdio, :line),
            stderr_to_stdout: true
          )

        System.halt(status)
    end
end
