defmodule Cinder.Acquisition.Indexer.Newznab.XML do
  @moduledoc """
  Reads a Newznab or Torznab answer body, an untrusted document, as XML: the `t=caps` answer
  here (`Cinder.Acquisition.Indexer.Newznab.Caps`), and the search answers of #1653.

  `parse/1` answers `{:ok, element}` in `Saxy.SimpleForm`'s shape (`{name, attributes,
  children}`) or `{:error, :bad_response}`, and never raises.

  ## No document type declaration

  Saxy skips a document type declaration without a word and parses the rest, so the refusal is
  this module's own: a body that holds `<!DOCTYPE` is refused before Saxy reads a byte of it.
  That also refuses the text inside a comment or a CDATA section, which no Newznab answer needs.
  Saxy refuses any other spelling of the declaration, such as `<!doctype`, and an entity
  declaration outside one, as malformed. No declared entity is ever expanded: Saxy expands only
  character references and the five predefined entities, and keeps any other entity reference
  as its text (`expand_entity: :keep`).

  ## The XML declaration's encoding

  Saxy reads UTF-8 alone and refuses a document whose XML declaration names any other
  `encoding`. `declared_encoding/1` reads that name and `declare_utf8/1` rewrites it to `UTF-8`,
  for a caller that has decoded the body itself: `Cinder.Acquisition.Indexer.NewznabAnswer` and
  `Cinder.Acquisition.Indexer.Cardigann.XmlRows`. Both read the declaration as one pattern on
  bytes, so a body that is not UTF-8 never raises: an optional UTF-8 byte order mark and blank
  space at the start of the body, `<?xml`, a blank, any bytes but `>`, then `encoding`, blanks
  allowed around `=`, and the value in double or single quotes. Only the body's first 1,024 bytes
  are read, so the pattern costs the same on a 4 MiB body: a declaration whose closing quote sits
  past them is not read, and the body is parsed as it is. Saxy refuses a byte order mark or blank
  space before `<?xml`, so a body that opens with either and then an XML declaration never
  parses, whatever that declaration names.
  """

  @type element :: {String.t(), [{String.t(), String.t()}], [element() | String.t()]}

  @declaration "<!DOCTYPE"
  @prolog ~r/\A((?:\xEF\xBB\xBF)?\s*<\?xml\s[^>]*?\bencoding\s*=\s*)(["'])([^"']*)\2/
  @prolog_bytes 1024

  @doc "Parses `body` as one XML document; see the moduledoc."
  @spec parse(term()) :: {:ok, element()} | {:error, :bad_response}
  def parse(body) when is_binary(body) do
    if String.contains?(body, @declaration),
      do: {:error, :bad_response},
      else: simple_form(body)
  end

  def parse(_body), do: {:error, :bad_response}

  # Saxy answers a malformed document with an error; the rescue keeps any raise on input it did
  # not expect from crashing the search.
  defp simple_form(body) do
    case Saxy.SimpleForm.parse_string(body, expand_entity: :keep) do
      {:ok, {name, attributes, children}} -> {:ok, {name, attributes, children}}
      _error -> {:error, :bad_response}
    end
  rescue
    _exception -> {:error, :bad_response}
  end

  @doc """
  The name of `body`'s root element, read as far as its start tag and no further, beside the
  bytes after that start tag: `{:ok, name, rest}` or `{:error, :bad_response}`. A body that holds
  `<!DOCTYPE` or `<!ENTITY` anywhere is refused before Saxy reads it, so `rest`, which Saxy never
  reads, holds neither. Anything before the start tag must parse.
  `Cinder.Download.Client.DownloadCheck` recognises an NZB by it (#1658) and searches `rest` for
  the root's end tag (#1763).
  """
  @spec root(term()) :: {:ok, String.t(), binary()} | {:error, :bad_response}
  def root(body) when is_binary(body) do
    if String.contains?(body, [@declaration, "<!ENTITY"]),
      do: {:error, :bad_response},
      else: stream_root(body)
  end

  def root(_body), do: {:error, :bad_response}

  @doc "The `encoding` value of the XML declaration that opens `body`, or nil; see the moduledoc."
  @spec declared_encoding(binary()) :: String.t() | nil
  def declared_encoding(body) when is_binary(body) do
    case Regex.run(@prolog, prolog_head(body), capture: :all_but_first) do
      [_head, _quote, name] -> name
      nil -> nil
    end
  end

  @doc """
  `text` with the `encoding` value of the XML declaration that opens it rewritten to `UTF-8`,
  and whole when it has none; see the moduledoc.
  """
  @spec declare_utf8(binary()) :: binary()
  def declare_utf8(text) when is_binary(text) do
    head = prolog_head(text)
    rest = binary_part(text, byte_size(head), byte_size(text) - byte_size(head))
    Regex.replace(@prolog, head, "\\1\\2UTF-8\\2", global: false) <> rest
  end

  # The bytes the declaration is read from; see the moduledoc.
  defp prolog_head(body), do: binary_part(body, 0, min(byte_size(body), @prolog_bytes))

  defp stream_root(body) do
    case Saxy.parse_string(body, __MODULE__.RootHandler, nil, expand_entity: :keep) do
      {:halt, name, rest} when is_binary(name) -> {:ok, name, rest}
      _error -> {:error, :bad_response}
    end
  rescue
    _exception -> {:error, :bad_response}
  end

  @doc "The child elements of `element`, its text left out."
  @spec elements(element()) :: [element()]
  def elements({_name, _attributes, children}), do: for({_, _, _} = child <- children, do: child)

  @doc "The first child element of `element` named `name`, or nil."
  @spec child(element(), String.t()) :: element() | nil
  def child(element, name),
    do: Enum.find(elements(element), &match?({^name, _attributes, _children}, &1))

  @doc "The value of `element`'s attribute `name`, or nil."
  @spec attribute(element(), String.t()) :: String.t() | nil
  def attribute({_name, attributes, _children}, name) do
    case List.keyfind(attributes, name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  @max_digits 18

  @doc """
  `text`, trimmed, as a non-negative integer of at most 18 digits, else nil. A longer number is
  none, so no digit run is converted whole: past the BEAM's integer limit `Integer.parse/1`
  raises.
  """
  @spec integer(term()) :: non_neg_integer() | nil
  def integer(text) when is_binary(text) do
    text = String.trim(text)

    with true <- byte_size(text) <= @max_digits + 1,
         {value, ""} when value >= 0 and value < 1_000_000_000_000_000_000 <- Integer.parse(text) do
      value
    else
      _invalid -> nil
    end
  end

  def integer(_text), do: nil
end
