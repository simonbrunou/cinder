defmodule CinderWeb.LiveHelpersTest do
  use ExUnit.Case, async: true

  import CinderWeb.LiveHelpers

  alias Cinder.Download
  alias Cinder.Download.{BookPoller, Watch}

  describe "relative_time/2" do
    @now ~U[2026-06-03 12:00:00Z]

    test "buckets a past instant into just now / minutes / hours / days" do
      assert relative_time(DateTime.add(@now, -10, :second), @now) == "just now"
      assert relative_time(DateTime.add(@now, -60, :second), @now) == "1 minute ago"
      assert relative_time(DateTime.add(@now, -5 * 60, :second), @now) == "5 minutes ago"
      assert relative_time(DateTime.add(@now, -1 * 3600, :second), @now) == "1 hour ago"
      assert relative_time(DateTime.add(@now, -3 * 86_400, :second), @now) == "3 days ago"
    end
  end

  describe "book_badge_state/2" do
    test "falls back to the request when the target says nothing yet" do
      assert book_badge_state(:pending, nil) == :pending
      assert book_badge_state(:pending, :unmonitored) == :pending
      assert book_badge_state(:approved, nil) == :approved
      assert book_badge_state(:denied, nil) == :denied
      assert book_badge_state(nil, nil) == :none
    end
  end

  describe "book_hold_reason/1" do
    # The lists come from their producers, so a code added to one fails here until it has a
    # sentence. The watch's `:stalled` and `{:blocked_content, _}` verdicts have no list to read.
    # `stored/1` is `Cinder.Books.hold_target/5`'s encoding.
    defp known_hold_codes do
      (Watch.failure_codes() ++
         [:stalled, :blocked_content] ++
         BookPoller.permanent_import_errors() ++
         BookPoller.retried_import_errors() ++
         Download.permanent_submission_errors())
      |> Enum.map(&stored/1)
    end

    defp stored(reason) when is_atom(reason), do: Atom.to_string(reason)
    defp stored(reason), do: inspect(reason)

    test "every known reason code has its own French sentence" do
      english = Map.new(known_hold_codes(), &{&1, book_hold_reason(&1)})
      Gettext.put_locale(CinderWeb.Gettext, "fr")

      for {code, sentence} <- english do
        french = book_hold_reason(code)
        assert french not in [code, sentence], "#{code} has no French sentence"
        assert french =~ ~r/^\p{Lu}.*\.$/u, "#{code} reads #{inspect(french)}"
      end

      assert book_hold_reason("download_error: Paused on duplicate") =~
               ~r/^#{Regex.escape(book_hold_reason("download_error"))} .+ Paused on duplicate$/
    after
      Gettext.put_locale(CinderWeb.Gettext, "en")
    end

    # #1656: the two indexer failures `Cinder.Download.GrabFailure` drops a grab on, and the two
    # codes #1658 holds a book target under, which join no producer list here.
    test "the indexer failure codes read as their sentences, in English and French" do
      sentences = [
        {"indexer_changed",
         "The indexer this release came from was changed or deleted after the search. Search again.",
         "L'indexeur d'où vient cette version a été modifié ou supprimé après la recherche. Relancez une recherche."},
        {"indexer_auth_failed",
         "The indexer rejected Cinder's credentials for this download. Update them in Settings, then search again.",
         "L'indexeur a refusé les identifiants de Cinder pour ce téléchargement. Mettez-les à jour dans les Paramètres, puis relancez une recherche."},
        {"grab_retries_exhausted",
         "The indexer kept failing to send this download. Search again.",
         "Après plusieurs tentatives, l'indexeur n'a pas réussi à envoyer ce téléchargement. Relancez une recherche."},
        {"bad_download_file", "The indexer sent a file that is neither an NZB nor a torrent.",
         "L'indexeur a envoyé un fichier qui n'est ni un NZB ni un torrent."}
      ]

      for {code, english, _french} <- sentences, do: assert(book_hold_reason(code) == english)

      Gettext.put_locale(CinderWeb.Gettext, "fr")
      for {code, _english, french} <- sentences, do: assert(book_hold_reason(code) == french)
    after
      Gettext.put_locale(CinderWeb.Gettext, "en")
    end

    test "a blocked-content detail with no file name reads as the bare sentence" do
      bare = "The download holds a blocked file, such as a program, and no book."

      for stored <- [
            "blocked_content",
            "blocked_content: ",
            "blocked_content: download contains ",
            "blocked_content: download contains   "
          ] do
        assert book_hold_reason(stored) == bare, inspect(stored)
      end
    end

    # Rows from before #733 read `download_failed` or a bare client message; a reason that was
    # neither an atom nor a `{code, detail}` pair was stored inspected. Only the listed codes and
    # refusals are worded: an unlisted `import_stage_*` code, posix code or destination type, or
    # another inspected tuple, keeps its stored text.
    test "unknown or legacy text is shown as stored, and nil does not raise" do
      for stored <- [
            "download_failed",
            "Paused on duplicate",
            "Error: disk full",
            "ebadf",
            "import_stage_not_committed",
            "{:unexpected_destination_type, :fifo}",
            "{:unexpected_destination_type, :directory, :extra}",
            "{:rooted_error, \"ESPIPE\"}"
          ],
          do: assert(book_hold_reason(stored) == stored)

      assert book_hold_reason(nil) == ""
    end
  end

  test "pipeline_hint/2 tells a requester an admin can retry each parked status, in en and fr" do
    assert pipeline_hint(%{status: :no_match}, :user) ==
             "No release matched your size/quality rules yet. An admin can retry it."

    assert pipeline_hint(%{status: :search_failed}, :user) ==
             "Cinder couldn't search the indexers or hand a release to the download client. " <>
               "An admin can retry it."

    assert pipeline_hint(%{status: :import_failed}, :user) ==
             "The download finished but couldn't be imported. An admin can retry it."

    Gettext.put_locale(CinderWeb.Gettext, "fr")

    assert pipeline_hint(%{status: :no_match}, :user) ==
             "Aucune version ne correspond encore à vos règles de taille/qualité. " <>
               "Un administrateur peut réessayer."

    assert pipeline_hint(%{status: :search_failed}, :user) ==
             "Cinder n’a pas pu interroger les indexeurs ni transmettre une version au client " <>
               "de téléchargement. Un administrateur peut réessayer."

    assert pipeline_hint(%{status: :import_failed}, :user) ==
             "Le téléchargement s'est terminé mais n'a pas pu être importé. " <>
               "Un administrateur peut réessayer."
  after
    Gettext.put_locale(CinderWeb.Gettext, "en")
  end
end
