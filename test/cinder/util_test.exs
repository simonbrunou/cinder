defmodule Cinder.UtilTest do
  use ExUnit.Case, async: true

  alias Cinder.Util

  describe "blank_to_nil/1" do
    test "passes non-string values through unchanged" do
      assert Util.blank_to_nil(true) == true
      assert Util.blank_to_nil(42) == 42
    end
  end

  describe "trim_to_nil/1" do
    test "trims a string and nilifies a blank result" do
      assert Util.trim_to_nil("  hello  ") == "hello"
      assert Util.trim_to_nil("") == nil
      assert Util.trim_to_nil("   ") == nil
    end
  end

  describe "tap_ok/2" do
    test "runs the fun on an ok value and returns the result unchanged" do
      parent = self()
      assert Util.tap_ok({:ok, 1}, &send(parent, {:tapped, &1})) == {:ok, 1}
      assert_received {:tapped, 1}
    end
  end
end
