defmodule AB.HTTP.StateKeeper do
  @moduledoc false
  # Pure ETS helper operating on the Supervisor-owned recovery tables
  # (:ab_http_managed_servers, :ab_http_managed_runtime, :ab_http_managed_sessions).

  @servers_table :ab_http_managed_servers
  @runtime_table :ab_http_managed_runtime
  @sessions_table :ab_http_managed_sessions

  @spec runtime_table() :: atom()
  def runtime_table, do: @runtime_table

  @spec sessions_table() :: atom()
  def sessions_table, do: @sessions_table

  @spec register_server(term(), keyword()) :: :ok | {:error, :already_registered}
  def register_server(id, scrubbed_opts) when is_list(scrubbed_opts) do
    if :ets.insert_new(@servers_table, {id, scrubbed_opts}) do
      :ok
    else
      {:error, :already_registered}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  @spec get_server(term()) :: {:ok, keyword()} | :error
  def get_server(id) do
    case :ets.lookup(@servers_table, id) do
      [{^id, opts}] -> {:ok, opts}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @spec unregister_server(term()) :: :ok
  def unregister_server(id) do
    namespace = {:server, id}
    _ = :ets.delete(@servers_table, id)
    _ = :ets.delete(@runtime_table, {namespace, :ports})
    _ = :ets.delete(@runtime_table, {namespace, :listeners})

    # Match the namespace via {:const, namespace} so server IDs like :_ or :"$1"
    # are never interpreted as ETS wildcards or match variables.
    match_spec = [{{{:"$1", :_}, :_}, [{:"=:=", :"$1", {:const, namespace}}], [true]}]
    _ = :ets.select_delete(@sessions_table, match_spec)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec list_servers() :: [{term(), keyword()}]
  def list_servers do
    :ets.tab2list(@servers_table)
  rescue
    ArgumentError -> []
  end

  @spec registered?(term()) :: boolean()
  def registered?(id) do
    :ets.member(@servers_table, id)
  rescue
    ArgumentError -> false
  end
end
