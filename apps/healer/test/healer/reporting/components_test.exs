defmodule Healer.Reporting.ComponentsTest do
  use ExUnit.Case, async: true

  alias Healer.Reporting.Mapper

  test "reads name=version pairs, and ignores anything malformed" do
    assert Mapper.components("golang=1.22, postgres=17") == %{"golang" => "1.22", "postgres" => "17"}
    assert Mapper.components("golang=1.22,broken,=3,x=") == %{"golang" => "1.22"}
  end

  test "nothing set gives no components" do
    assert Mapper.components(nil) == %{}
    assert Mapper.components("") == %{}
  end
end
