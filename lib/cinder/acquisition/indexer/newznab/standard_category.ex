defmodule Cinder.Acquisition.Indexer.Newznab.StandardCategory do
  @moduledoc """
  Prowlarr's standard Newznab categories (`NewznabStandardCategory` at Prowlarr `b0b5774`), in
  Prowlarr's `AllCats` order, which `Cinder.Acquisition.Indexer.Newznab.Caps` and
  `Cinder.Acquisition.Indexer.Cardigann.Query` both read.

  The standard parents, in Prowlarr's `ParentCats` order, are Console (1000), Movies (2000),
  Audio (3000), PC (4000), TV (5000), XXX (6000), Books (7000), Other (8000) and Other (0). Each
  other standard category is a child of one: Other/Misc (10) and Other/Hashed (20) of Other (0),
  and each id from 1010 to 8020 of the parent its thousands digit names. `AllCats` lists 8000,
  8010 and 8020 before 0, 20 and 10, so a lookup that takes the first match by name finds 8000
  for `Other`.

  `reached/2` is the category tree half of Prowlarr's
  `IndexerCapabilitiesCategories.MapTorznabCapsToTrackers`: a scope takes in each standard
  category it holds and each child of a parent it holds.
  """

  @tree [
    {1000, "Console",
     [
       {1010, "Console/NDS"},
       {1020, "Console/PSP"},
       {1030, "Console/Wii"},
       {1040, "Console/XBox"},
       {1050, "Console/XBox 360"},
       {1060, "Console/Wiiware"},
       {1070, "Console/XBox 360 DLC"},
       {1080, "Console/PS3"},
       {1090, "Console/Other"},
       {1110, "Console/3DS"},
       {1120, "Console/PS Vita"},
       {1130, "Console/WiiU"},
       {1140, "Console/XBox One"},
       {1180, "Console/PS4"}
     ]},
    {2000, "Movies",
     [
       {2010, "Movies/Foreign"},
       {2020, "Movies/Other"},
       {2030, "Movies/SD"},
       {2040, "Movies/HD"},
       {2045, "Movies/UHD"},
       {2050, "Movies/BluRay"},
       {2060, "Movies/3D"},
       {2070, "Movies/DVD"},
       {2080, "Movies/WEB-DL"},
       {2090, "Movies/x265"}
     ]},
    {3000, "Audio",
     [
       {3010, "Audio/MP3"},
       {3020, "Audio/Video"},
       {3030, "Audio/Audiobook"},
       {3040, "Audio/Lossless"},
       {3050, "Audio/Other"},
       {3060, "Audio/Foreign"}
     ]},
    {4000, "PC",
     [
       {4010, "PC/0day"},
       {4020, "PC/ISO"},
       {4030, "PC/Mac"},
       {4040, "PC/Mobile-Other"},
       {4050, "PC/Games"},
       {4060, "PC/Mobile-iOS"},
       {4070, "PC/Mobile-Android"}
     ]},
    {5000, "TV",
     [
       {5010, "TV/WEB-DL"},
       {5020, "TV/Foreign"},
       {5030, "TV/SD"},
       {5040, "TV/HD"},
       {5045, "TV/UHD"},
       {5050, "TV/Other"},
       {5060, "TV/Sport"},
       {5070, "TV/Anime"},
       {5080, "TV/Documentary"},
       {5090, "TV/x265"}
     ]},
    {6000, "XXX",
     [
       {6010, "XXX/DVD"},
       {6020, "XXX/WMV"},
       {6030, "XXX/XviD"},
       {6040, "XXX/x264"},
       {6045, "XXX/UHD"},
       {6050, "XXX/Pack"},
       {6060, "XXX/ImageSet"},
       {6070, "XXX/Other"},
       {6080, "XXX/SD"},
       {6090, "XXX/WEB-DL"}
     ]},
    {7000, "Books",
     [
       {7010, "Books/Mags"},
       {7020, "Books/EBook"},
       {7030, "Books/Comics"},
       {7040, "Books/Technical"},
       {7050, "Books/Other"},
       {7060, "Books/Foreign"}
     ]},
    {8000, "Other", [{8010, "Other/Misc"}, {8020, "Other/Hashed"}]},
    # Prowlarr's `AllCats` lists Other/Hashed (20) before Other/Misc (10).
    {0, "Other", [{20, "Other/Hashed"}, {10, "Other/Misc"}]}
  ]

  @all for {id, name, children} <- @tree, category <- [{id, name} | children], do: category
  @parents for {id, name, _children} <- @tree, do: {id, name}
  @parent_of for {parent, _name, children} <- @tree,
                 {id, _child_name} <- children,
                 into: %{},
                 do: {id, parent}

  @typedoc "A standard category: its id and its name."
  @type t :: {integer(), String.t()}

  @doc "Every standard category, in Prowlarr's `AllCats` order."
  @spec all() :: [t()]
  def all, do: @all

  @doc "The standard parents, in Prowlarr's `ParentCats` order."
  @spec parents() :: [t()]
  def parents, do: @parents

  @doc """
  The id of the first standard category whose name is `name`, compared case-sensitively as
  Prowlarr's `GetCatByName` does, or nil for none.
  """
  @spec id(String.t()) :: integer() | nil
  def id(name) do
    Enum.find_value(@all, fn
      {id, ^name} -> id
      _other -> nil
    end)
  end

  @doc "The standard parent of the standard category `id`, or nil for a parent or another id."
  @spec parent(integer()) :: integer() | nil
  def parent(id), do: Map.get(@parent_of, id)

  @doc """
  The standard category ids in `ids` that the scope `scope` takes in, in their order: each one in
  `scope`, and each whose standard parent is in `scope`.
  """
  @spec reached([integer()], [integer()]) :: [integer()]
  def reached(ids, scope), do: Enum.filter(ids, &(&1 in scope or parent(&1) in scope))
end
