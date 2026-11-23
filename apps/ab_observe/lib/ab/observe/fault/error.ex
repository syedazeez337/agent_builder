defmodule AB.Observe.Fault.Error do
  @moduledoc "Raised by an injection point with the `:raise` action."

  defexception [:point]

  @type t :: %__MODULE__{point: AB.Observe.Fault.point_name()}

  @impl Exception
  def message(%__MODULE__{point: point}), do: "injected fault at #{inspect(point)}"
end
