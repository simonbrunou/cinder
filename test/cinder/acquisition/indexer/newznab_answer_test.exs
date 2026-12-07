defmodule Cinder.Acquisition.Indexer.NewznabAnswerTest do
  # The answer classes of a Newznab or Torznab answer (#1653, #1619 point 1 as #1636 point 2
  # amends it), read straight through the public parser. The same cases run through each adapter
  # in `newznab_search_test.exs`, which also asserts the report reason.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.NewznabAnswer

  @now ~U[2026-11-26 12:00:00Z]

  defp error(code, description),
    do: ~s(<?xml version="1.0"?><error code="#{code}" description="#{description}"/>)

  defp classify(status, body, headers \\ %{}),
    do: NewznabAnswer.classify(status, headers, body, @now)

  describe "classify/4" do
    test "Retry-After reads the RFC 850 and asctime date forms too (RFC 9110 5.6.7)" do
      cap = ~U[2027-11-27 12:00:00Z]

      for {value, wait} <- [
            {"Thursday, 26-Nov-26 15:30:00 GMT", ~U[2026-11-26 15:30:00Z]},
            {"Thu Nov 26 15:30:00 2026", ~U[2026-11-26 15:30:00Z]},
            {"Fri Nov  6 15:30:00 2026", ~U[2026-11-06 15:30:00Z]},
            # A two-digit year more than 50 years ahead is the century before.
            {"Saturday, 06-Nov-77 08:49:37 GMT", ~U[1977-11-06 08:49:37Z]},
            {"Friday, 06-Nov-76 08:49:37 GMT", cap},
            {"Thursday, 31-Feb-26 15:30:00 GMT", nil},
            {"Thu Foo 26 15:30:00 2026", nil},
            {"Thu Nov 26 15:30:00 2026 GMT", nil}
          ] do
        assert {value, classify(429, "", %{"retry-after" => [value]})} ==
                 {value, {:error, {:limit, wait}}}
      end
    end

    test "a number of more than 18 digits is none, and a longer stated wait reads as the cap" do
      cap = ~U[2027-11-27 12:00:00Z]
      huge = String.duplicate("9", 2_000_000)

      assert classify(200, error(huge, "x")) == {:error, :bad_response}
      assert classify(200, error(String.duplicate("1", 19), "x")) == {:error, :bad_response}

      eighteen = String.duplicate("1", 18)

      assert classify(200, error(eighteen, "x")) ==
               {:error, {:indexer_error, String.to_integer(eighteen)}}

      assert classify(429, "", %{"retry-after" => [huge]}) == {:error, {:limit, cap}}

      assert classify(429, error(500, "limit. Retry in #{huge} minutes")) ==
               {:error, {:limit, cap}}
    end

    test "a 2xx body that is no RSS document is a bad response" do
      for body <- [
            "",
            "oops",
            "<html><body><form>Login</form></body></html>",
            "<!DOCTYPE html><html><body>Login</body></html>",
            ~s(<rss version="2.0"/>),
            ~s(<rss version="2.0"><item/></rss>),
            ~s(<caps><searching/></caps>),
            %{"rss" => true},
            nil
          ] do
        assert {body, classify(200, body)} == {body, {:error, :bad_response}}
      end
    end
  end

  describe "limit_until/2" do
    # The wait a limit tag carries, as #1654 ends it: the stated time, else 1 h, clamped between
    # 1 min and 24 h after the answer. The expected values are literals.
    test "ends a limit at the stated wait, 1 h without one, clamped to 1 min and 24 h" do
      for {wait, until} <- [
            {120, ~U[2026-11-26 12:02:00Z]},
            {~U[2026-11-26 12:02:00Z], ~U[2026-11-26 12:02:00Z]},
            {~U[2026-11-26 14:52:00Z], ~U[2026-11-26 14:52:00Z]},
            {172 * 60, ~U[2026-11-26 14:52:00Z]},
            {nil, ~U[2026-11-26 13:00:00Z]},
            {10, ~U[2026-11-26 12:01:00Z]},
            {~U[2026-11-26 12:00:10Z], ~U[2026-11-26 12:01:00Z]},
            {~U[2026-11-26 11:00:00Z], ~U[2026-11-26 12:01:00Z]},
            {60, ~U[2026-11-26 12:01:00Z]},
            {3 * 24 * 60 * 60, ~U[2026-11-27 12:00:00Z]},
            {~U[2026-11-29 12:00:00Z], ~U[2026-11-27 12:00:00Z]},
            {24 * 60 * 60, ~U[2026-11-27 12:00:00Z]}
          ] do
        assert {wait, NewznabAnswer.limit_until(wait, @now)} == {wait, until}
      end
    end
  end
end
