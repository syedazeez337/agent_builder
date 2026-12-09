defmodule AB.Tools.Policy do
  @moduledoc """
  Per-actor tool permissions and role-scoped non-privileged credentials.

  Every actor has a role (`AB.Tools.Policy.Role`) that declares:

    * `allowed_tools` - `:all` or a `MapSet` of allowed tool names.
    * `allowed_effects` - a `MapSet` of allowed effect classes
      (`:read`, `:write`, `:shell`, `:network`).
    * `path_scopes` - normalized absolute directory roots that file tools are
      restricted to.
    * `allowed_credentials` - a `MapSet` of non-privileged credential kinds
      (`:model_api`, `:forge_read`, `:mcp_auth`) the role may carry.

  Privileged forge credentials (`:forge_write`, `:forge_merge`) are never
  permitted in tool roles or tool contexts. Privileged forge operations are
  performed by the dispatcher outside tool dispatch (rungs 12 and 13).

  For filesystem tools that declare `path_fields/0`, `authorize_input/4`
  requires every declared path field to be present and non-empty, resolves
  relative paths against an explicit `worktree` (never the process CWD), checks
  containment against `path_scopes`, and returns an updated input map with
  resolved absolute paths so the tool never resolves raw or relative paths.
  """

  alias AB.Platform.Path, as: ABPath
  alias AB.Tools.Tool
  alias AB.Tools.Tool.Entry

  @credential_kinds [:model_api, :forge_read, :mcp_auth]
  @privileged_credentials [:forge_write, :forge_merge]

  @typedoc "Non-privileged credential kinds permitted in tool contexts."
  @type credential_kind :: :model_api | :forge_read | :mcp_auth

  @typedoc "Built-in or custom role name."
  @type role_name :: :worker | :reviewer | :explorer | atom()

  @typedoc "Reason a tool call was refused by policy."
  @type denial_reason ::
          {:invalid_actor, term()}
          | :privileged_credentials_forbidden
          | {:effect_class, Tool.effect_class()}
          | {:tool, String.t()}
          | {:missing_path, String.t()}
          | {:path_outside_scope, String.t()}
          | {:invalid_path, String.t()}

  defmodule Role do
    @moduledoc "Permission and credential scope granted to an actor role."

    alias AB.Tools.Policy
    alias AB.Tools.Tool

    @enforce_keys [:name, :allowed_tools, :allowed_effects, :path_scopes, :allowed_credentials]
    defstruct [:name, :allowed_tools, :allowed_effects, :path_scopes, :allowed_credentials]

    @type t :: %__MODULE__{
            name: Policy.role_name(),
            allowed_tools: :all | MapSet.t(String.t()),
            allowed_effects: MapSet.t(Tool.effect_class()),
            path_scopes: [String.t()],
            allowed_credentials: MapSet.t(Policy.credential_kind())
          }
  end

  defmodule Actor do
    @moduledoc "Identity and role of the caller invoking a tool."

    alias AB.Tools.Policy.Role

    @enforce_keys [:id, :role]
    defstruct [:id, :role]

    @type t :: %__MODULE__{
            id: String.t(),
            role: Role.t()
          }
  end

  @doc "Returns the non-privileged credential kinds permitted in tool contexts."
  @spec credential_kinds() :: [credential_kind()]
  def credential_kinds, do: @credential_kinds

  @doc "Returns the privileged credential kinds forbidden in tool contexts."
  @spec privileged_credentials() :: [:forge_write | :forge_merge]
  def privileged_credentials, do: @privileged_credentials

  @doc "Returns `true` if `credentials` contains any privileged credential key."
  @spec contains_privileged_credentials?(term()) :: boolean()
  def contains_privileged_credentials?(credentials) when is_map(credentials) do
    Enum.any?(@privileged_credentials, &Map.has_key?(credentials, &1))
  end

  def contains_privileged_credentials?(_other), do: false

  @doc """
  Builds a validated non-privileged `AB.Tools.Policy.Role`.

  Rejects unknown effect classes, unknown credential kinds, invalid path scopes,
  and any attempt to include `:forge_write` or `:forge_merge` credentials.
  """
  @spec new_role(keyword()) :: {:ok, Role.t()} | {:error, term()}
  def new_role(opts) when is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, {:invalid_role, :expected_keyword_list}}
    else
      name = Keyword.get(opts, :name)
      allowed_tools = Keyword.get(opts, :allowed_tools, [])
      allowed_effects = Keyword.get(opts, :allowed_effects, [])
      path_scopes = Keyword.get(opts, :path_scopes, [])
      allowed_credentials = Keyword.get(opts, :allowed_credentials, [])

      with :ok <- validate_role_name(name),
           {:ok, tools} <- normalize_tools(allowed_tools),
           {:ok, effects} <- normalize_effects(allowed_effects),
           {:ok, scopes} <- normalize_path_scopes(path_scopes),
           {:ok, creds} <- normalize_credentials(allowed_credentials) do
        {:ok,
         %Role{
           name: name,
           allowed_tools: tools,
           allowed_effects: effects,
           path_scopes: scopes,
           allowed_credentials: creds
         }}
      end
    end
  end

  def new_role(_other), do: {:error, {:invalid_role, :expected_keyword_list}}

  @doc """
  Constructs a non-privileged built-in role preset (`:worker`, `:reviewer`, or
  `:explorer`) with optional overrides for `:allowed_tools`, `:allowed_effects`,
  and `:path_scopes`.

  The default `:worker` preset allows `[:read, :write]` only; `:shell` must be
  opted into explicitly.
  """
  @spec role(role_name(), keyword()) :: {:ok, Role.t()} | {:error, term()}
  def role(name, opts \\ []) when is_atom(name) and is_list(opts) do
    if not Keyword.keyword?(opts) do
      {:error, {:invalid_role, :expected_keyword_list}}
    else
      case preset_defaults(name) do
        {:ok, defaults} ->
          merged = defaults |> Keyword.merge(opts) |> Keyword.put(:name, name)
          new_role(merged)

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc "Builds a validated `AB.Tools.Policy.Actor`."
  @spec new_actor(String.t(), Role.t()) :: {:ok, Actor.t()} | {:error, term()}
  def new_actor(id, %Role{} = role) when is_binary(id) and byte_size(id) > 0 do
    if String.valid?(id) do
      {:ok, %Actor{id: id, role: role}}
    else
      {:error, {:invalid_actor, :invalid_id}}
    end
  end

  def new_actor(_id, _role), do: {:error, {:invalid_actor, :expected_id_and_role}}

  @doc """
  Filters `available_credentials` to non-privileged credential kinds granted by
  `role`. Always excludes `:forge_write` and `:forge_merge`.
  """
  @spec scope_credentials(Role.t(), %{optional(credential_kind()) => String.t()}) :: %{
          optional(credential_kind()) => String.t()
        }
  def scope_credentials(%Role{allowed_credentials: allowed}, credentials)
      when is_map(credentials) do
    Map.new(
      for {kind, value} <- credentials,
          kind in @credential_kinds,
          MapSet.member?(allowed, kind),
          is_binary(value) do
        {kind, value}
      end
    )
  end

  def scope_credentials(_role, _credentials), do: %{}

  @doc """
  Returns `true` if `actor` is allowed to see and invoke `entry` (based on
  effect class and tool name, independent of per-call path arguments).
  """
  @spec tool_allowed?(Actor.t(), Entry.t()) :: boolean()
  def tool_allowed?(%Actor{role: %Role{} = role}, %Entry{} = entry) do
    MapSet.member?(role.allowed_effects, entry.effect_class) and
      name_allowed?(role.allowed_tools, entry.name)
  end

  def tool_allowed?(_actor, _entry), do: false

  @doc """
  Checks whether `actor` is permitted to invoke `entry` with `input` under an
  optional `worktree` base path.

  Returns `:ok` or `{:error, {:forbidden, reason}}` before any tool runs.
  """
  @spec authorize(Actor.t(), Entry.t(), map(), String.t() | nil) ::
          :ok | {:error, {:forbidden, denial_reason()}}
  def authorize(actor, entry, input, worktree \\ nil) do
    case authorize_input(actor, entry, input, worktree) do
      {:ok, _resolved_input} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Checks authorization and resolves every declared `path_fields/0` entry in
  `input` to an explicit normalized absolute path inside `role.path_scopes`.

  Returns `{:ok, resolved_input}` or `{:error, {:forbidden, reason}}`.
  """
  @spec authorize_input(Actor.t(), Entry.t(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, {:forbidden, denial_reason()}}
  def authorize_input(actor, entry, input, worktree \\ nil)

  def authorize_input(%Actor{role: %Role{} = role}, %Entry{} = entry, input, worktree)
      when is_map(input) do
    with :ok <- check_effect_class(role, entry.effect_class),
         :ok <- check_tool_name(role, entry.name) do
      resolve_and_check_paths(role, entry.path_fields, input, worktree)
    end
  end

  def authorize_input(actor, _entry, _input, _worktree) do
    {:error, {:forbidden, {:invalid_actor, actor}}}
  end

  defp preset_defaults(:worker) do
    {:ok,
     [
       allowed_tools: :all,
       allowed_effects: [:read, :write],
       path_scopes: [],
       allowed_credentials: [:model_api, :forge_read]
     ]}
  end

  defp preset_defaults(:reviewer) do
    {:ok,
     [
       allowed_tools: :all,
       allowed_effects: [:read],
       path_scopes: [],
       allowed_credentials: [:model_api, :forge_read]
     ]}
  end

  defp preset_defaults(:explorer) do
    {:ok,
     [
       allowed_tools: :all,
       allowed_effects: [:read],
       path_scopes: [],
       allowed_credentials: []
     ]}
  end

  defp preset_defaults(other), do: {:error, {:unknown_role, other}}

  defp validate_role_name(name) when is_atom(name) and not is_nil(name), do: :ok
  defp validate_role_name(other), do: {:error, {:invalid_role, {:invalid_name, other}}}

  defp normalize_tools(:all), do: {:ok, :all}

  defp normalize_tools(tools) when is_list(tools) or is_struct(tools, MapSet) do
    list = Enum.to_list(tools)

    if Enum.all?(list, &(is_binary(&1) and byte_size(&1) > 0)) do
      {:ok, MapSet.new(list)}
    else
      {:error, {:invalid_role, :invalid_allowed_tools}}
    end
  end

  defp normalize_tools(_other), do: {:error, {:invalid_role, :invalid_allowed_tools}}

  defp normalize_effects(effects) when is_list(effects) or is_struct(effects, MapSet) do
    list = Enum.to_list(effects)

    if Enum.all?(list, &Tool.valid_effect_class?/1) do
      {:ok, MapSet.new(list)}
    else
      {:error, {:invalid_role, :invalid_allowed_effects}}
    end
  end

  defp normalize_effects(_other), do: {:error, {:invalid_role, :invalid_allowed_effects}}

  defp normalize_path_scopes(scopes) when is_list(scopes) do
    Enum.reduce_while(scopes, {:ok, []}, fn scope, {:ok, acc} ->
      if is_binary(scope) and Path.type(scope) == :absolute do
        case ABPath.normalize(scope) do
          {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
          {:error, reason} -> {:halt, {:error, {:invalid_role, {:invalid_path_scope, reason}}}}
        end
      else
        {:halt, {:error, {:invalid_role, {:invalid_path_scope, :not_absolute}}}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_path_scopes(_other), do: {:error, {:invalid_role, :invalid_path_scopes}}

  defp normalize_credentials(creds) when is_list(creds) or is_struct(creds, MapSet) do
    list = Enum.to_list(creds)

    cond do
      Enum.any?(list, &(&1 in @privileged_credentials)) ->
        {:error, {:invalid_role, :privileged_credentials_forbidden}}

      not Enum.all?(list, &(&1 in @credential_kinds)) ->
        {:error, {:invalid_role, :invalid_credentials}}

      true ->
        {:ok, MapSet.new(list)}
    end
  end

  defp normalize_credentials(_other), do: {:error, {:invalid_role, :invalid_credentials}}

  defp check_effect_class(%Role{allowed_effects: allowed}, effect_class) do
    if MapSet.member?(allowed, effect_class) do
      :ok
    else
      {:error, {:forbidden, {:effect_class, effect_class}}}
    end
  end

  defp check_tool_name(%Role{allowed_tools: allowed}, name) do
    if name_allowed?(allowed, name) do
      :ok
    else
      {:error, {:forbidden, {:tool, name}}}
    end
  end

  defp name_allowed?(:all, _name), do: true
  defp name_allowed?(%MapSet{} = allowed, name), do: MapSet.member?(allowed, name)

  defp resolve_and_check_paths(_role, [], input, _worktree), do: {:ok, input}

  defp resolve_and_check_paths(%Role{path_scopes: scopes}, path_fields, input, worktree) do
    Enum.reduce_while(path_fields, {:ok, input}, fn field, {:ok, acc_input} ->
      case Map.fetch(acc_input, field) do
        missing when missing in [:error, {:ok, nil}, {:ok, ""}] ->
          cond do
            field == "cwd" and is_binary(worktree) and worktree != "" ->
              case resolve_single_path(scopes, field, worktree, worktree) do
                {:ok, resolved} -> {:cont, {:ok, Map.put(acc_input, field, resolved)}}
                {:error, _reason} = error -> {:halt, error}
              end

            field == "path" and is_list(acc_input["edits"]) and acc_input["edits"] != [] ->
              case resolve_edits_paths(scopes, acc_input["edits"], worktree) do
                {:ok, resolved_edits} ->
                  {:cont, {:ok, Map.put(acc_input, "edits", resolved_edits)}}

                {:error, _reason} = error ->
                  {:halt, error}
              end

            true ->
              {:halt, {:error, {:forbidden, {:missing_path, field}}}}
          end

        {:ok, path} when is_binary(path) ->
          with {:ok, resolved} <- resolve_single_path(scopes, field, path, worktree),
               {:ok, acc_with_edits} <-
                 maybe_resolve_optional_edits_paths(scopes, field, acc_input, worktree) do
            {:cont, {:ok, Map.put(acc_with_edits, field, resolved)}}
          else
            {:error, _reason} = error -> {:halt, error}
          end

        {:ok, _other} ->
          {:halt, {:error, {:forbidden, {:invalid_path, field}}}}
      end
    end)
  end

  defp resolve_edits_paths(scopes, edits, worktree) do
    Enum.reduce_while(edits, {:ok, []}, fn
      %{"path" => p} = item, {:ok, acc} when is_binary(p) and p != "" ->
        case resolve_single_path(scopes, "path", p, worktree) do
          {:ok, resolved} -> {:cont, {:ok, [Map.put(item, "path", resolved) | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      _other, _acc ->
        {:halt, {:error, {:forbidden, {:missing_path, "path"}}}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp maybe_resolve_optional_edits_paths(scopes, "path", %{"edits" => edits} = input, worktree)
       when is_list(edits) do
    Enum.reduce_while(edits, {:ok, []}, fn
      %{"path" => p} = item, {:ok, acc} when is_binary(p) and p != "" ->
        case resolve_single_path(scopes, "path", p, worktree) do
          {:ok, resolved} -> {:cont, {:ok, [Map.put(item, "path", resolved) | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      item, {:ok, acc} ->
        {:cont, {:ok, [item | acc]}}
    end)
    |> case do
      {:ok, list} -> {:ok, Map.put(input, "edits", Enum.reverse(list))}
      err -> err
    end
  end

  defp maybe_resolve_optional_edits_paths(_scopes, _field, input, _worktree), do: {:ok, input}

  defp resolve_single_path([], field, _path, _worktree) do
    {:error, {:forbidden, {:path_outside_scope, field}}}
  end

  defp resolve_single_path(scopes, field, path, worktree) do
    case resolve_target_path(path, worktree) do
      {:ok, resolved} ->
        if within_any_scope?(scopes, resolved) do
          {:ok, resolved}
        else
          {:error, {:forbidden, {:path_outside_scope, field}}}
        end

      {:error, :outside_root} ->
        {:error, {:forbidden, {:path_outside_scope, field}}}

      {:error, _reason} ->
        {:error, {:forbidden, {:invalid_path, field}}}
    end
  end

  defp resolve_target_path(path, worktree) do
    case Path.type(path) do
      :relative when is_binary(worktree) ->
        ABPath.resolve_within(worktree, path)

      :relative ->
        {:error, :outside_root}

      :absolute ->
        if has_parent_segment?(path) do
          {:error, :outside_root}
        else
          ABPath.normalize(path)
        end

      :volumerelative ->
        {:error, :invalid_path}
    end
  end

  defp within_any_scope?(scopes, resolved) do
    Enum.any?(scopes, fn scope ->
      case ABPath.within?(scope, resolved) do
        {:ok, true} -> true
        _other -> false
      end
    end)
  end

  defp has_parent_segment?(path) do
    path
    |> String.split(["/", "\\"])
    |> Enum.any?(&(&1 == ".."))
  end
end
