defmodule Cinder.Acquisition.IndexerSource.Native.IndexerCaptchasTest do
  # The captcha session table (#1681): its 5-minute expiry, the scoped ciphertext, and a store for
  # an indexer that is gone. Every expected time is a literal.
  use Cinder.DataCase, async: true

  import Ecto.Query

  alias Cinder.Acquisition.Indexer.Cardigann.Jar
  alias Cinder.Acquisition.IndexerSource.Native.{IndexerCaptchas, IndexerCookies}
  alias Cinder.Indexers
  alias Cinder.Repo
  alias Cinder.SecretCodec

  @now ~U[2026-11-27 12:00:00.000000Z]
  @binding %{address: "https://site.test/", blob_sha: "sha-1"}

  defp indexer! do
    attrs = %{
      name: "Captcha #{System.unique_integer([:positive])}",
      type: :newznab,
      base_url: "https://indexer.example",
      api_path: "/api"
    }

    {:ok, row} = Indexers.create(nil, attrs, %{"api_key" => "nzb-key-0123456789"})
    row
  end

  defp session(cookie \\ "landing-cookie-1") do
    %{
      binding: @binding,
      jar: Jar.put_string(Jar.new(), URI.parse("https://site.test/"), "sid=#{cookie}"),
      landing: "https://site.test/login.php",
      form: %{"action" => "/takelogin.php", "kept" => [["tok", "t0k3n"]]}
    }
  end

  defp row(id), do: Repo.get(IndexerCaptchas, id)

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  test "a session lives 5 minutes after its load" do
    indexer = indexer!()
    assert {:ok, token} = IndexerCaptchas.store(indexer.id, session(), @now)

    assert IndexerCaptchas.lifetime_seconds() == 300
    assert row(indexer.id).expires_at == ~U[2026-11-27 12:05:00.000000Z]

    assert IndexerCaptchas.live?(indexer.id, token, @binding, ~U[2026-11-27 12:04:59.999999Z])
    refute IndexerCaptchas.live?(indexer.id, token, @binding, ~U[2026-11-27 12:05:00.000000Z])

    assert IndexerCaptchas.take(indexer.id, token, @binding, ~U[2026-11-27 12:05:00.000000Z]) ==
             :miss

    # An expired row is gone once a take found it.
    assert row(indexer.id) == nil
  end

  test "a cookie row's ciphertext does not read as a captcha session" do
    indexer = indexer!()
    {:ok, token} = IndexerCaptchas.store(indexer.id, session(), @now)
    jar = Jar.put_string(Jar.new(), URI.parse("https://site.test/"), "sid=x")
    :written = IndexerCookies.store_login(indexer, jar, @now)

    Repo.update_all(
      from(c in IndexerCaptchas, where: c.configured_indexer_id == ^indexer.id),
      set: [ciphertext: Repo.get(IndexerCookies, indexer.id).ciphertext]
    )

    assert IndexerCaptchas.take(indexer.id, token, @binding, at(1)) == :miss
  end

  test "the stored ciphertext holds no cookie value, and names its scope and indexer" do
    indexer = indexer!()
    {:ok, _token} = IndexerCaptchas.store(indexer.id, session("cookie-value-1234"), @now)

    ciphertext = row(indexer.id).ciphertext
    refute ciphertext =~ "cookie-value-1234"
    refute inspect(row(indexer.id)) =~ ciphertext

    {:ok, json} = SecretCodec.decode(ciphertext)

    assert %{"scope" => "indexer_cookies", "kind" => "captcha", "id" => id} = Jason.decode!(json)
    assert id == indexer.id
  end

  test "a store for an indexer that is gone writes nothing" do
    indexer = indexer!()
    :ok = Indexers.delete(nil, indexer.id, indexer.lock_version)
    assert IndexerCaptchas.store(indexer.id, session(), @now) == :refused
    assert row(indexer.id) == nil
  end
end
