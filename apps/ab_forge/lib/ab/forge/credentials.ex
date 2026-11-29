defmodule AB.Forge.Credentials do
  @moduledoc """
  Token-source validation and resolution for `ab_forge`.

  Raw token strings, closures, and OS environment variables are never accepted
  in supervisor child specifications or process start arguments so OTP crash
  reports cannot expose secrets and child OS processes started through
  `AB.Process` cannot inherit forge credentials. Callers supply a runtime
  application configuration reference resolved inside process `init/1`:

    * `{:app_env, app, key}` - reads `Application.get_env(app, key)`.
    * `{:app_env, app, key, subkey}` - reads `subkey` from the map or keyword
      list at `Application.get_env(app, key)`.
  """

  alias AB.Forge.Error

  @type token_source ::
          nil
          | {:app_env, atom(), atom()}
          | {:app_env, atom(), atom(), atom() | String.t()}

  @doc """
  Validates a token source specification before it enters a child spec.

  Rejects raw token binaries, closures, and OS environment variable references.
  """
  @spec validate_source(atom(), term()) :: {:ok, token_source()} | {:error, Error.t()}
  def validate_source(_key, nil), do: {:ok, nil}

  def validate_source(_key, {:app_env, app, env_key} = source)
      when is_atom(app) and is_atom(env_key) do
    {:ok, source}
  end

  def validate_source(_key, {:app_env, app, env_key, subkey} = source)
      when is_atom(app) and is_atom(env_key) and (is_atom(subkey) or is_binary(subkey)) do
    {:ok, source}
  end

  def validate_source(key, {:system_env, _var}) do
    {:error, Error.new(:invalid_input, {:system_env_token_source_forbidden, key})}
  end

  def validate_source(key, raw) when is_binary(raw) do
    {:error, Error.new(:invalid_input, {:raw_token_forbidden_in_options, key})}
  end

  def validate_source(key, fun) when is_function(fun) do
    {:error, Error.new(:invalid_input, {:closure_token_source_forbidden, key})}
  end

  def validate_source(key, _other) do
    {:error, Error.new(:invalid_input, {:invalid_token_source, key})}
  end

  @doc """
  Resolves a validated token source into a trimmed, validated token string (or
  `nil` when optional). Never includes the token value in errors.
  """
  @spec resolve_source(atom(), token_source(), keyword()) ::
          {:ok, String.t() | nil} | {:error, Error.t()}
  def resolve_source(key, source, opts \\ []) when is_atom(key) and is_list(opts) do
    required? = Keyword.get(opts, :required, false)

    with {:ok, raw} <- fetch_from_source(source),
         {:ok, token} <- validate_optional_token(key, raw) do
      if required? and is_nil(token) do
        {:error, Error.new(:missing_credentials, {:missing_token, key})}
      else
        {:ok, token}
      end
    end
  end

  @doc """
  Validates a runtime token string (or `nil`). Never includes the token value
  in the returned error.
  """
  @spec validate_optional_token(atom(), term()) :: {:ok, String.t() | nil} | {:error, Error.t()}
  def validate_optional_token(_key, nil), do: {:ok, nil}

  def validate_optional_token(key, token) when is_binary(token) do
    trimmed = String.trim(token)

    cond do
      trimmed == "" ->
        {:error, Error.new(:invalid_input, {:invalid_token, key, :empty})}

      not String.valid?(trimmed) or String.contains?(trimmed, ["\r", "\n", <<0>>]) ->
        {:error, Error.new(:invalid_input, {:invalid_token, key, :invalid_characters})}

      true ->
        {:ok, trimmed}
    end
  end

  def validate_optional_token(key, _other) do
    {:error, Error.new(:invalid_input, {:invalid_token, key, :expected_binary})}
  end

  defp fetch_from_source(nil), do: {:ok, nil}

  defp fetch_from_source({:app_env, app, env_key}) do
    {:ok, Application.get_env(app, env_key)}
  end

  defp fetch_from_source({:app_env, app, env_key, subkey}) do
    value =
      case Application.get_env(app, env_key) do
        list when is_list(list) ->
          if Keyword.keyword?(list), do: Keyword.get(list, subkey), else: nil

        map when is_map(map) ->
          Map.get(map, subkey)

        _other ->
          nil
      end

    {:ok, value}
  end
end
