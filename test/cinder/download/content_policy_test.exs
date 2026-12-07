defmodule Cinder.Download.ContentPolicyTest do
  # async: false — the disabled-path test flips the module's global Application env, which every
  # in-flight poller tick reads.
  use ExUnit.Case, async: false

  alias Cinder.Download.ContentPolicy

  describe "vet/3 and vet_completed/4" do
    defmodule BrokenClient do
      @moduledoc false
      def files(_id), do: {:error, :econnrefused}
    end

    test "a client failure is :ok — a check that could not run must not kill a download" do
      assert :ok = ContentPolicy.vet(BrokenClient, "id", :video)
    end
  end
end
