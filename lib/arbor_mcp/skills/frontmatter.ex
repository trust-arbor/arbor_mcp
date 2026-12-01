defmodule Arbor.MCP.Skills.Frontmatter do
  @moduledoc """
  Parses and validates the YAML frontmatter of a `SKILL.md`.

  The Skills extension publishes a skill's frontmatter as a JSON object and
  requires hosts to compare it, field by field, with the frontmatter of the
  `SKILL.md` they fetch. Both sides therefore parse the same way: this module
  reads the YAML block with the YAML 1.2 core schema and rejects values JSON
  cannot carry.

  A `SKILL.md` comes from a server the host may not trust, so the block is
  read strictly. It is refused when it is over 64 KiB, uses anchors or
  aliases, repeats a key, or has a key that is not a string.

  Parsing needs the optional `:yamerl` dependency, which `:yaml_elixir` also
  brings in. Without it, `parse/1` returns `{:error, :yaml_unavailable}`.
  """

  @compile {:no_warn_undefined, [:yamerl_constr, :yamerl_parser]}

  @max_bytes 65_536
  # Only the seven types of the YAML 1.2 core schema, by their tags.
  @tag_prefix ~c"tag:yaml.org,2002:"
  @yamerl_options [
    :str_node_as_binary,
    detailed_constr: true,
    keep_duplicate_keys: true,
    schema: :core
  ]

  @max_name_length 64
  @max_description_length 1024
  @name_pattern ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  @type t :: %{required(String.t()) => term()}
  @type error ::
          :yaml_unavailable
          | :invalid_utf8
          | :missing_frontmatter
          | :unterminated_frontmatter
          | :frontmatter_too_large
          | :yaml_alias_not_allowed
          | {:invalid_yaml, String.t()}
          | :frontmatter_not_a_mapping
          | {:unsupported_value, [String.t()]}
          | {:unsupported_key, [String.t()]}
          | {:duplicate_key, [String.t()]}
          | {:missing_field, String.t()}
          | {:invalid_name, term()}
          | {:invalid_description, term()}

  @doc """
  Parses the frontmatter of a `SKILL.md` and checks the `name` and
  `description` fields the Agent Skills specification requires.

  Every other field passes through unchanged.
  """
  @spec parse(binary()) :: {:ok, t()} | {:error, error()}
  def parse(skill_md) when is_binary(skill_md) do
    with true <- String.valid?(skill_md) || {:error, :invalid_utf8},
         {:ok, yaml} <- split(skill_md),
         {:ok, frontmatter} <- read_yaml(yaml),
         :ok <- validate(frontmatter) do
      {:ok, frontmatter}
    end
  end

  @doc """
  Checks the fields the Agent Skills specification requires of every skill.

  `name` is 1 to 64 lowercase letters, digits and single hyphens, with no
  hyphen first or last. `description` is 1 to 1,024 characters.
  """
  @spec validate(term()) :: :ok | {:error, error()}
  def validate(%{} = frontmatter) do
    with {:ok, name} <- fetch(frontmatter, "name"),
         :ok <- validate_name(name),
         {:ok, description} <- fetch(frontmatter, "description") do
      validate_description(description)
    end
  end

  def validate(_frontmatter), do: {:error, :frontmatter_not_a_mapping}

  @doc "Returns whether `name` satisfies the Agent Skills naming rules."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: validate_name(name) == :ok

  @doc """
  Compares two frontmatter objects field by field.

  Returns `:ok`, or the sorted list of top-level fields that differ, are
  missing from one side, or are present only on one side.
  """
  @spec compare(map(), map()) :: :ok | {:error, {:frontmatter_mismatch, [String.t()]}}
  def compare(%{} = left, %{} = right) do
    left = stringify(left)
    right = stringify(right)

    differing =
      (Map.keys(left) ++ Map.keys(right))
      |> Enum.uniq()
      |> Enum.reject(&(Map.fetch(left, &1) == Map.fetch(right, &1)))
      |> Enum.sort()

    if differing == [], do: :ok, else: {:error, {:frontmatter_mismatch, differing}}
  end

  def compare(_left, _right), do: {:error, {:frontmatter_mismatch, ["(not a mapping)"]}}

  # The frontmatter is the block between a first line of `---` and the next
  # line of `---`. A byte-order mark before the first line is tolerated.
  defp split(skill_md) do
    case String.split(strip_bom(skill_md), ~r/\r?\n/, parts: 2) do
      [first, rest] ->
        if Regex.match?(~r/\A---[ \t]*\z/, first),
          do: close(rest),
          else: {:error, :missing_frontmatter}

      _one_line ->
        {:error, :missing_frontmatter}
    end
  end

  defp close(rest) do
    case Regex.run(~r/(?:\A|\r?\n)---[ \t]*(?:\r?\n|\z)/, rest, return: :index) do
      [{start, _length}] when start > @max_bytes -> {:error, :frontmatter_too_large}
      [{start, _length}] -> {:ok, binary_part(rest, 0, start)}
      nil -> {:error, :unterminated_frontmatter}
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(text), do: text

  # The YAML comes from a server the host has not yet decided to trust, so it
  # is read strictly: the YAML 1.2 core schema, no anchors or aliases (which
  # allow a small document to describe an enormous one), no duplicate keys
  # (which let the file say something the published entry does not), and
  # only string keys.
  defp read_yaml(yaml) do
    if Code.ensure_loaded?(:yamerl_constr) do
      {:ok, _started} = Application.ensure_all_started(:yamerl)
      parse_yaml(yaml)
    else
      {:error, :yaml_unavailable}
    end
  end

  defp parse_yaml(yaml) do
    with :ok <- refuse_aliases(yaml) do
      case :yamerl_constr.string(yaml, @yamerl_options) do
        [{:yamerl_doc, {:yamerl_map, _mod, _tag, _loc, _pairs} = root}] -> convert(root, [])
        _other -> {:error, :frontmatter_not_a_mapping}
      end
    end
  catch
    {:yamerl_exception, errors} -> {:error, {:invalid_yaml, yamerl_message(errors)}}
  end

  defp refuse_aliases(yaml) do
    key = {__MODULE__, :alias}

    try do
      :yamerl_parser.string(yaml,
        token_fun: fn token ->
          if is_tuple(token) and elem(token, 0) in [:yamerl_anchor, :yamerl_alias],
            do: Process.put(key, true)

          :ok
        end
      )

      if Process.get(key), do: {:error, :yaml_alias_not_allowed}, else: :ok
    after
      Process.delete(key)
    end
  end

  defp yamerl_message([error | _rest]) when is_tuple(error) and tuple_size(error) > 2 do
    case elem(error, 2) do
      text when is_list(text) -> List.to_string(text)
      text when is_binary(text) -> text
      _other -> "malformed YAML"
    end
  rescue
    _error -> "malformed YAML"
  end

  defp yamerl_message(_errors), do: "malformed YAML"

  # JSON object keys are strings, and JSON has no NaN, infinity, timestamps
  # or other YAML types.
  defp convert({:yamerl_map, _mod, @tag_prefix ++ ~c"map", _loc, pairs}, path) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      with {:ok, key} <- convert_key(key, path),
           :ok <- unique(acc, key, path),
           {:ok, value} <- convert(value, [key | path]) do
        {:cont, {:ok, Map.put(acc, key, value)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp convert({:yamerl_seq, _mod, @tag_prefix ++ ~c"seq", _loc, items, _count}, path) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
      case convert(item, [Integer.to_string(index) | path]) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp convert({:yamerl_str, _mod, @tag_prefix ++ ~c"str", _loc, text}, path)
       when is_binary(text) do
    if String.valid?(text), do: {:ok, text}, else: unsupported(path)
  end

  defp convert({:yamerl_int, _mod, @tag_prefix ++ ~c"int", _loc, value}, _path)
       when is_integer(value),
       do: {:ok, value}

  defp convert({:yamerl_float, _mod, @tag_prefix ++ ~c"float", _loc, value}, _path)
       when is_float(value),
       do: {:ok, value}

  defp convert({:yamerl_bool, _mod, @tag_prefix ++ ~c"bool", _loc, value}, _path)
       when is_boolean(value),
       do: {:ok, value}

  defp convert({:yamerl_null, _mod, @tag_prefix ++ ~c"null", _loc}, _path), do: {:ok, nil}
  defp convert(_node, path), do: unsupported(path)

  defp convert_key({:yamerl_str, _mod, @tag_prefix ++ ~c"str", _loc, text}, path)
       when is_binary(text) do
    if String.valid?(text), do: {:ok, text}, else: unsupported_key(path)
  end

  defp convert_key(_key, path), do: unsupported_key(path)

  defp unsupported_key(path), do: {:error, {:unsupported_key, Enum.reverse(path)}}

  defp unique(acc, key, path) do
    if is_map_key(acc, key),
      do: {:error, {:duplicate_key, Enum.reverse([key | path])}},
      else: :ok
  end

  defp unsupported(path), do: {:error, {:unsupported_value, Enum.reverse(path)}}

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp fetch(frontmatter, field) do
    case Map.fetch(frontmatter, field) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, {:missing_field, field}}
    end
  end

  defp validate_name(name) when is_binary(name) do
    if byte_size(name) <= @max_name_length and Regex.match?(@name_pattern, name),
      do: :ok,
      else: {:error, {:invalid_name, name}}
  end

  defp validate_name(name), do: {:error, {:invalid_name, name}}

  defp validate_description(description) when is_binary(description) do
    length = String.length(description)

    if String.trim(description) != "" and length <= @max_description_length,
      do: :ok,
      else: {:error, {:invalid_description, description}}
  end

  defp validate_description(description), do: {:error, {:invalid_description, description}}
end
