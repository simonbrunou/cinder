defmodule Cinder.Subtitles.WantedLanguageTest do
  use ExUnit.Case, async: true

  alias Cinder.Subtitles.WantedLanguage

  # The table every subtitle answer about a wanted language reads from (#1415). Its expected
  # values are what the merge base's code answered (e1554d50): `Language.exact_track?/2` and
  # `raw_track_satisfies?/2` for a track. The track rows of a wanted code with a subtag changed
  # since (#1434). Each wanted code lists the codes of `@tracks` it takes; it refuses the others
  # in that list.

  @tracks [
    nil
    | ~w(fr fre fra FRE French por pt pt-BR pt-PT pt_BR zh zh-Hant chi CHI zho cmn cn yue chinese und hin hi eo)
  ]

  @french_tracks ~w(fr fre fra FRE French)
  @generic_chinese ~w(chi CHI zho)

  # {wanted, exact tracks, tolerated tracks}
  @track_table [
    {"fr", @french_tracks, []},
    {"fra", @french_tracks, []},
    {"fre", @french_tracks, []},
    {"french", @french_tracks, []},
    {"pt", ~w(por pt), []},
    # #1434: a wanted code with a subtag takes a track with its whole code, separator included, as
    # exact, and a track its base language takes, exact or tolerated, as tolerated. A track with
    # another subtag stays refused, since the base refuses it too.
    {"pt-br", ~w(pt-BR), ~w(por pt)},
    {"pt-pt", ~w(pt-PT), ~w(por pt)},
    {"pt_br", ~w(pt_BR), ~w(por pt)},
    {"zh", ~w(zh cmn chinese), @generic_chinese},
    {"zho", ~w(zh cmn chinese), @generic_chinese},
    {"chi", ~w(zh cmn chinese), @generic_chinese},
    {"zh-hant", ~w(zh-Hant), ~w(zh cmn chinese) ++ @generic_chinese},
    # The generic Chinese codes are tolerated for Cantonese too, never Mandarin's `cmn` (#573).
    {"cn", ~w(cn yue), @generic_chinese},
    {"yue", ~w(cn yue), @generic_chinese},
    {"cantonese", ~w(cn yue), @generic_chinese},
    {"hi", ~w(hin hi), []},
    {"hin", ~w(hin hi), []},
    {"und", ~w(und), []},
    {"eo", ~w(eo), []}
  ]

  test "track/2 reads each track code as exact, tolerated or no match for each wanted code" do
    # Each cell is built whole before the filter: a bare `answer = ...` clause in `for` is itself a
    # filter, and would drop every `nil` answer unchecked.
    mismatches =
      for {wanted, exact, tolerated} <- @track_table,
          code <- @tracks,
          cell = {wanted, code, WantedLanguage.track(wanted, code)},
          cell != {wanted, code, expected_track(code, exact, tolerated)},
          do: cell

    assert mismatches == []
  end

  # #1087: the title's tokens never change the reading, so a scene-named sidecar reads as the
  # library-named one with the same tail. Each title ends in a token that is neither a flag nor a
  # language: a title word right before the tail is out of scope (`Show.S01E01.Hi.fr.srt`).
  test "a scene title's flag words never change the reading of the tail after it" do
    tail_tokens = ~w(fr fre French hi forced sdh cc)

    # Every tail of up to three of those tokens, repeats included: each step puts one token in
    # front of every tail of the step before.
    tails =
      [[]]
      |> Stream.iterate(fn shorter ->
        for token <- tail_tokens, tail <- shorter, do: [token | tail]
      end)
      |> Enum.take(4)
      |> Enum.concat()

    titles = [
      "Forced.Entry.1983.1080p.BluRay.x264-GRP",
      "Hi.Mom.2021.1080p.WEB-DL",
      "Movie.1960.CC.1080p.BluRay.x264-GRP",
      "Sdh.Forced.Cc.Hi.2020.x264-GRP"
    ]

    mismatches =
      for title <- titles,
          tail <- tails,
          name = Enum.join([title | tail] ++ ["srt"], "."),
          reference = Enum.join(["Movie (2020)" | tail] ++ ["srt"], "."),
          reading(name) != reading(reference),
          do: {name, reading(name), reading(reference)}

    assert mismatches == []
  end

  test "name_language/1 reads a token that is no language with a subtag as und" do
    for name <- [
          "M.x264-GRP.srt",
          "M.WEB-DL.srt",
          "M.francais.srt",
          "M.VF.srt",
          # A base that reads as no language.
          "M.eo-FR.srt",
          "M.vf-FR.srt",
          # A subtag that is not 2 letters, 3 digits or 4 letters.
          "M.fr-F.srt",
          "M.fr-FRA.srt",
          "M.fr-Hants.srt",
          "M.fr-12.srt",
          "M.fr-1234.srt",
          "M.fr-F1.srt",
          "M.fr-.srt",
          "M.-FR.srt",
          # More than one subtag, or another separator.
          "M.zh-Hant-TW.srt",
          "M.fr--FR.srt",
          "M.fr-_FR.srt",
          "M.fr FR.srt"
        ] do
      assert {name, WantedLanguage.name_language(name)} == {name, "und"}
    end
  end

  # #1343: a generic Chinese code a name writes is tolerated for Cantonese, though the name reads
  # as `zh`; the code is taken without its subtag and its flags.
  test "sidecar?/2 lets wanted cn take the generic Chinese code a name writes, and nothing else" do
    for {name, taken?} <- [
          {"M.chi.srt", true},
          {"M.ZHO.srt", true},
          {"M.chi-TW.srt", true},
          {"M.zho_HK.forced.srt", true},
          {"M.fr-FR.srt", false},
          {"M.French.srt", false},
          {"M.hi.srt", false},
          {"M.fr.hi.srt", false},
          {"M.srt", false},
          {"M.eo.srt", false},
          {"M.forced.srt", false},
          {"M.x264-GRP.srt", false}
        ] do
      assert {name, WantedLanguage.sidecar?("cn", name)} == {name, taken?}
    end
  end

  # #1416: the rank `Sidecars.link_listed/2` keeps one of two sidecars that take one placed name by.
  test "name_rank/1 ranks the placed code, then another code or name, then a subtag" do
    for {name, rank} <- [
          {"Rel.zh.srt", 1},
          {"Rel.ZH.srt", 1},
          {"Rel.cn.srt", 1},
          {"Rel.yue.srt", 2},
          {"Rel.fr.forced.srt", 1},
          {"Rel.hi.srt", 1},
          {"Rel.fr.hi.srt", 1},
          {"Rel.chi.srt", 2},
          {"Rel.zho.srt", 2},
          {"Rel.fre.srt", 2},
          {"Rel.french.srt", 2},
          {"Rel.eng.forced.srt", 2},
          {"Rel.zh-Hans.srt", 3},
          {"Rel.fr-FR.srt", 3},
          {"Rel.pt_BR.sdh.srt", 3},
          {"Rel.chi-TW.srt", 3},
          {"Rel.srt", 1},
          {"Rel.foo.srt", 1},
          {"Rel.eo.srt", 1}
        ] do
      assert {name, WantedLanguage.name_rank("/dl/Rel/" <> name)} == {name, rank}
    end
  end

  defp expected_track(code, exact, tolerated) do
    cond do
      code in exact -> :exact
      code in tolerated -> :tolerated
      true -> nil
    end
  end

  defp reading(name), do: {WantedLanguage.name_language(name), WantedLanguage.name_flags(name)}
end
