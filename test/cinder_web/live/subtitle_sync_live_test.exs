defmodule CinderWeb.SubtitleSyncLiveTest do
  use CinderWeb.ConnCase, async: false

  import Cinder.AccountsFixtures
  import Cinder.CatalogFixtures
  import Phoenix.LiveViewTest

  alias Cinder.Repo
  alias Cinder.Subtitles
  alias Cinder.Subtitles.{Manifest, Sync}
  alias Cinder.Subtitles.SidecarTransaction.Backup

  @moduletag :tmp_dir

  setup :register_and_log_in_admin

  setup %{tmp_dir: tmp} do
    keys = [
      :filesystem,
      :path_policy,
      :movies_library_path,
      :tv_library_path
    ]

    saved = Map.new(keys, &{&1, Application.get_env(:cinder, &1)})
    movies = Path.join(tmp, "movies")
    tv = Path.join(tmp, "tv")
    File.mkdir_p!(movies)
    File.mkdir_p!(tv)
    Application.put_env(:cinder, :filesystem, Cinder.Library.Filesystem.Disk)
    Application.put_env(:cinder, :path_policy, Cinder.Library.PathPolicy)
    Application.put_env(:cinder, :movies_library_path, movies)
    Application.put_env(:cinder, :tv_library_path, tv)

    on_exit(fn ->
      Enum.each(saved, fn
        {key, nil} -> Application.delete_env(:cinder, key)
        {key, value} -> Application.put_env(:cinder, key, value)
      end)
    end)

    %{movies: movies}
  end

  test "admin previews/applies/resets by server ID and raw client paths are rejected", %{
    conn: conn,
    movies: movies
  } do
    video = Path.join(movies, "Movie/Movie.mkv")
    sidecar = Path.rootname(video) <> ".en.srt"
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, String.duplicate("v", 131_072))
    File.write!(sidecar, "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n")
    {:ok, hash} = Subtitles.Moviehash.of_file(video)

    assert :ok =
             Manifest.put(
               video,
               hash,
               "en",
               "opensubtitles_hash",
               sidecar,
               digest(File.read!(sidecar))
             )

    movie =
      %{title: "Movie", status: :available}
      |> movie_fixture()
      |> Ecto.Changeset.change(file_path: video)
      |> Repo.update!()

    [item] = Sync.items({:movie, movie.id})
    {:ok, view, _html} = live(conn, ~p"/subtitle-sync?movie=#{movie.id}")
    render_async(view)
    assert has_element?(view, "#subtitle-sync-items")
    assert has_element?(view, "#subtitle-sync-item-#{item.id}")

    view |> element("#subtitle-sync-item-#{item.id} button", "Adjust") |> render_click()

    view
    |> form("#subtitle-sync-form", %{
      "adjustment" => %{"mode" => "direct", "delay_ms" => "1000", "rate" => "1.0"}
    })
    |> render_change()

    assert has_element?(view, "#subtitle-sync-preview", "1.000 s")

    view
    |> form("#subtitle-sync-form", %{
      "adjustment" => %{"mode" => "direct", "delay_ms" => "1000", "rate" => "1.0"}
    })
    |> render_submit()

    assert File.read!(sidecar) =~ "00:00:02,000"
    {:ok, reset_view, _html} = live(conn, ~p"/subtitle-sync?movie=#{movie.id}")
    render_async(reset_view)
    reset_view |> element("#reset-subtitle-#{item.id}") |> render_click()
    render_async(reset_view)
    assert File.read!(sidecar) =~ "00:00:01,000"

    render_click(view, "select", %{"id" => sidecar})
    refute render(view) =~ sidecar
  end

  test "apply requires a matching preview and unchanged sidecar bytes", %{
    conn: conn,
    movies: movies
  } do
    video = Path.join(movies, "Bound/Bound.mkv")
    sidecar = Path.rootname(video) <> ".en.srt"
    original = "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n"
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, String.duplicate("v", 131_072))
    File.write!(sidecar, original)
    {:ok, hash} = Subtitles.Moviehash.of_file(video)

    assert :ok =
             Manifest.put(
               video,
               hash,
               "en",
               "opensubtitles_hash",
               sidecar,
               digest(original)
             )

    movie =
      %{title: "Bound", status: :available}
      |> movie_fixture()
      |> Ecto.Changeset.change(file_path: video)
      |> Repo.update!()

    [item] = Sync.items({:movie, movie.id})
    {:ok, view, _html} = live(conn, ~p"/subtitle-sync?movie=#{movie.id}")
    render_async(view)
    view |> element("#subtitle-sync-item-#{item.id} button", "Adjust") |> render_click()

    params = %{"adjustment" => %{"mode" => "direct", "delay_ms" => "1000", "rate" => "1.0"}}
    view |> form("#subtitle-sync-form", params) |> render_change()
    external = String.replace(original, "One", "External edit")
    File.write!(sidecar, external)
    view |> form("#subtitle-sync-form", params) |> render_submit()
    assert File.read!(sidecar) == external

    File.write!(sidecar, original)
    view |> form("#subtitle-sync-form", params) |> render_submit()
    assert File.read!(sidecar) == original

    view |> form("#subtitle-sync-form", params) |> render_change()

    changed_params = %{
      "adjustment" => %{"mode" => "direct", "delay_ms" => "2000", "rate" => "1.0"}
    }

    view |> form("#subtitle-sync-form", changed_params) |> render_submit()
    assert File.read!(sidecar) == original
  end

  test "apply reauthorizes the selected item against the current catalog scope", %{
    conn: conn,
    movies: movies
  } do
    video = Path.join(movies, "Moved/Moved.mkv")
    replacement_video = Path.join(movies, "Moved/Replacement.mkv")
    sidecar = Path.rootname(video) <> ".en.srt"
    original = "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n"
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, String.duplicate("v", 131_072))
    File.write!(replacement_video, String.duplicate("r", 131_072))
    File.write!(sidecar, original)
    {:ok, hash} = Subtitles.Moviehash.of_file(video)

    assert :ok =
             Manifest.put(
               video,
               hash,
               "en",
               "opensubtitles_hash",
               sidecar,
               digest(original)
             )

    movie =
      %{title: "Moved", status: :available}
      |> movie_fixture()
      |> Ecto.Changeset.change(file_path: video)
      |> Repo.update!()

    [item] = Sync.items({:movie, movie.id})
    {:ok, view, _html} = live(conn, ~p"/subtitle-sync?movie=#{movie.id}")
    render_async(view)
    view |> element("#subtitle-sync-item-#{item.id} button", "Adjust") |> render_click()

    params = %{"adjustment" => %{"mode" => "direct", "delay_ms" => "1000", "rate" => "1.0"}}
    view |> form("#subtitle-sync-form", params) |> render_change()

    movie |> Ecto.Changeset.change(file_path: replacement_video) |> Repo.update!()
    view |> form("#subtitle-sync-form", params) |> render_submit()

    assert File.read!(sidecar) == original
  end

  test "reset with a missing backup reports failure and retains sync metadata", %{
    conn: conn,
    movies: movies
  } do
    video = Path.join(movies, "MissingBackup/MissingBackup.mkv")
    sidecar = Path.rootname(video) <> ".en.srt"
    File.mkdir_p!(Path.dirname(video))
    File.write!(video, String.duplicate("v", 131_072))
    File.write!(sidecar, "1\n00:00:01,000 --> 00:00:02,000\nOne\n\n")
    {:ok, hash} = Subtitles.Moviehash.of_file(video)

    assert :ok =
             Manifest.put(
               video,
               hash,
               "en",
               "opensubtitles_hash",
               sidecar,
               digest(File.read!(sidecar))
             )

    movie =
      %{title: "Missing Backup", status: :available}
      |> movie_fixture()
      |> Ecto.Changeset.change(file_path: video)
      |> Repo.update!()

    [item] = Sync.items({:movie, movie.id})
    assert {:ok, :corrected, _} = Sync.manual(item, 1_000, 1.0)
    corrected = File.read!(sidecar)
    metadata = Manifest.sync(Manifest.read(video), "en")
    File.rm!(Backup.path(sidecar))

    {:ok, view, _html} = live(conn, ~p"/subtitle-sync?movie=#{movie.id}")
    render_async(view)
    html = view |> element("#reset-subtitle-#{item.id}") |> render_click()

    refute html =~ "Original subtitle restored."
    assert html =~ "Original subtitle could not be restored."
    assert File.read!(sidecar) == corrected
    assert Manifest.sync(Manifest.read(video), "en") == metadata
  end

  test "subtitle sync route is admin-only", %{conn: conn} do
    conn = conn |> recycle() |> log_in_user(user_fixture())
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/subtitle-sync")
  end

  defp digest(content),
    do: content |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
end
