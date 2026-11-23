defmodule AB.Observe.Label do
  @moduledoc """
  Process label conventions.

  Every long-lived process calls `set/2` in its `init/1` (or first thing in
  its loop) so `:observer`, LiveDashboard and crash reports name it. A label
  is the tuple `{:ab, component, id}`:

  * `component` - a compile-time atom naming the kind of process, such as
    `:fault_server` or `:agent`. Never build it from external input.
  * `id` - the instance: `nil` for singletons, or a short string, an
    integer, an atom or a reference.

  Labels are small and bounded so they never bloat crash reports.
  """

  @max_id_bytes 128

  @type id :: nil | String.t() | integer() | atom() | reference()
  @type t :: {:ab, atom(), id()}

  @doc """
  Labels the calling process as `{:ab, component, id}`.

  Raises `ArgumentError` for a non-atom component or an id that is not a
  short string, integer, atom or reference.
  """
  @spec set(atom(), id()) :: :ok
  def set(component, id \\ nil) do
    label = build(component, id)
    Process.set_label(label)
  end

  @doc """
  Builds a label without setting it, raising `ArgumentError` when invalid.
  """
  @spec build(atom(), id()) :: t()
  def build(component, id) when is_atom(component) and not is_nil(component) do
    if valid_id?(id) do
      {:ab, component, id}
    else
      raise ArgumentError, "invalid process label id: #{inspect(id, limit: 5)}"
    end
  end

  def build(component, _id) do
    raise ArgumentError, "process label component must be an atom, got: #{inspect(component)}"
  end

  @doc """
  Returns the label of `pid`, or `:undefined` when it has none or is dead.
  """
  @spec get(pid()) :: term()
  def get(pid) when is_pid(pid), do: :proc_lib.get_label(pid)

  defp valid_id?(id) when is_binary(id), do: byte_size(id) <= @max_id_bytes and String.valid?(id)
  defp valid_id?(id), do: is_integer(id) or is_atom(id) or is_reference(id)
end
