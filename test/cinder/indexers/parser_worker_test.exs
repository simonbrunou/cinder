defmodule Cinder.Indexers.ParserWorkerTest do
  # Every test here starts the real worker: an `erl` from this system's ERTS running
  # `ParserWorker.child/0` with lazy_html. `ParserWorkerBoundsTest` swaps the command for stubs.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.ParserWorker

  @deadline 30_000

  @page """
  <html><body><table>
  <tr class="row" data-id="1"><td class="name"><a href="/one" title="One">One <i>(new)</i> film</a></td><td>1.5 GB</td></tr>
  <tr class="row" data-id="2"><td class="name"><a href="/two">Two</a></td><td>700 MB</td><td><b>free</b></td></tr>
  </table></body></html>
  """

  defp field(name, attrs) do
    Map.merge(%{name: name, selector: nil, attribute: nil, remove: [], case: []}, Map.new(attrs))
  end

  defp run(plan, html \\ @page), do: ParserWorker.run(html, plan, deadline_ms: @deadline)

  test "the limits the app runs with" do
    assert ParserWorker.max_output_bytes() == 4_194_304
    assert ParserWorker.max_memory_bytes() == 536_870_912
    assert ParserWorker.memory_poll_ms() == 50
    assert ParserWorker.address_space_kib() == 4_194_304
    assert ParserWorker.check_deadline_ms() == 30_000
    assert ParserWorker.max_check_workers() == 2
  end

  test "remove takes out only descendants, never the element itself" do
    plan = %{rows: "tr.row", fields: [field("name", selector: "a", remove: ["a", "i"])]}

    assert run(plan) == {:ok, [[{"name", "One  film"}], [{"name", "Two"}]]}
  end

  test "a selector lexbor refuses answers where it sits" do
    assert run(%{rows: "td[border=1]", fields: []}) == {:error, {:refused, :rows}}

    plan = %{rows: "tr", fields: [field("a", selector: "a"), field("b", selector: ~S|[id!="x"]|)]}
    assert run(plan) == {:error, {:refused, {:field, 1}}}

    plan = %{rows: "tr", fields: [field("a", selector: "a", remove: ["b["])]}
    assert run(plan) == {:error, {:refused, {:field, 0}}}

    plan = %{rows: "tr", fields: [field("a", case: ["b", "td:foo"])]}
    assert run(plan) == {:error, {:refused, {:field, 0}}}
  end

  test "a selector the gate refuses answers where it sits without a worker" do
    assert run(%{rows: "tr /* x */", fields: []}) == {:error, {:refused, :rows}}

    plan = %{rows: "tr", fields: [field("a", selector: ~S|a[href=\"x\"]|)]}
    assert run(plan) == {:error, {:refused, {:field, 0}}}
  end

  describe "check_selectors/2" do
    test "answers each selector: ok, the gate's refusal, or refused by lexbor" do
      assert ParserWorker.check_selectors([
               "td b",
               ~S|[id!="x"]|,
               "td /* x */",
               ~S|img[src$=\"x\"]|,
               "td:has()",
               ~S|a[href*="{{ .Config.x }}"]|,
               ~S|td:has(> b:contains("x"))|
             ]) ==
               {:ok,
                [
                  {"td b", :ok},
                  {~S|[id!="x"]|, :refused},
                  {"td /* x */", :comment},
                  {~S|img[src$=\"x\"]|, :escape},
                  {"td:has()", :structure},
                  {~S|a[href*="{{ .Config.x }}"]|, :template},
                  {~S|td:has(> b:contains("x"))|, :ok}
                ]}
    end
  end
end
