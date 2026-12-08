defmodule AB.Index.Component do
  @moduledoc """
  Represents an indexed code component (module, function, macro, struct,
  behaviour, callback, protocol, GenServer, supervisor, LiveView, route, or schema).
  """

  @type kind ::
          :module
          | :function
          | :macro
          | :struct
          | :behaviour
          | :callback
          | :protocol
          | :gen_server
          | :supervisor
          | :live_view
          | :route
          | :schema

  @type language :: :elixir | :erlang | :other

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          module: String.t(),
          arity: non_neg_integer() | nil,
          kind: kind(),
          callable?: boolean(),
          visibility: :public | :private,
          language: language(),
          path: String.t(),
          app: String.t() | nil,
          start_line: pos_integer(),
          end_line: pos_integer(),
          signature: String.t(),
          doc: String.t() | nil,
          spec: String.t() | nil,
          source_text: String.t(),
          behaviours: [String.t()],
          uses: [String.t()],
          source: :ast | :epp | :beam | {:lsp, String.t()},
          metadata: map()
        }

  @enforce_keys [:id, :name, :module, :kind, :language, :path, :start_line, :end_line]
  defstruct [
    :id,
    :name,
    :module,
    :arity,
    :kind,
    :language,
    :path,
    :app,
    :start_line,
    :end_line,
    callable?: false,
    visibility: :public,
    signature: "",
    doc: nil,
    spec: nil,
    source_text: "",
    behaviours: [],
    uses: [],
    source: :ast,
    metadata: %{}
  ]

  @doc "Formats a canonical callable symbol ID for Elixir (`Module.name/arity`) or Erlang (`module:name/arity`)."
  @spec callable_id(language(), String.t(), String.t(), non_neg_integer()) :: String.t()
  def callable_id(:elixir, module, name, arity)
      when is_binary(module) and is_binary(name) and is_integer(arity) and arity >= 0 do
    "#{module}.#{name}/#{arity}"
  end

  def callable_id(:erlang, module, name, arity)
      when is_binary(module) and is_binary(name) and is_integer(arity) and arity >= 0 do
    "#{module}:#{name}/#{arity}"
  end

  def callable_id(:other, module, name, arity)
      when is_binary(module) and is_binary(name) and is_integer(arity) and arity >= 0 do
    "#{module}.#{name}/#{arity}"
  end

  @doc "Derives the umbrella app name from a normalized forward-slash relative path, if under `apps/<app>/`."
  @spec app_from_path(String.t()) :: String.t() | nil
  def app_from_path(rel_path) when is_binary(rel_path) do
    case String.split(rel_path, "/") do
      ["apps", app | _rest] when app != "" -> app
      _ -> nil
    end
  end
end
