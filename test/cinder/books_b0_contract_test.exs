defmodule Cinder.BooksB0ContractTest do
  use ExUnit.Case, async: true

  @inventory_path "docs/audits/data/bookshelf-inventory-v1.json"
  @audit_path "docs/audits/2026-08-20-bookshelf-inventory.md"
  @generator_path "test/support/books_b0_inventory.py"

  test "aggregate inventory freezes counts, policy, monitoring, latency, and provenance" do
    inventory = read_json!(@inventory_path)
    audit = File.read!(@audit_path)

    assert inventory["version"] == 1
    assert inventory["captured_at"] == "2026-08-20"
    assert inventory["privacy"]["raw_inventory_committed"] == false
    assert inventory["capture"]["api"] == "/api/v1"
    assert inventory["capture"]["generator"] == @generator_path

    assert inventory["capture"]["inputs"] == [
             "deployment-v1.json",
             "latency-v1.json",
             "ebooks/*.json",
             "audiobooks/*.json"
           ]

    assert inventory["capture"]["private_snapshot_manifest"]["file_count"] == 32
    assert inventory["capture"]["private_snapshot_manifest"]["sha256"] =~ ~r/^[0-9a-f]{64}$/
    assert audit =~ inventory["capture"]["private_snapshot_manifest"]["sha256"]
    assert audit =~ "python3 test/support/books_b0_inventory.py"
    assert audit =~ "--snapshot-dir /path/to/private/b0-snapshot"

    generator = File.read!(@generator_path)
    assert generator =~ "deployment-v1.json"
    assert generator =~ "latency-v1.json"
    assert generator =~ "validate_required_inputs"
    assert generator =~ "render_and_validate_artifacts"
    assert generator =~ "tempfile.NamedTemporaryFile"
    assert generator =~ "delete=False"
    assert generator =~ "os.fsync"
    assert generator =~ "os.replace"
    refute generator =~ "d9ee730e5c70326e8e19329417fc37a3e3bed9dd36ae357d59af0863a54172f8"
    refute generator =~ "c21c4134fdb710481ed69db05bf943b0acdbbf60"

    {help, status} = System.cmd("python3", [@generator_path, "--help"], stderr_to_stdout: true)
    assert status == 0
    assert help =~ "--snapshot-dir"
    assert help =~ "--check"

    assert inventory["source"] == %{
             "application" => "pennydreadful/bookshelf:hardcover",
             "application_branch" => "develop",
             "application_version" => "0.4.20.129",
             "image_digest" =>
               "sha256:d9ee730e5c70326e8e19329417fc37a3e3bed9dd36ae357d59af0863a54172f8",
             "image_revision" => "c21c4134fdb710481ed69db05bf943b0acdbbf60",
             "metadata_base_url" => "https://api.bookinfo.pro"
           }

    assert inventory["instances"]["ebooks"] == %{
             "consumer" => "booklore",
             "counts" => %{
               "authors" => 2,
               "works" => 842,
               "works_with_files" => 181,
               "editions" => 2391,
               "files" => 188
             },
             "download_clients" => %{"torrent" => 1, "usenet" => 1},
             "file_formats" => %{"azw3" => 25, "epub" => 159, "mobi" => 4},
             "import" => %{
               "completed_download_handling" => true,
               "copy_using_hardlinks" => true,
               "minimum_free_space_mb" => 100,
               "rename_books" => false,
               "standard_book_format" =>
                 "{Book Title}/{Author Name} - {Book Title}{ (PartNumber)}"
             },
             "indexers" => %{"torrent" => 3, "usenet" => 3},
             "monitored" => %{"authors" => 2, "editions" => 841, "works" => 842},
             "quality_profiles" => ["eBook"],
             "root_role" => "books"
           }

    assert inventory["instances"]["audiobooks"] == %{
             "consumer" => "audiobookshelf",
             "counts" => %{
               "authors" => 2,
               "works" => 170,
               "works_with_files" => 1,
               "editions" => 651,
               "files" => 1
             },
             "download_clients" => %{"torrent" => 1, "usenet" => 1},
             "file_formats" => %{"m4b" => 1},
             "import" => %{
               "completed_download_handling" => true,
               "copy_using_hardlinks" => true,
               "minimum_free_space_mb" => 100,
               "rename_books" => false,
               "standard_book_format" =>
                 "{Book Title}/{Author Name} - {Book Title}{ (PartNumber)}"
             },
             "indexers" => %{"torrent" => 3, "usenet" => 3},
             "monitored" => %{"authors" => 1, "editions" => 169, "works" => 1},
             "quality_profiles" => ["Spoken"],
             "root_role" => "audiobooks"
           }

    for metric <- Map.values(inventory["latency_ms"]) do
      assert metric["sample_size"] == 10
      assert metric["successes"] == 10
      assert metric["min_ms"] > 0
      assert metric["p50_ms"] >= metric["min_ms"]
      assert metric["p95_ms"] >= metric["p50_ms"]
      assert metric["max_ms"] >= metric["p95_ms"]
      assert is_binary(metric["method"])
    end
  end

  defp read_json!(path) do
    path
    |> File.read!()
    |> Jason.decode!()
  end
end
