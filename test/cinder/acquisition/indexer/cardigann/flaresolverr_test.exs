defmodule Cinder.Acquisition.Indexer.Cardigann.FlareSolverrTest do
  # The pure rules of the FlareSolverr step (#1682): Prowlarr's challenge detection
  # (`CloudFlareDetectionService.cs`, `b0b5774`) and the deadline split.
  use ExUnit.Case, async: true

  alias Cinder.Acquisition.Indexer.Cardigann.FlareSolverr

  defp response(status, headers, body),
    do: %Req.Response{
      status: status,
      headers: Map.new(headers, fn {k, v} -> {k, [v]} end),
      body: body
    }

  describe "challenge?/1" do
    test "the Vary rule: Accept-Encoding,User-Agent, no Content-Encoding, ddos in the body" do
      vary = [{"server", "ddos-guard"}, {"vary", "Accept-Encoding,User-Agent"}]
      assert FlareSolverr.challenge?(response(200, vary, "checking your browser: DDoS"))
      assert FlareSolverr.challenge?(response(403, vary, "anti-ddos"))

      # Each part of the rule is needed.
      refute FlareSolverr.challenge?(response(200, vary, "no such word"))

      refute FlareSolverr.challenge?(response(200, [{"content-encoding", "gzip"} | vary], "ddos"))

      refute FlareSolverr.challenge?(
               response(200, [{"server", "ddos-guard"}, {"vary", "Accept-Encoding"}], "ddos")
             )
    end
  end

  describe "max_timeout_ms/1" do
    test "the budget is 60 s at most and maxTimeout leaves FlareSolverr's call 5 s" do
      assert FlareSolverr.budget_ms() == 60_000
      assert FlareSolverr.margin_ms() == 5_000
      # 20 s left in the seam call at the solve.
      assert FlareSolverr.max_timeout_ms(20_000) == 15_000
      # 90 s left: the 60 s budget less the margin.
      assert FlareSolverr.max_timeout_ms(60_000) == 55_000
      # A few ms spent before the solve round up to the whole second.
      assert FlareSolverr.max_timeout_ms(19_993) == 15_000
      # No time for a solve.
      assert FlareSolverr.max_timeout_ms(5_000) == nil
      assert FlareSolverr.max_timeout_ms(0) == nil
    end
  end
end
