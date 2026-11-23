defmodule AB.DataTest do
  use ExUnit.Case, async: true

  test "schema_dialect/0 returns JSON Schema Draft 2020-12" do
    assert AB.Data.schema_dialect() == "https://json-schema.org/draft/2020-12/schema"
  end

  test "ab_data application is started under mix test" do
    assert List.keymember?(Application.started_applications(), :ab_data, 0)
  end
end
