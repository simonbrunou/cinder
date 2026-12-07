defmodule Cinder.Acquisition.IndexerSourcePriorityTest do
  # The interactive mark of `Cinder.Acquisition.IndexerSource.interactive/1` (#1655), which a
  # manual search sets so the built-in source queues its requests ahead of background ones.
  use Cinder.DataCase, async: false

  import Mox

  alias Cinder.Acquisition.IndexerSource

  @moduletag :capture_log

  setup :set_mox_global
  setup :verify_on_exit!

  describe "interactive/1" do
    test "a nested call leaves the outer mark in place" do
      IndexerSource.interactive(fn ->
        IndexerSource.interactive(fn -> :ok end)
        assert IndexerSource.priority() == :interactive
      end)
    end
  end
end
