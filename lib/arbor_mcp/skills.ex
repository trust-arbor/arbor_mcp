defmodule Arbor.MCP.Skills do
  @moduledoc """
  Skills over MCP: the `io.modelcontextprotocol/skills` extension.

  A skill is a directory of files, at least a `SKILL.md`, that gives an agent
  instructions for a workflow. The extension lets a server publish skills with
  `skills/list` and `skills/get`, serve each file through `resources/read`,
  and optionally list directories with `resources/directory/read`. It applies
  to MCP `2026-07-28` and later. The specification is the
  [Skills extension](https://github.com/modelcontextprotocol/ext-skills), which
  ArborMCP tracks at its beta revision.

  Reading `SKILL.md` frontmatter needs the optional `:yaml_elixir`
  dependency:

      {:yaml_elixir, "~> 2.12"}

  ## Serving skills

  Load a skill directory and add it to a running server:

      {:ok, skill} = Arbor.MCP.Skills.load("priv/skills/code-review")
      :ok = Arbor.MCP.Server.add_skill(server, skill)

  The server then declares the extension, lists the skill, answers
  `skills/get` for it, serves its files and lists its directories. `load/2`
  reads every file into memory once, so the digests it publishes always match
  the bytes it serves; load the directory again to publish a change.

  `load_all/2` loads every skill under a directory, nested ones included.
  `new/2` builds a skill from file contents held in memory.

  ## Using skills from a client

      {:ok, %{skills: skills}} = Arbor.MCP.Client.list_skills(client)
      {:ok, skill} = Arbor.MCP.Client.get_skill(client, "skill://code-review/SKILL.md")
      {:ok, text} = Arbor.MCP.Client.read_skill_file(client, skill, skill.uri)

  `Arbor.MCP.Client.read_skill_file/4` reads one file and verifies it against
  the skill's manifest with `verify_file/3`, as the specification requires of
  a host before it uses the content.

  ## What the host still owns

  This module covers the protocol and content verification. The embedding
  host owns everything about loading a skill into a model's context: asking
  the user for approval and binding it to the manifest, tagging content with
  the server it came from, keeping skills from different servers apart,
  ignoring `allowed-tools` unless approved, gating code execution, and
  protecting any cache. See the Skills guide.
  """

  alias Arbor.MCP.Skills.{Extension, Frontmatter, Skill}

  @skill_md "SKILL.md"
  @digest_pattern ~r/\Asha256:[0-9a-f]{64}\z/
  @default_exclude [~r{(\A|/)\.git(/|\z)}, ~r{(\A|/)\.DS_Store\z}]

  @mime_types %{
    ".md" => "text/markdown",
    ".markdown" => "text/markdown",
    ".txt" => "text/plain",
    ".json" => "application/json",
    ".yaml" => "application/yaml",
    ".yml" => "application/yaml",
    ".toml" => "application/toml",
    ".xml" => "application/xml",
    ".csv" => "text/csv",
    ".html" => "text/html",
    ".css" => "text/css",
    ".js" => "text/javascript",
    ".mjs" => "text/javascript",
    ".ts" => "text/x-typescript",
    ".py" => "text/x-python",
    ".rb" => "text/x-ruby",
    ".sh" => "text/x-shellscript",
    ".ex" => "text/x-elixir",
    ".exs" => "text/x-elixir",
    ".sql" => "application/sql",
    ".pdf" => "application/pdf",
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".svg" => "image/svg+xml",
    ".webp" => "image/webp"
  }

  @type load_error ::
          Frontmatter.error()
          | :missing_skill_md
          | {:invalid_path, String.t()}
          | {:invalid_prefix, term()}
          | {:invalid_root_uri, term()}
          | {:name_mismatch, String.t(), String.t()}
          | {:too_many_resources, non_neg_integer()}
          | {:too_large, non_neg_integer()}
          | {:symlink, String.t()}
          | {:file_error, String.t(), File.posix()}
          | {:invalid_content, String.t()}

  @type verify_error ::
          {:not_in_manifest, String.t()}
          | {:size_mismatch, String.t(), non_neg_integer(), non_neg_integer()}
          | {:digest_mismatch, String.t()}
          | {:frontmatter_mismatch, [String.t()]}
          | Frontmatter.error()

  @type entry_error ::
          {:invalid_entry, String.t()}
          | Frontmatter.error()
          | {:name_mismatch, String.t(), String.t()}

  @doc "Returns the canonical extension identifier."
  @spec extension_identifier() :: String.t()
  def extension_identifier, do: Extension.identifier()

  @doc """
  Loads the skill in `directory`.

  Every file under the directory becomes part of the skill, including the
  files of any skill nested inside it. The directory must be named after the
  skill, and symbolic links are refused.

  ## Options

    * `:prefix` - path segments before the skill name in its URI, as a
      `/`-separated string or a list. `prefix: "acme/billing"` gives
      `skill://acme/billing/<name>/SKILL.md`.
    * `:root_uri` - the skill directory's full URI, for a scheme other than
      `skill://`. Its last segment must be the skill's name. Replaces
      `:prefix`.
    * `:meta` - a `_meta` object for the entry.
    * `:exclude` - regular expressions matched against each file's path
      relative to the skill; matching files are left out. Defaults to `.git`
      directories and `.DS_Store` files.
    * `:mime_types` - a map from file extension (with the dot) to MIME type,
      checked before the built-in table.
    * `:enforce_limits` - refuse a skill over 512 files or 16 MiB, the limits
      every host supports (default `true`).
  """
  @spec load(Path.t(), keyword()) :: {:ok, Skill.t()} | {:error, load_error()}
  def load(directory, opts \\ []) do
    directory = Path.expand(directory)
    exclude = Keyword.get(opts, :exclude, @default_exclude)

    with {:ok, paths} <- walk(directory, "", exclude),
         {:ok, files} <- read_files(directory, paths),
         {:ok, skill} <- new(files, opts) do
      # The Agent Skills specification requires the directory to carry the
      # skill's name.
      case {Skill.name(skill), Path.basename(directory)} do
        {name, name} -> {:ok, skill}
        {name, other} -> {:error, {:name_mismatch, name, other}}
      end
    end
  end

  @doc "Like `load/2`, but raises `ArgumentError` when the skill is invalid."
  @spec load!(Path.t(), keyword()) :: Skill.t()
  def load!(directory, opts \\ []) do
    case load(directory, opts) do
      {:ok, skill} -> skill
      {:error, reason} -> raise ArgumentError, "invalid skill #{directory}: #{inspect(reason)}"
    end
  end

  @doc """
  Loads every skill under `directory`: each directory that contains a
  `SKILL.md`, at any depth.

  A skill's URI path is its path below `directory`, after any `:prefix`. A
  skill nested in another is returned as its own skill, and its files are
  also part of the enclosing skill. Takes the options of `load/2` except
  `:root_uri`. Skills are returned in URI order.
  """
  @spec load_all(Path.t(), keyword()) :: {:ok, [Skill.t()]} | {:error, {Path.t(), load_error()}}
  def load_all(directory, opts \\ []) do
    directory = Path.expand(directory)
    exclude = Keyword.get(opts, :exclude, @default_exclude)
    opts = Keyword.delete(opts, :root_uri)

    with {:ok, base} <- prefix_segments(Keyword.get(opts, :prefix)),
         {:ok, paths} <- walk(directory, "", exclude) |> tag(directory) do
      paths
      |> Enum.filter(&(Path.basename(&1) == @skill_md))
      |> Enum.map(&(&1 |> Path.dirname() |> Path.split() |> Enum.reject(fn s -> s == "." end)))
      |> Enum.reject(&(&1 == []))
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn segments, {:ok, acc} ->
        skill_dir = Path.join([directory | segments])
        prefix = base ++ Enum.drop(segments, -1)

        case load(skill_dir, Keyword.put(opts, :prefix, prefix)) do
          {:ok, skill} -> {:cont, {:ok, [skill | acc]}}
          {:error, reason} -> {:halt, {:error, {skill_dir, reason}}}
        end
      end)
      |> case do
        {:ok, skills} -> {:ok, skills |> Enum.reverse() |> Enum.sort_by(& &1.uri)}
        error -> error
      end
    else
      {:error, {:invalid_prefix, _prefix} = reason} -> {:error, {directory, reason}}
      error -> error
    end
  end

  @doc """
  Builds a skill from `files`, a map from each file's path relative to the
  skill directory (such as `"SKILL.md"` or `"references/forms.md"`) to its
  content.

  Takes the options of `load/2` except `:exclude`.
  """
  @spec new(%{required(String.t()) => binary()}, keyword()) ::
          {:ok, Skill.t()} | {:error, load_error()}
  def new(files, opts \\ []) when is_map(files) do
    with {:ok, skill_md} <- fetch_skill_md(files),
         {:ok, frontmatter} <- Frontmatter.parse(skill_md),
         {:ok, root} <- root_uri(frontmatter["name"], opts),
         {:ok, built} <- build_files(files, root, Keyword.get(opts, :mime_types, %{})),
         :ok <- check_limits(built, Keyword.get(opts, :enforce_limits, true)) do
      uri = root <> "/" <> @skill_md
      by_uri = Map.new(built, &{&1.uri, &1})

      resources =
        built
        |> Enum.sort_by(&{&1.uri != uri, &1.uri})
        |> Enum.map(&Map.take(&1, [:uri, :digest, :size]))

      {:ok,
       %Skill{
         uri: uri,
         root: root,
         frontmatter: frontmatter,
         resources: resources,
         meta: Keyword.get(opts, :meta),
         files: by_uri
       }}
    end
  end

  @doc """
  Returns the wire form of a skill: the `Skill` entry of `skills/list` and
  `skills/get`.
  """
  @spec entry(Skill.t()) :: map()
  def entry(%Skill{} = skill) do
    resources =
      case skill.resources do
        :dynamic ->
          "dynamic"

        resources ->
          Enum.map(resources, &%{"uri" => &1.uri, "digest" => &1.digest, "size" => &1.size})
      end

    entry = %{"uri" => skill.uri, "frontmatter" => skill.frontmatter, "resources" => resources}
    if is_map(skill.meta), do: Map.put(entry, "_meta", skill.meta), else: entry
  end

  @doc """
  Reads a `Skill` entry received from a server.

  An entry is refused, as the specification requires, when it has no
  `resources`, when `resources` is neither a list of files nor `"dynamic"`,
  when a manifest omits the `SKILL.md` or lists a file outside the skill, or
  when the URI does not end in `/<name>/SKILL.md`.
  """
  @spec parse_entry(term()) :: {:ok, Skill.t()} | {:error, entry_error()}
  def parse_entry(%{"uri" => uri, "frontmatter" => %{} = frontmatter} = entry)
      when is_binary(uri) do
    with {:ok, root} <- entry_root(uri),
         :ok <- Frontmatter.validate(frontmatter),
         :ok <- name_matches(root, frontmatter["name"]),
         {:ok, resources} <- entry_resources(Map.get(entry, "resources"), uri, root) do
      meta = Map.get(entry, "_meta")

      {:ok,
       %Skill{
         uri: uri,
         root: root,
         frontmatter: frontmatter,
         resources: resources,
         meta: if(is_map(meta), do: meta)
       }}
    end
  end

  def parse_entry(_entry), do: {:error, {:invalid_entry, "uri and frontmatter are required"}}

  @doc """
  Checks the two per-skill limits every host supports: 512 resources and
  16 MiB in total. A dynamic skill has nothing to count and passes.
  """
  @spec within_limits?(Skill.t()) :: boolean()
  def within_limits?(%Skill{resources: :dynamic}), do: true

  def within_limits?(%Skill{resources: resources}) do
    length(resources) <= Extension.max_resources() and
      Enum.sum(Enum.map(resources, & &1.size)) <= Extension.max_total_bytes()
  end

  @doc """
  Verifies the bytes read for one of a skill's files against its manifest.

  A file the manifest does not list fails, as does a size or digest that
  differs. For the `SKILL.md` the frontmatter is also parsed and compared with
  the entry's. A dynamic skill has no digests, so only its `SKILL.md`
  frontmatter is checked.

  A match shows the content is what the entry described. It is not a trust
  boundary: digests are unsigned and come from the same server.
  """
  @spec verify_file(Skill.t(), String.t(), binary()) :: :ok | {:error, verify_error()}
  def verify_file(%Skill{resources: :dynamic} = skill, uri, content)
      when is_binary(uri) and is_binary(content) do
    verify_frontmatter(skill, uri, content)
  end

  def verify_file(%Skill{resources: resources} = skill, uri, content)
      when is_binary(uri) and is_binary(content) do
    case Enum.find(resources, &(&1.uri == uri)) do
      nil ->
        {:error, {:not_in_manifest, uri}}

      %{size: size, digest: digest} ->
        actual = byte_size(content)

        cond do
          actual != size -> {:error, {:size_mismatch, uri, size, actual}}
          digest(content) != digest -> {:error, {:digest_mismatch, uri}}
          true -> verify_frontmatter(skill, uri, content)
        end
    end
  end

  @doc "Returns the `sha256:{hex}` digest of `content`, as manifests carry it."
  @spec digest(binary()) :: String.t()
  def digest(content) when is_binary(content),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower)

  @doc """
  Resolves a relative reference in a skill, such as `references/GUIDE.md`,
  against the skill's root.

  Returns `:error` for a reference that is absolute, has a scheme, or leaves
  the skill's directory.
  """
  @spec resolve(Skill.t(), String.t()) :: {:ok, String.t()} | :error
  def resolve(%Skill{root: root}, reference) when is_binary(reference) do
    with false <- String.starts_with?(reference, "/"),
         false <- String.contains?(reference, ["://", "\\", "?", "#"]),
         {:ok, segments} <- relative_segments(String.split(reference, "/"), []) do
      {:ok, Enum.join([root | segments], "/")}
    else
      _other -> :error
    end
  end

  defp relative_segments([], [_ | _] = acc), do: {:ok, Enum.reverse(acc)}
  defp relative_segments([], []), do: :error
  defp relative_segments(["." | rest], acc), do: relative_segments(rest, acc)
  defp relative_segments(["" | _rest], _acc), do: :error
  defp relative_segments([".." | _rest], []), do: :error
  defp relative_segments([".." | rest], [_ | acc]), do: relative_segments(rest, acc)
  defp relative_segments([segment | rest], acc), do: relative_segments(rest, [segment | acc])

  defp verify_frontmatter(%Skill{uri: uri, frontmatter: expected}, uri, content) do
    with {:ok, actual} <- Frontmatter.parse(content) do
      Frontmatter.compare(expected, actual)
    end
  end

  defp verify_frontmatter(_skill, _uri, _content), do: :ok

  # Entries

  defp entry_root(uri) do
    suffix = "/" <> @skill_md

    if String.ends_with?(uri, suffix) and byte_size(uri) > byte_size(suffix) do
      {:ok, binary_part(uri, 0, byte_size(uri) - byte_size(suffix))}
    else
      {:error, {:invalid_entry, "uri must be the URI of a SKILL.md"}}
    end
  end

  defp name_matches(root, name) do
    last = root |> String.split("/") |> List.last()
    if last == name, do: :ok, else: {:error, {:name_mismatch, name, last}}
  end

  defp entry_resources("dynamic", _uri, _root), do: {:ok, :dynamic}

  defp entry_resources(resources, uri, root) when is_list(resources) do
    parsed = Enum.map(resources, &entry_resource(&1, root))
    uris = for %{uri: listed} <- parsed, do: listed

    cond do
      Enum.any?(parsed, &(&1 == :error)) ->
        {:error, {:invalid_entry, "resources must list uri, digest and size within the skill"}}

      uri not in uris ->
        {:error, {:invalid_entry, "resources must list the SKILL.md"}}

      length(Enum.uniq(uris)) != length(uris) ->
        {:error, {:invalid_entry, "resources lists a file more than once"}}

      true ->
        {:ok, parsed}
    end
  end

  defp entry_resources(_resources, _uri, _root),
    do: {:error, {:invalid_entry, ~s(resources must be a list or "dynamic")}}

  defp entry_resource(%{"uri" => uri, "digest" => digest, "size" => size}, root)
       when is_binary(uri) and is_binary(digest) and is_integer(size) and size >= 0 do
    if String.starts_with?(uri, root <> "/") and Regex.match?(@digest_pattern, digest),
      do: %{uri: uri, digest: digest, size: size},
      else: :error
  end

  defp entry_resource(_resource, _root), do: :error

  # Building

  defp fetch_skill_md(files) do
    case Map.fetch(files, @skill_md) do
      {:ok, content} when is_binary(content) -> {:ok, content}
      _missing -> {:error, :missing_skill_md}
    end
  end

  defp root_uri(name, opts) do
    case Keyword.get(opts, :root_uri) do
      nil ->
        with {:ok, prefix} <- prefix_segments(Keyword.get(opts, :prefix)) do
          {:ok, "skill://" <> Enum.join(prefix ++ [name], "/")}
        end

      root when is_binary(root) ->
        last = root |> String.split("/") |> List.last()

        cond do
          not Regex.match?(~r{\A[a-zA-Z][a-zA-Z0-9+.-]*://[^/?#\s]+(/[^/?#\s]+)*\z}, root) ->
            {:error, {:invalid_root_uri, root}}

          last != name ->
            {:error, {:name_mismatch, name, last}}

          true ->
            {:ok, root}
        end

      other ->
        {:error, {:invalid_root_uri, other}}
    end
  end

  defp prefix_segments(nil), do: {:ok, []}
  defp prefix_segments(""), do: {:ok, []}

  defp prefix_segments(prefix) when is_binary(prefix),
    do: prefix_segments(String.split(prefix, "/"))

  defp prefix_segments(segments) when is_list(segments) do
    if Enum.all?(segments, &(is_binary(&1) and Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, &1))) and
         "." not in segments and ".." not in segments,
       do: {:ok, segments},
       else: {:error, {:invalid_prefix, segments}}
  end

  defp prefix_segments(other), do: {:error, {:invalid_prefix, other}}

  defp build_files(files, root, mime_types) do
    Enum.reduce_while(files, {:ok, []}, fn {path, content}, {:ok, acc} ->
      with {:ok, segments} <- path_segments(path),
           true <- is_binary(content) || {:error, {:invalid_content, path}} do
        encoded =
          Enum.map_join(segments, "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

        file = %{
          uri: root <> "/" <> encoded,
          path: path,
          mime_type: mime_type(path, mime_types),
          digest: digest(content),
          size: byte_size(content),
          content: content
        }

        {:cont, {:ok, [file | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp path_segments(path) when is_binary(path) do
    segments = String.split(path, "/")

    if String.valid?(path) and path != "" and not String.contains?(path, ["\\", <<0>>]) and
         Enum.all?(segments, &(&1 not in ["", ".", ".."])),
       do: {:ok, segments},
       else: {:error, {:invalid_path, path}}
  end

  defp path_segments(path), do: {:error, {:invalid_path, inspect(path)}}

  defp mime_type(path, overrides) do
    extension = path |> Path.extname() |> String.downcase()

    Map.get(overrides, extension) || Map.get(@mime_types, extension) ||
      "application/octet-stream"
  end

  defp check_limits(_files, false), do: :ok

  defp check_limits(files, _enforce) do
    count = length(files)
    total = files |> Enum.map(& &1.size) |> Enum.sum()

    cond do
      count > Extension.max_resources() -> {:error, {:too_many_resources, count}}
      total > Extension.max_total_bytes() -> {:error, {:too_large, total}}
      true -> :ok
    end
  end

  # Reading a directory

  defp tag({:ok, _paths} = ok, _directory), do: ok
  defp tag({:error, reason}, directory), do: {:error, {directory, reason}}

  defp walk(directory, relative, exclude) do
    absolute = if relative == "", do: directory, else: Path.join(directory, relative)

    case File.ls(absolute) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.reduce_while({:ok, []}, fn name, {:ok, acc} ->
          path = if relative == "", do: name, else: relative <> "/" <> name

          case walk_entry(directory, path, exclude) do
            {:ok, paths} -> {:cont, {:ok, acc ++ paths}}
            error -> {:halt, error}
          end
        end)

      {:error, reason} ->
        {:error, {:file_error, absolute, reason}}
    end
  end

  defp walk_entry(directory, path, exclude) do
    absolute = Path.join(directory, path)

    if Enum.any?(exclude, &Regex.match?(&1, path)) do
      {:ok, []}
    else
      case File.lstat(absolute) do
        {:ok, %File.Stat{type: :directory}} -> walk(directory, path, exclude)
        {:ok, %File.Stat{type: :regular}} -> {:ok, [path]}
        {:ok, %File.Stat{type: :symlink}} -> {:error, {:symlink, path}}
        {:ok, %File.Stat{}} -> {:error, {:invalid_path, path}}
        {:error, reason} -> {:error, {:file_error, absolute, reason}}
      end
    end
  end

  defp read_files(directory, paths) do
    Enum.reduce_while(paths, {:ok, %{}}, fn path, {:ok, acc} ->
      absolute = Path.join(directory, path)

      case File.read(absolute) do
        {:ok, content} -> {:cont, {:ok, Map.put(acc, path, content)}}
        {:error, reason} -> {:halt, {:error, {:file_error, absolute, reason}}}
      end
    end)
  end
end
