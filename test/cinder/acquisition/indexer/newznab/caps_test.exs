defmodule Cinder.Acquisition.Indexer.Newznab.CapsTest do
  # The `t=caps` parser and the two questions the request planner asks of its result (#1652).
  # A caps answer decides which searches an indexer is asked, so a name the parser reads that
  # comes back renamed fails the whole answer rather than leaving the indexer out (testing.md).
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Newznab.Caps

  @modes %{
    "search" => ~s(available="yes" supportedParams="q"),
    "tv-search" => ~s(available="yes" supportedParams="q,season,ep,tvdbid"),
    "movie-search" => ~s(available="yes" supportedParams="q,imdbid"),
    "audio-search" => ~s(available="no" supportedParams="q"),
    "book-search" => ~s(available="yes" supportedParams="q,title,author")
  }

  @categories """
  <category id="2000" name="Movies"><subcat id="2040" name="Movies/HD"/></category>
  <category id="5000" name="TV"><subcat id="5070" name="TV/Anime"/></category>
  """

  @parsed %{
    "modes" => %{
      "search" => ["q"],
      "tv-search" => ["q", "season", "ep", "tvdbid"],
      "movie-search" => ["q", "imdbid"],
      "book-search" => ["q", "title", "author"]
    },
    "categories" => [
      %{"id" => 2000, "name" => "Movies", "subcats" => [%{"id" => 2040, "name" => "Movies/HD"}]},
      %{"id" => 5000, "name" => "TV", "subcats" => [%{"id" => 5070, "name" => "TV/Anime"}]}
    ],
    "limits" => %{"max" => 100, "default" => 50}
  }

  # A caps body: `modes` maps a mode to its attributes, a nil value leaves the mode out.
  defp caps(opts \\ []) do
    modes = Keyword.get(opts, :modes, @modes)
    categories = Keyword.get(opts, :categories, @categories)
    limits = Keyword.get(opts, :limits, ~s(<limits max="100" default="50"/>))

    mode_lines = for {name, attrs} <- Enum.sort(modes), attrs, do: "<#{name} #{attrs}/>"

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <caps>
      <server title="Indexer"/>
      #{limits}
      <searching>#{Enum.join(mode_lines)}</searching>
      <categories>#{categories}</categories>
    </caps>
    """
  end

  describe "parse/1" do
    test "reads each available mode's parameters, the categories and the limits" do
      assert Caps.parse(caps()) == {:ok, @parsed}
    end

    test "keeps each category's and subcat's name, in the caps' order" do
      body =
        caps(
          categories:
            ~s(<category id="5000" name="TV"><subcat id="5999" name="Anime"/></category>) <>
              ~s(<category id="2000" name="Movies"/>)
        )

      assert {:ok, %{"categories" => categories}} = Caps.parse(body)

      assert categories == [
               %{"id" => 5000, "name" => "TV", "subcats" => [%{"id" => 5999, "name" => "Anime"}]},
               %{"id" => 2000, "name" => "Movies", "subcats" => []}
             ]
    end

    test "a category or subcat with no name reads as the name \"\"" do
      body = caps(categories: ~s(<category id="5000"><subcat id="5070"/></category>))

      assert {:ok, %{"categories" => [%{"name" => "", "subcats" => [%{"name" => ""}]}]}} =
               Caps.parse(body)
    end

    test "parsed caps read the same after a JSON round trip" do
      {:ok, caps} = Caps.parse(caps())
      assert caps |> Jason.encode!() |> Jason.decode!() == caps
    end

    test "reads parameters trimmed and lowercased, each once" do
      body =
        caps(
          modes: %{
            @modes
            | "tv-search" => ~s(available="yes" supportedParams=" Q, Season ,TVDBID,q,")
          }
        )

      assert {:ok, %{"modes" => %{"tv-search" => ["q", "season", "tvdbid"]}}} = Caps.parse(body)
    end

    test "a mode with no supportedParams lists q, as Prowlarr reads it" do
      body = caps(modes: %{@modes | "book-search" => ~s(available="yes")})
      assert {:ok, %{"modes" => %{"book-search" => ["q"]}}} = Caps.parse(body)
    end

    test "a mode that is missing or not available lists nothing" do
      for attrs <- [nil, ~s(available="no" supportedParams="q,imdbid"), ~s(available="yes!")] do
        assert {:ok, %{"modes" => modes}} =
                 Caps.parse(caps(modes: %{@modes | "movie-search" => attrs}))

        assert Map.keys(modes) == ["book-search", "search", "tv-search"], inspect(attrs)
      end
    end

    test "available reads yes in any case" do
      for available <- ["YES", "Yes"] do
        body =
          caps(
            modes: %{
              @modes
              | "movie-search" => ~s(available="#{available}" supportedParams="imdbid")
            }
          )

        assert {:ok, %{"modes" => %{"movie-search" => ["imdbid"]}}} = Caps.parse(body)
      end
    end

    test "music-search, and a searchEngine attribute, as Prowlarr's own caps list them, are left out" do
      body =
        caps(
          modes:
            @modes
            |> Map.put("music-search", ~s(available="yes" supportedParams="q,artist"))
            |> Map.put("search", ~s(available="yes" supportedParams="q" searchEngine="raw"))
        )

      assert Caps.parse(body) == {:ok, @parsed}
    end

    test "music-search is checked for its attributes' names alone" do
      for attrs <- [~s(supportedParams="q"), ~s(available="maybe")] do
        body = caps(modes: Map.put(@modes, "music-search", attrs))
        assert Caps.parse(body) == {:ok, @parsed}, attrs
      end

      body = caps(modes: Map.put(@modes, "music-search", ~s(available="yes" supportedparams="q")))
      assert Caps.parse(body) == {:error, :bad_response}
    end

    test "a mode beside the known ones that none of them names fails the whole answer" do
      body = caps(modes: Map.put(@modes, "xxx-search", ~s(available="yes")))
      assert Caps.parse(body) == {:error, :bad_response}
    end

    test "the limits are nil when absent" do
      assert {:ok, %{"limits" => %{"max" => nil, "default" => nil}}} =
               Caps.parse(caps(limits: ""))

      assert {:ok, %{"limits" => %{"max" => 100, "default" => nil}}} =
               Caps.parse(caps(limits: ~s(<limits max="100"/>)))
    end

    test "a plain caps body beside one with a document type declaration" do
      assert {:ok, _caps} = Caps.parse(caps())

      for declaration <- [
            "<!DOCTYPE caps>",
            ~s(<!DOCTYPE caps [<!ENTITY boom "boom">]>),
            ~s(<!DOCTYPE caps [<!ENTITY ext SYSTEM "file:///etc/passwd">]>)
          ] do
        body = String.replace(caps(), "<caps>", declaration <> "<caps>", global: false)
        assert Caps.parse(body) == {:error, :bad_response}, declaration
      end
    end

    for {name, body} <- [
          {"an <error> answer",
           ~s(<?xml version="1.0"?><error code="100" description="Incorrect user credentials"/>)},
          {"an HTML page", "<html><body><p>Login</p></body></html>"},
          {"a body that is not XML", "Service Unavailable"},
          {"a renamed root", "<capabilities><searching/><categories/></capabilities>"}
        ] do
      @body body
      test "#{name} reads as a bad response" do
        assert Caps.parse(@body) == {:error, :bad_response}
      end
    end

    test "a decoded JSON body reads as a bad response" do
      assert Caps.parse(%{"caps" => []}) == {:error, :bad_response}
    end

    for {name, from, to} <- [
          {"searching", "searching>", "searchin>"},
          {"categories", "categories>", "categorys>"},
          {"available", ~s(<movie-search available=), ~s(<movie-search availble=)}
        ] do
      @from from
      @to to

      test "a renamed #{name} element or attribute fails the whole answer" do
        renamed = String.replace(caps(), @from, @to)
        assert renamed != caps()
        assert Caps.parse(renamed) == {:error, :bad_response}
      end
    end

    # Each mode name and `supportedParams`, renamed in a `searching` holding that mode alone and
    # in one holding it beside the other modes; the valid form of each body is the control.
    for mode <- ~w(search tv-search movie-search audio-search book-search),
        {name, from, to} <- [
          {"element", "<#{mode} ", "<#{String.replace(mode, "search", "serch")} "},
          {"supportedParams", "<#{mode} available=\"yes\" supportedParams=",
           "<#{mode} available=\"yes\" supportedparams="}
        ] do
      @mode mode
      @from from
      @to to

      test "a renamed #{mode} #{name} fails the whole answer, alone or beside the other modes" do
        alone = %{@mode => ~s(available="yes" supportedParams="q")}
        beside = Map.put(@modes, @mode, ~s(available="yes" supportedParams="q"))

        for modes <- [alone, beside] do
          valid = caps(modes: modes)
          renamed = String.replace(valid, @from, @to)

          assert renamed != valid
          assert {:ok, %{"modes" => %{@mode => ["q"]}}} = Caps.parse(valid)
          assert Caps.parse(renamed) == {:error, :bad_response}, renamed
        end
      end
    end

    # Each name read under `categories`, renamed in an entry alone and in one beside valid
    # entries; the valid form of each body is the control.
    for {name, valid, renamed} <- [
          {"category", ~s(<category id="5000"/>), ~s(<categoy id="5000"/>)},
          {"a category's id", ~s(<category id="5000"/>), ~s(<category ID="5000"/>)},
          {"subcat", ~s(<category id="5000"><subcat id="5070"/></category>),
           ~s(<category id="5000"><subcatt id="5070"/></category>)},
          {"a subcat's id", ~s(<category id="5000"><subcat id="5070"/></category>),
           ~s(<category id="5000"><subcat i="5070"/></category>)}
        ] do
      @valid valid
      @renamed renamed

      test "a renamed #{name} fails the whole answer, alone or beside valid entries" do
        beside = ~s(<category id="2000"><subcat id="2040"/></category>)

        assert {:ok, %{"categories" => [_ | _]}} = Caps.parse(caps(categories: @valid))
        assert {:ok, %{"categories" => [_ | _]}} = Caps.parse(caps(categories: beside <> @valid))
        assert Caps.parse(caps(categories: @renamed)) == {:error, :bad_response}
        assert Caps.parse(caps(categories: beside <> @renamed)) == {:error, :bad_response}
      end
    end

    test "an id or a limit that is not a non-negative integer fails the answer" do
      for bad <- ["", "x", "-1", "1.5", "20 00", "２０００"] do
        for body <- [
              caps(categories: ~s(<category id="#{bad}"/>)),
              caps(categories: ~s(<category id="5000"><subcat id="#{bad}"/></category>)),
              caps(limits: ~s(<limits max="#{bad}"/>)),
              caps(limits: ~s(<limits default="#{bad}"/>))
            ] do
          assert Caps.parse(body) == {:error, :bad_response}, body
        end
      end
    end

    test "raises on no odd value in any slot it reads" do
      values = [
        "",
        " ",
        "yes ",
        "q,,",
        "-1",
        "1e3",
        <<0xFF>>,
        "&amp;",
        String.duplicate("9", 400),
        # Past the BEAM's integer limit, where `Integer.parse/1` raises (#1653 review).
        String.duplicate("9", 2_000_000)
      ]

      mode_slots =
        for mode <- Map.keys(@modes) do
          [
            &caps(modes: %{@modes | mode => ~s(available="#{&1}" supportedParams="q")}),
            &caps(modes: %{@modes | mode => ~s(available="yes" supportedParams="#{&1}")})
          ]
        end

      slots =
        List.flatten(mode_slots) ++
          [
            &caps(categories: ~s(<category id="#{&1}"/>)),
            &caps(categories: ~s(<category id="1"><subcat id="#{&1}"/></category>)),
            &caps(categories: ~s(<category id="1">#{&1}</category>)),
            &caps(categories: ~s(<category id="1" name="#{&1}"/>)),
            &caps(categories: ~s(<category id="1"><subcat id="2" name="#{&1}"/></category>)),
            &caps(categories: &1),
            &caps(limits: ~s(<limits max="#{&1}" default="#{&1}"/>)),
            &caps(limits: &1)
          ]

      for slot <- slots, value <- values do
        case Caps.parse(slot.(value)) do
          {:ok, caps} -> assert is_list(Caps.categories(caps, [0, 1000, 8000]))
          other -> assert other == {:error, :bad_response}
        end
      end
    end
  end

  describe "param?/3" do
    test "answers whether a mode lists a parameter" do
      {:ok, caps} = Caps.parse(caps())

      assert Caps.param?(caps, "movie-search", "imdbid")
      refute Caps.param?(caps, "tv-search", "imdbid")
      refute Caps.param?(caps, "audio-search", "q")
    end
  end

  # `{name, categories, scope, expected}`: each case's `categories` element, and the ids
  # `categories/2` answers for `scope`. The expected ids come from a `dotnet fsi` run (SDK
  # 8.0.427, `TZ=UTC`) of an F# copy of Prowlarr `b0b5774`'s `NewznabCapabilitiesProvider`
  # category steps, `AddTorznabCategoryTree`, `ExpandTorznabQueryCategories` and
  # `MapTorznabCapsToTrackers`, which compare names `StringComparison.OrdinalIgnoreCase`.
  @tv_anime ~s(<category id="5000" name="TV"><subcat id="5999" name="Anime"/></category>)

  @category_cases [
    # Each mapping step, with a category that only that step maps.
    {"parent step 1: a standard parent by name", ~s(<category id="5070" name="TV"/>), [5070], []},
    {"parent step 2: the standard category of that id whose name holds the name",
     ~s(<category id="5070" name="Anime"/>), [5070], [5070]},
    {"parent step 2 needs the standard name to hold the name",
     ~s(<category id="2040" name="Weird"/>), [2040], []},
    {"parent step 3: the first standard parent whose name the name holds",
     ~s(<category id="10000" name="HD Movies"/>), [2000], [10_000]},
    {"parent step 4: the standard parent of that id", ~s(<category id="5000" name="Séries"/>),
     [5000], [5000]},
    {"parent step 5: Other", ~s(<category id="9500" name="Misc"/>), [8000], [9500]},
    {"subcat step 1: <parent>/<name>", @tv_anime, [5070], [5999]},
    {"subcat step 1, under a parent scope", @tv_anime, [5000], [5000, 5999]},
    {"subcat step 2: the standard category of that id",
     ~s(<category id="5000" name="TV"><subcat id="5070" name="Japanimation"/></category>), [5070],
     [5070]},
    {"subcat step 3: <parent>/Other",
     ~s(<category id="5000" name="TV"><subcat id="5999" name="Weird"/></category>), [5050],
     [5999]},
    {"subcat step 4: Other/Misc, with no PC/Other",
     ~s(<category id="4000" name="PC"><subcat id="4999" name="Weird"/></category>), [8000],
     [4999]},
    {"subcat step 4: Other/Misc, not Other",
     ~s(<category id="4000" name="PC"><subcat id="4999" name="Weird"/></category>), [8010],
     [4999]},
    {"subcat step 1 reads the name of the standard category its parent mapped to",
     ~s(<category id="10000" name="HD Movies"><subcat id="10001" name="HD"/></category>), [2040],
     [10_001]},
    # Names, cases and ids.
    {"Movies under its own id", ~s(<category id="10000" name="Movies"/>), [2000], [10_000]},
    {"a name that differs in case only", ~s(<category id="10000" name="movies"/>), [2000],
     [10_000]},
    {"a non-ASCII letter whose lowercase is ASCII does not fold",
     ~s(<category id="10000" name="BOOKS"/>), [7000], []},
    {"a nameless category maps by its id", ~s(<category id="5070"/>), [5070], [5070]},
    {"a nameless category with no standard id falls to Other", ~s(<category id="9500"/>), [8000],
     [9500]},
    {"a nameless category with no standard id falls to Other, not Other/Misc",
     ~s(<category id="9500"/>), [8010], []},
    {"a nameless category's id reaches its parent", ~s(<category id="5070"/>), [5000], [5070]},
    {"a nameless subcat maps by its id",
     ~s(<category id="5000" name="TV"><subcat id="5070"/></category>), [5070], [5070]},
    {"a name beats an id", ~s(<category id="2000" name="TV"/>), [2000], []},
    {"a name beats an id, under the name's scope", ~s(<category id="2000" name="TV"/>), [5000],
     [2000]},
    {"Other under 0 maps to 8000", ~s(<category id="0" name="Other"/>), [8000], [0]},
    {"Other under 0 is not 0", ~s(<category id="0" name="Other"/>), [0], []},
    {"Other/Misc by name is 8010",
     ~s(<category id="0" name="Other"><subcat id="10" name="Misc"/></category>), [8010], [10]},
    {"a subcat under Other falls to Other/Misc",
     ~s(<category id="8000" name="Other"><subcat id="8999" name="Weird"/></category>), [8010],
     [8999]},
    {"a name as long as the longest standard name maps by step 2",
     ~s(<category id="1070" name="Console/XBox 360 DLC"/>), [1070], [1070]},
    # Names longer than every standard name, which only parent step 3 can match.
    {"a long name maps to the parent name it holds",
     ~s(<category id="10000" name="Films: Movies in HD and UHD, all languages"/>), [2000],
     [10_000]},
    {"a long name maps to the first parent in Prowlarr's order, wherever it sits",
     ~s(<category id="10000" name="TV shows and some Movies too, a long name"/>), [2000],
     [10_000]},
    {"a long name maps to the first parent in Prowlarr's order, before a later one",
     ~s(<category id="10000" name="Movies and TV shows, a long name here"/>), [2000], [10_000]},
    {"a long name maps to no later parent",
     ~s(<category id="10000" name="TV shows and some Movies too, a long name"/>), [5000], []},
    {"a long subcat name falls to <parent>/Other",
     ~s(<category id="5000" name="TV"><subcat id="5999" name="Anime episodes, a name over twenty bytes"/></category>),
     [5050], [5999]},
    {"a long name with no parent name maps by its id",
     ~s(<category id="5000" name="Séries en version originale sous-titrée"/>), [5000], [5000]},
    # The answer: each id once, ascending.
    {"an id under two names, reached by one",
     ~s(<category id="5000" name="TV"/>) <>
       ~s(<category id="9000" name="Movies"><subcat id="5000" name="HD"/></category>), [2040],
     [5000]},
    {"an id under two names, reached by both",
     ~s(<category id="5000" name="TV"/>) <>
       ~s(<category id="9000" name="Movies"><subcat id="5000" name="TV"/></category>), [5000],
     [5000]},
    {"ascending, whatever the caps' order",
     ~s(<category id="7000" name="Books"/><category id="2000" name="Movies"/>), [2000, 7000],
     [2000, 7000]},
    {"an empty scope", ~s(<category id="2000" name="Movies"/>), [], []}
  ]

  describe "categories/2" do
    test "maps each listed category to a standard one and picks those the scope takes in" do
      for {name, categories, scope, expected} <- @category_cases,
          {:ok, caps} = Caps.parse(caps(categories: categories)),
          cell = {name, Caps.categories(caps, scope)},
          cell != {name, expected} do
        flunk("categories #{inspect(cell)}, expected #{inspect(expected)}")
      end
    end
  end

  describe "covers?/2" do
    test "is whether categories/2 answers any id" do
      for {name, categories, scope, expected} <- @category_cases,
          {:ok, caps} = Caps.parse(caps(categories: categories)),
          cell = {name, Caps.covers?(caps, scope)},
          cell != {name, expected != []} do
        flunk("covers? #{inspect(cell)}, expected #{expected != []}")
      end
    end
  end

  describe "current?/1" do
    test "is false for caps stored before #1744, whose categories are bare ids" do
      {:ok, caps} = Caps.parse(caps())

      assert Caps.current?(caps)
      assert Caps.current?(%{caps | "categories" => []})
      refute Caps.current?(%{caps | "categories" => [2000, 2040, 5000, 5070]})
      refute Caps.current?(Map.delete(caps, "categories"))
    end
  end
end
