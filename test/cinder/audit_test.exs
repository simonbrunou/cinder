defmodule Cinder.AuditTest do
  use Cinder.DataCase, async: true

  import Cinder.AccountsFixtures
  import ExUnit.CaptureLog

  alias Cinder.Audit
  alias Cinder.Audit.AdminAudit
  alias Cinder.Catalog

  test "the moduledoc covers actions that change access or credentials, not only destructive ones" do
    {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} = Code.fetch_docs(Audit)
    moduledoc = String.replace(moduledoc, ~r/\s+/, " ")

    refute moduledoc =~ "records one destructive admin action"
    assert moduledoc =~ "changes access or credentials"
  end

  describe "log/4" do
    test "rolls back with the caller's transaction (no orphan audit row)" do
      admin = admin_fixture()

      result =
        Repo.transaction(fn ->
          {:ok, _} = Audit.log(admin, :delete_movie, {"Movie", 1}, %{})
          Repo.rollback(:boom)
        end)

      assert result == {:error, :boom}
      assert Repo.aggregate(AdminAudit, :count) == 0
    end
  end

  describe "log_or_rollback/4" do
    test "returns the audit entry on success" do
      admin = admin_fixture()
      {:ok, movie} = Catalog.add_movie(%{tmdb_id: 2, title: "N"})

      assert {:ok, %AdminAudit{} = row} =
               Repo.transaction(fn ->
                 Audit.log_or_rollback(admin, :delete_movie, movie, %{title: "N"})
               end)

      assert row.action == "delete_movie"
      assert row.entity_type == "Movie"
      assert row.entity_id == movie.id
      assert Repo.aggregate(AdminAudit, :count) == 1
    end

    test "rolls back the enclosing transaction when the audit write fails" do
      admin = admin_fixture()

      # A blank action fails validate_required([:action]) → log/4 returns {:error, _},
      # so log_or_rollback/4 rolls the enclosing transaction back with the changeset.
      result =
        Repo.transaction(fn ->
          Audit.log_or_rollback(admin, "", admin, %{})
        end)

      assert {:error, %Ecto.Changeset{}} = result
      assert Repo.aggregate(AdminAudit, :count) == 0
    end
  end

  describe "log_or_warn/4" do
    test "logs a refused audit row and still returns :ok" do
      admin = admin_fixture()

      log =
        capture_log(fn ->
          assert :ok = Audit.log_or_warn(admin, "", {"Movie", 4}, %{title: "P"})
        end)

      assert log =~ "audit row failed for Movie 4"
      assert log =~ ~s(title: "P")
      assert Repo.aggregate(AdminAudit, :count) == 0
    end
  end
end
