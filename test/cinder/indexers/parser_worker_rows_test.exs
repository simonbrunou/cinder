defmodule Cinder.Indexers.ParserWorkerRowsTest do
  # `dateheaders` in the real worker (#1679): a date header selector the gate refuses.
  use ExUnit.Case, async: true

  alias Cinder.Indexers.ParserWorker

  @deadline 30_000

  defp field(name, attrs \\ []) do
    Map.merge(%{name: name, selector: nil, attribute: nil, remove: [], case: []}, Map.new(attrs))
  end

  defp header(attrs),
    do: Map.merge(%{selector: nil, attribute: nil, remove: [], case: []}, Map.new(attrs))

  defp run(plan, html), do: ParserWorker.run(html, plan, deadline_ms: @deadline)

  defp table(rows), do: "<html><body><table>" <> Enum.join(rows) <> "</table></body></html>"

  defp dated do
    table([
      ~s(<tr class="r"><td class="t">Before</td></tr>),
      ~s(<tr class="h"><td colspan="2"><b>Monday 2026-11-23</b></td></tr>),
      ~s(<tr class="r"><td class="t">One</td></tr>),
      ~s(<tr class="r"><td class="t">Two</td></tr>),
      ~s(<tr class="h"><td colspan="2"><b>Tuesday 2026-11-24</b></td></tr>),
      ~s(<tr class="r"><td class="t">Three</td></tr>)
    ])
  end

  describe "dateheaders" do
    test "a date header selector the gate refuses is refused as the date header's" do
      plan = %{rows: "tr", fields: [field("t")], dateheader: header(selector: "b:nope(")}
      assert run(plan, dated()) == {:error, {:refused, :dateheader}}
    end
  end
end
