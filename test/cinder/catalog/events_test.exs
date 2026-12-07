defmodule Cinder.Catalog.EventsTest do
  use Cinder.DataCase, async: true

  alias Cinder.Catalog.Events

  describe "the movies topic" do
    setup do
      :ok = Events.subscribe_movies()
    end

    test "never carries a series announcement" do
      assert :ok = Events.series_updated(7)
      assert :ok = Events.movie_deleted(42)

      assert_receive {:movie_deleted, 42}
      refute_received {:series_updated, 7}
    end
  end

  describe "the series topic" do
    setup do
      :ok = Events.subscribe_series()
    end

    test "a series with no id announces nothing" do
      assert :ok = Events.series_updated(nil)
      assert :ok = Events.series_updated(9)

      assert_receive {:series_updated, 9}
      refute_received {:series_updated, nil}
    end
  end
end
