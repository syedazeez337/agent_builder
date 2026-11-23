defmodule AB.Observe.LabelTest do
  use ExUnit.Case, async: true

  alias AB.Observe.Label

  test "labels the calling process and reads labels of others" do
    task =
      Task.async(fn ->
        Label.set(:agent, "agent-7")
        Label.get(self())
      end)

    assert Task.await(task) == {:ab, :agent, "agent-7"}
    unlabeled = start_supervised!({Agent, fn -> nil end})
    assert Label.get(unlabeled) == :undefined
  end

  test "accepts the documented id kinds" do
    ref = make_ref()
    assert Label.build(:run, nil) == {:ab, :run, nil}
    assert Label.build(:run, 3) == {:ab, :run, 3}
    assert Label.build(:run, :main) == {:ab, :run, :main}
    assert Label.build(:run, ref) == {:ab, :run, ref}
  end

  test "rejects bad components and ids" do
    for {component, id} <- [
          {"agent", nil},
          {nil, nil},
          {:agent, String.duplicate("x", 129)},
          {:agent, <<0xFF>>},
          {:agent, {:tuple}},
          {:agent, self()}
        ] do
      assert_raise ArgumentError, fn -> Label.build(component, id) end
    end
  end

  test "the app's own processes are labeled" do
    assert Label.get(Process.whereis(AB.Observe.Fault.Server)) == {:ab, :fault_server, nil}
  end
end
