defmodule Cinder.Catalog.AttentionTest do
  use ExUnit.Case, async: true

  alias Cinder.Catalog.{Attention, Movie}

  # #772: only the operator clears an anime hold, so every hold reason needs attention and names
  # the fix that clears it: {hold reason, fix}.
  @anime_hold_fixes [
    {"original_language_required", :detail_page},
    {"subtitle_language_required", :subtitle_settings},
    # A reason this Cinder does not know (written by another version) still counts; switching the
    # profile on the detail page clears any anime hold.
    {"unknown_reason", :detail_page}
  ]

  describe "classify/1 on an anime hold" do
    for {reason, fix} <- @anime_hold_fixes do
      test "#{reason} on a movie needs attention and names #{fix}" do
        movie = %Movie{status: :searching, anime_hold_reason: unquote(reason)}

        assert %Attention{
                 phase: :attention,
                 reason: :anime_hold,
                 badge: :anime_hold,
                 actions: [:cancel],
                 fix: unquote(fix)
               } = Attention.classify(movie)
      end
    end
  end
end
