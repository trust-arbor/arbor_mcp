defmodule Arbor.MCP.Skills.Skill do
  @moduledoc """
  One skill of the MCP Skills extension: its `SKILL.md` URI, frontmatter and
  file manifest.

  A server builds skills with `Arbor.MCP.Skills.load/2` or
  `Arbor.MCP.Skills.new/2`, which keep each file's bytes in `:files`. A
  client gets them from `Arbor.MCP.Client.list_skills/2` and
  `Arbor.MCP.Client.get_skill/3`, with `:files` empty.

  ## Fields

    * `:uri` - URI of the skill's `SKILL.md`. With the server it came from,
      this identifies the skill; `name` is only a label.
    * `:root` - URI of the skill's directory: `:uri` without `/SKILL.md`.
    * `:frontmatter` - the `SKILL.md` frontmatter as a string-keyed map.
    * `:resources` - the complete manifest, a list of
      `%{uri: uri, digest: "sha256:...", size: bytes}` with `SKILL.md` first,
      or `:dynamic` when the server publishes no digests.
    * `:meta` - the entry's `_meta` object, or `nil`.
    * `:files` - on a server, `%{uri => file}` for every file served.
  """

  @enforce_keys [:uri, :root, :frontmatter, :resources]
  defstruct [:uri, :root, :frontmatter, :resources, :meta, files: %{}]

  @type resource :: %{uri: String.t(), digest: String.t(), size: non_neg_integer()}

  @type file :: %{
          uri: String.t(),
          path: String.t(),
          mime_type: String.t(),
          digest: String.t(),
          size: non_neg_integer(),
          content: binary()
        }

  @type t :: %__MODULE__{
          uri: String.t(),
          root: String.t(),
          frontmatter: %{required(String.t()) => term()},
          resources: [resource()] | :dynamic,
          meta: map() | nil,
          files: %{optional(String.t()) => file()}
        }

  @doc "Returns the skill's name, the `name` field of its frontmatter."
  @spec name(t()) :: String.t()
  def name(%__MODULE__{frontmatter: %{"name" => name}}), do: name

  @doc "Returns the skill's description from its frontmatter."
  @spec description(t()) :: String.t()
  def description(%__MODULE__{frontmatter: %{"description" => description}}), do: description

  @doc """
  Returns whether the skill publishes no manifest: its entry carries
  `"resources": "dynamic"`.
  """
  @spec dynamic?(t()) :: boolean()
  def dynamic?(%__MODULE__{resources: resources}), do: resources == :dynamic
end
