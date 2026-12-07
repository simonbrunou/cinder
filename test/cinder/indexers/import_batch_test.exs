defmodule Cinder.Indexers.ImportBatchTest do
  # `Cinder.Indexers.import_batch/2`, the Prowlarr import's one write (#1673): its checks inside
  # the transaction and the codes of an insert the database or the checks refuse.
  use Cinder.DataCase, async: true

  import Ecto.Query

  alias Cinder.Audit.AdminAudit
  alias Cinder.Indexers
  alias Cinder.Indexers.ConfiguredIndexer

  defp entry(prowlarr_id, name, extra \\ %{}) do
    %{
      prowlarr_id: prowlarr_id,
      attrs:
        Map.merge(
          %{
            "name" => name,
            "type" => :newznab,
            "base_url" => "https://n#{prowlarr_id}.example",
            "api_path" => "/api"
          },
          extra
        ),
      secrets: %{"api_key" => "key-#{prowlarr_id}"}
    }
  end

  defp configured, do: Repo.all(from c in ConfiguredIndexer, order_by: c.id)

  defp audits, do: Repo.all(from a in AdminAudit, where: a.action == "import_prowlarr_indexers")

  test "an insert the unique indexes refuse rolls the batch back with its code" do
    assert {:error, {:rows, %{5 => [:link_conflict]}}} =
             Indexers.import_batch(nil, [entry(5, "One"), entry(5, "Two")])

    assert {:error, {:rows, %{7 => [:name_conflict]}}} =
             Indexers.import_batch(nil, [entry(6, "Same"), entry(7, "Same")])

    assert configured() == []
    assert audits() == []
  end

  test "an insert the checks refuse rolls the batch back with each field and validation" do
    assert {:error, {:rows, %{2 => errors}}} =
             Indexers.import_batch(nil, [
               entry(1, "Fine"),
               entry(2, "Bad", %{
                 "base_url" => "https://u:p@x.example",
                 "api_path" => "//evil/api"
               })
             ])

    assert Enum.sort(errors) == [
             {:api_path, :api_path_authority},
             {:base_url, :base_url_userinfo}
           ]

    assert configured() == []
  end
end
