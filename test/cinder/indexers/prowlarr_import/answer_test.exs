defmodule Cinder.Indexers.ProwlarrImport.AnswerTest do
  # The strict reader of Prowlarr's three answers (#1673): an answer of a shape it does not know
  # is refused as a whole, never read as fewer indexers.
  use ExUnit.Case, async: true

  import Cinder.ProwlarrApiFixtures

  alias Cinder.Indexers.ProwlarrImport.Answer

  describe "indexers/1" do
    for name <- ~w(baseUrl apiPath apiKey additionalParameters) do
      @name name

      test "a Newznab or Torznab indexer without the #{name} field refuses the answer, alone or beside a valid one" do
        for indexer <- [newznab(2), torznab(2)] do
          missing =
            Map.update!(indexer, "fields", &Enum.reject(&1, fn f -> f["name"] == @name end))

          assert {:error, :unexpected_response} = Answer.indexers([missing])
          assert {:error, :unexpected_response} = Answer.indexers([newznab(1), missing])
          assert {:error, :unexpected_response} = Answer.indexers([missing, torznab(3)])
        end
      end

      test "a #{name} value that is not text refuses the answer" do
        for value <- [3, true, ["x"], %{"x" => 1}] do
          wrong =
            Map.update!(newznab(1), "fields", fn fields ->
              Enum.map(fields, fn
                %{"name" => @name} = f -> Map.put(f, "value", value)
                f -> f
              end)
            end)

          assert {value, {:error, :unexpected_response}} == {value, Answer.indexers([wrong])}
        end
      end
    end
  end

  describe "proxies/1" do
    test "a wrong type or a body that is not a list refuses the answer" do
      for body <- [
            nil,
            %{},
            [proxy(1, "Http", [1]) |> Map.put("id", "1")],
            [proxy(1, "Http", [1]) |> Map.put("implementation", nil)],
            [proxy(1, "Http", ["1"])],
            [proxy(1, "Http", nil)],
            [nil]
          ] do
        assert {body, {:error, :unexpected_response}} == {body, Answer.proxies(body)}
      end
    end
  end

  # docs/agents/testing.md: an untrusted reader never raises. Each slot of a full fixture of each
  # answer gets each of seven wrong shapes in turn; every read answers, and a shape that cannot
  # be the slot's refuses the answer.
  @shapes [nil, "x", ["x"], [nil], [%{}], %{}, %{"a" => nil}]

  describe "every slot, seven wrong shapes" do
    # #2068: a starved CI runner can stretch this sweep past ExUnit's 60 s default while each
    # read still finishes. A hung read still fails the test at 300 s, outside trace mode.
    @tag timeout: 300_000
    test "no read raises" do
      full_indexers = [
        newznab(1, additional_parameters: "&cat=2000")
        |> put_value("baseSettings.queryLimit", 100),
        torznab(2, tags: [1])
        |> Map.update!("fields", &(&1 ++ [field("torrentBaseSettings.seedRatio", 1.5)])),
        cardigann(3, "nyaasi"),
        csharp(4, "BroadcastheNet")
      ]

      cases =
        for(
          {reader, body} <- [
            {&Answer.indexers/1, full_indexers},
            {&Answer.proxies/1, [proxy(1, "FlareSolverr", [1]), proxy(2, "Http", [2, 3])]},
            {&Answer.global_proxy/1, host(true)}
          ],
          path <- slot_paths(body, []),
          value <- @shapes,
          do: {reader, body, path, value}
        )

      raised =
        cases
        |> Task.async_stream(
          fn {reader, body, path, value} ->
            try do
              case reader.(put_in(body, path, value)) do
                {:ok, _read} -> nil
                {:error, :unexpected_response} -> nil
                other -> {path, value, {:answered, other}}
              end
            rescue
              error -> {path, value, Exception.message(error)}
            end
          end,
          timeout: :infinity
        )
        |> Enum.flat_map(fn {:ok, result} -> List.wrap(result) end)

      assert length(cases) > 1_000
      assert raised == []
    end
  end

  defp slot_paths(map, path) when is_map(map) do
    Enum.flat_map(map, fn {key, value} -> [path ++ [key] | slot_paths(value, path ++ [key])] end)
  end

  defp slot_paths(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} ->
      at = path ++ [Access.at(index)]
      [at | slot_paths(value, at)]
    end)
  end

  defp slot_paths(_value, _path), do: []

  defp put_value(indexer, name, value) do
    Map.update!(indexer, "fields", fn fields ->
      Enum.map(fields, fn
        %{"name" => ^name} = f -> Map.put(f, "value", value)
        f -> f
      end)
    end)
  end
end
