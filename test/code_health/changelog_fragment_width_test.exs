defmodule Cinder.CodeHealth.ChangelogFragmentWidthTest do
  # changelog.d/README.md wraps every fragment line at 100 columns. On #2130 a commit pushed a
  # fragment with a 137-column line: `Cinder.Changelog.check/1` reads headings and entries, and no
  # check read a width (#2198). This fence fails each line of a `changelog.d/*.md` file that holds
  # more than 100 characters (`String.length/1`), a link or code line included. It skips
  # changelog.d/README.md and reads no other Markdown file.
  use Cinder.CodeHealthCase, async: true

  @max_columns 100

  test "no changelog.d/ fragment line is wider than #{@max_columns} columns" do
    wide = wide_lines("changelog.d")

    assert wide == [],
           "wrap these at #{@max_columns} columns (changelog.d/README.md):\n  " <>
             Enum.join(wide, "\n  ")
  end

  @tag :tmp_dir
  test "the scan names each line over 100 characters with its length and skips the README",
       %{tmp_dir: dir} do
    # "é" is two bytes and one character.
    [fits, wide, wider] = for n <- [100, 101, 137], do: String.duplicate("é", n)

    File.write!(Path.join(dir, "README.md"), wide)
    File.write!(Path.join(dir, "1-lf.md"), Enum.join(["### Fixed", fits, wide, fits], "\n"))
    File.write!(Path.join(dir, "2-crlf.md"), fits <> "\r\n" <> wider <> "\r\n")

    assert wide_lines(dir) == [
             "#{dir}/1-lf.md:3 (101 columns)",
             "#{dir}/2-crlf.md:2 (137 columns)"
           ]
  end

  defp wide_lines(dir) do
    for path <- Path.wildcard("#{dir}/*.md"),
        Path.basename(path) != "README.md",
        {line, number} <-
          path |> File.read!() |> String.split(["\r\n", "\n"]) |> Enum.with_index(1),
        columns = String.length(line),
        columns > @max_columns,
        do: "#{path}:#{number} (#{columns} columns)"
  end
end
