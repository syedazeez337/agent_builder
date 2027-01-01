defmodule AB.Tools.ShellHygiene do
  @moduledoc """
  Canonical non-interactive environment defaults for all tool execution
  backends (`AB.Tools.Native.Shell`, `AB.Tools.UnixSession`,
  `AB.Tools.PwshSession`, and `AB.Tools.Elish`).

  Prevents interactive prompts (`tzdata`, `debconf`, `git`, `pip`, `npm`,
  pagers) from blocking commands indefinitely waiting on stdin (#172).
  """

  @default_env [
    {"CI", "true"},
    {"NO_COLOR", "1"},
    {"TERM", "dumb"},
    {"DEBIAN_FRONTEND", "noninteractive"},
    {"TZ", "UTC"},
    {"GIT_TERMINAL_PROMPT", "0"},
    {"GIT_PAGER", "cat"},
    {"PAGER", "cat"},
    {"MANPAGER", "cat"},
    {"PIP_NO_INPUT", "1"},
    {"NPM_CONFIG_YES", "true"},
    {"APT_LISTCHANGES_FRONTEND", "none"},
    {"NEEDRESTART_MODE", "a"},
    {"PYTHONUNBUFFERED", "1"},
    {"PYTHONUTF8", "1"},
    {"PYTHONIOENCODING", "utf-8"}
  ]

  @doc "Returns the canonical list of non-interactive `{key, value}` env tuples."
  @spec default_env() :: [{String.t(), String.t()}]
  def default_env, do: @default_env

  @doc "Returns the canonical non-interactive environment as a `%{key => value}` map."
  @spec default_env_map() :: %{String.t() => String.t()}
  def default_env_map, do: Map.new(@default_env)
end
