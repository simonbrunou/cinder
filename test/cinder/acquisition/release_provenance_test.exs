defmodule Cinder.Acquisition.ReleaseProvenanceTest do
  # The indexer provenance each release struct carries (#1644): `Release.from_book/1` carrying
  # the link and provenance of an e-book or audiobook release over, and `Release.put_provenance/2`.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.{AudiobookRelease, EbookRelease, Release}

  @structs [
    {Release, "Show.S01E01.1080p.WEB-DL-GRP"},
    {EbookRelease, "Ursula K. Le Guin - The Dispossessed (EPUB)"},
    {AudiobookRelease, "Ursula K. Le Guin - The Dispossessed (M4B)"}
  ]

  for {module, title} <- Enum.drop(@structs, 1) do
    @module module
    @title title

    test "from_book/1 builds a #{inspect(module)}'s grab release with its link and provenance" do
      book =
        @module.new(%{
          title: @title,
          size: 7,
          download_url: "https://idx.example/get?apikey=SECRETKEY1",
          download_url_origin: "https://idx.example",
          protocol: :usenet,
          indexer_id: 5,
          indexer_source: "native",
          indexer_name: "Five",
          credentials_version: 2,
          query_origins: [:free_text]
        })

      assert Release.from_book(book) == %Release{
               title: @title,
               size: 7,
               download_url: "https://idx.example/get?apikey=SECRETKEY1",
               download_url_origin: "https://idx.example",
               protocol: :usenet,
               indexer_id: 5,
               indexer_source: "native",
               indexer_name: "Five",
               credentials_version: 2
             }
    end
  end

  describe "put_provenance/2" do
    @copy %{
      indexer_id: 2,
      indexer_source: "native",
      indexer_name: "Two",
      download_url_origin: "https://two.example",
      credentials_version: 9,
      title: "Copy.Title",
      size: 5,
      query_origins: [:free_text]
    }

    test "puts each of the copy's five provenance fields on a struct and keeps the rest" do
      merged =
        Release.new(%{
          title: "Merged.Title",
          size: 10,
          download_url: "magnet:?xt=urn:btih:shared",
          download_url_origin: "https://one.example",
          indexer_id: 1,
          indexer_name: "One",
          credentials_version: 1,
          query_origins: [:id_scoped, :free_text]
        })

      assert Release.put_provenance(merged, @copy) == %{
               merged
               | indexer_id: 2,
                 indexer_source: "native",
                 indexer_name: "Two",
                 download_url_origin: "https://two.example",
                 credentials_version: 9
             }
    end

    test "puts each of the copy's five provenance fields on a plain map and keeps the rest" do
      merged = %{
        title: "Merged.Title",
        size: 10,
        indexer_id: 1,
        indexer_source: "prowlarr",
        indexer_name: "One",
        download_url_origin: "https://one.example",
        credentials_version: 1,
        query_origins: [:id_scoped, :free_text]
      }

      assert Release.put_provenance(merged, @copy) == %{
               title: "Merged.Title",
               size: 10,
               indexer_id: 2,
               indexer_source: "native",
               indexer_name: "Two",
               download_url_origin: "https://two.example",
               credentials_version: 9,
               query_origins: [:id_scoped, :free_text]
             }
    end

    test "on a plain map, a field the copy lacks is left as the merged copy has it" do
      merged = %{title: "Merged.Title", indexer_id: 1, indexer_name: "One"}
      copy = %{title: "Copy.Title", indexer_id: 2}

      assert Release.put_provenance(merged, copy) ==
               %{title: "Merged.Title", indexer_id: 2, indexer_name: "One"}
    end
  end
end
