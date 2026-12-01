defmodule Arbor.MCP.Skills.Frontmatter do
  @moduledoc """
  Parses and validates the YAML frontmatter of a `SKILL.md`.

  The Skills extension publishes a skill's frontmatter as a JSON object and
  requires hosts to compare it, field by field, with the frontmatter of the
  `SKILL.md` they fetch. Both sides therefore parse the same way: this module
  reads the YAML block, turns every map key into a string, and rejects values
  JSON cannot carry.

  Parsing needs the optional `:yaml_elixir` dependency. Without it,
  `parse/1` returns `{:error, :yaml_unavailable}`.
  """

  @compile {:no_warn_undefined, YamlElixir}

  @max_name_length 64
  @max_description_length 1024
  @name_pattern ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/

  @type t :: %{required(String.t()) => term()}
  @type error ::
          :yaml_unavailable
          | :missing_frontmatter
          | :unterminated_frontmatter
          | {:invalid_yaml, String.t()}
          | :frontmatter_not_a_mapping
          | {:unsupported_value, [String.t()]}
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
    with {:ok, yaml} <- split(skill_md),
         {:ok, parsed} <- read_yaml(yaml),
         {:ok, frontmatter} <- normalize(parsed, []),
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

  def compare(_left, _right), do: {:error, {:frontmatter_mismatch, []}}

  # The frontmatter is the block between a first line of `---` and the next
  # line of `---`. A byte-order mark before the first line is tolerated.
  defp split(skill_md) do
    case String.split(strip_bom(skill_md), ~r/\r?\n/, parts: 2) do
      [first, rest] ->
        if String.trim_trailing(first) == "---",
          do: close(rest),
          else: {:error, :missing_frontmatter}

      _one_line ->
        {:error, :missing_frontmatter}
    end
  end

  defp close(rest) do
    case Regex.run(~r/(?:\A|\r?\n)---[ \t]*(?:\r?\n|\z)/, rest, return: :index) do
      [{start, _length}] -> {:ok, binary_part(rest, 0, start)}
      nil -> {:error, :unterminated_frontmatter}
    end
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(text), do: text

  defp read_yaml(yaml) do
    if Code.ensure_loaded?(YamlElixir) do
      case YamlElixir.read_from_string(yaml) do
        {:ok, %{} = parsed} -> {:ok, parsed}
        {:ok, _other} -> {:error, :frontmatter_not_a_mapping}
        {:error, error} -> {:error, {:invalid_yaml, Exception.message(error)}}
      end
    else
      {:error, :yaml_unavailable}
    end
  rescue
    exception -> {:error, {:invalid_yaml, Exception.message(exception)}}
  catch
    _kind, reason -> {:error, {:invalid_yaml, inspect(reason)}}
  end

  # JSON object keys are strings, and JSON has no NaN, infinity or atoms
  # other than true, false and null.
  defp normalize(%{} = map, path) when not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      key = key_string(key)

      case normalize(value, [key | path]) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        error -> {:halt, error}
      end
    end)
  end

  defp normalize(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {value, index}, {:ok, acc} ->
      case normalize(value, [Integer.to_string(index) | path]) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp normalize(value, path) when is_binary(value) do
    if String.valid?(value), do: {:ok, value}, else: unsupported(path)
  end

  defp normalize(value, _path)
       when is_integer(value) or is_float(value) or is_boolean(value) or is_nil(value),
       do: {:ok, value}

  defp normalize(_value, path), do: unsupported(path)

  defp unsupported(path), do: {:error, {:unsupported_value, Enum.reverse(path)}}

  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp key_string(key) when is_integer(key), do: Integer.to_string(key)
  defp key_string(key) when is_float(key), do: Float.to_string(key)
  defp key_string(key), do: inspect(key)

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key_string(key), stringify(value)} end)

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
