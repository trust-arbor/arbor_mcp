defmodule Arbor.MCP.Skills.Wire do
  @moduledoc false

  # Wire forms the server builds for the Skills extension: entries, file
  # contents, directory children and the cursors of its own pagination.

  alias Arbor.MCP.Skills
  alias Arbor.MCP.Skills.{Extension, Skill}

  @doc false
  # A handler may return a %Skill{} or an entry map it built itself. The
  # map's keys become strings here, so the frontmatter's own keys are not
  # later rewritten as protocol fields.
  def entry(%Skill{} = skill), do: Skills.entry(skill)
  def entry(%{} = entry), do: stringify(entry)
  def entry(entry), do: entry

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  @doc false
  # Valid UTF-8 travels as text: its JSON form decodes to the same bytes the
  # manifest's digest covers. Anything else is a blob.
  def contents(%{uri: uri, mime_type: mime_type, content: content}) do
    if String.valid?(content),
      do: %{"uri" => uri, "mimeType" => mime_type, "text" => content},
      else: %{"uri" => uri, "mimeType" => mime_type, "blob" => Base.encode64(content)}
  end

  @doc false
  def child({uri, :directory}),
    do: %{"uri" => uri, "name" => name(uri), "mimeType" => Extension.directory_mime_type()}

  def child({uri, mime_type}), do: %{"uri" => uri, "name" => name(uri), "mimeType" => mime_type}

  defp name(uri), do: uri |> String.split("/") |> List.last() |> URI.decode()

  @doc false
  # One page of a directory's children, which are sorted by URI, and the
  # cursor for the next page.
  def children_page(children, after_uri, limit) do
    remaining =
      if after_uri,
        do: Enum.drop_while(children, fn {uri, _} -> uri <= after_uri end),
        else: children

    case Enum.split(remaining, limit) do
      {page, []} -> {page, nil}
      {page, _more} -> {page, page |> List.last() |> elem(0)}
    end
  end

  @doc false
  def encode_cursor(_kind, nil), do: nil

  def encode_cursor(kind, position),
    do: Base.url_encode64("arbor-#{kind}:#{position}", padding: false)

  @doc false
  # {:ok, nil} for no cursor, {:ok, position} for a cursor this server issued
  # for `kind`, :error for anything else.
  def decode_cursor(_kind, nil), do: {:ok, nil}

  def decode_cursor(kind, cursor) when is_binary(cursor) do
    prefix = "arbor-#{kind}:"

    with {:ok, decoded} <- Base.url_decode64(cursor, padding: false),
         true <- String.starts_with?(decoded, prefix) do
      position = binary_part(decoded, byte_size(prefix), byte_size(decoded) - byte_size(prefix))
      cursor_position(kind, position)
    else
      _invalid -> :error
    end
  end

  def decode_cursor(_kind, _cursor), do: :error

  defp cursor_position(:skills, "start"), do: {:ok, :start}

  defp cursor_position(:skills, position) do
    case Integer.parse(position) do
      {seq, ""} -> {:ok, seq}
      _invalid -> :error
    end
  end

  defp cursor_position(:directory, ""), do: :error
  defp cursor_position(:directory, position), do: {:ok, position}
end
