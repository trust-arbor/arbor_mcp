defmodule Arbor.MCP.Skills.Extension do
  @moduledoc """
  Capability and wire helpers for the MCP Skills extension.

  The extension is identified as `io.modelcontextprotocol/skills` and is
  defined for the modern protocol era (MCP `2026-07-28` and later). A server
  declares it under `capabilities.extensions`; there is no client capability.
  """

  @identifier "io.modelcontextprotocol/skills"
  @meta_prefix "io.modelcontextprotocol.skills/"
  @request_methods ~w(skills/list skills/get)
  @directory_method "resources/directory/read"
  @directory_mime_type "inode/directory"
  @max_resources 512
  @max_total_bytes 16_777_216

  @doc "Returns the canonical extension identifier."
  @spec identifier() :: String.t()
  def identifier, do: @identifier

  @doc "Returns the `_meta` key prefix reserved for skill resources."
  @spec meta_prefix() :: String.t()
  def meta_prefix, do: @meta_prefix

  @doc "Returns the methods every server declaring the extension implements."
  @spec request_methods() :: [String.t()]
  def request_methods, do: @request_methods

  @doc "Returns the optional directory-read method, gated by `directoryRead`."
  @spec directory_method() :: String.t()
  def directory_method, do: @directory_method

  @doc "Returns every method the extension defines."
  @spec methods() :: [String.t()]
  def methods, do: @request_methods ++ [@directory_method]

  @doc "Returns the MIME type that marks a directory resource."
  @spec directory_mime_type() :: String.t()
  def directory_mime_type, do: @directory_mime_type

  @doc "Returns the per-skill resource limit every host supports (512)."
  @spec max_resources() :: pos_integer()
  def max_resources, do: @max_resources

  @doc "Returns the per-skill total size every host supports (16 MiB)."
  @spec max_total_bytes() :: pos_integer()
  def max_total_bytes, do: @max_total_bytes

  @doc """
  Adds the Skills extension, and the `resources` capability it depends on,
  to a server capabilities object.

  ## Options

    * `:directory_read` - declare `resources/directory/read` (default `false`)
  """
  @spec put_capability(map(), keyword()) :: map()
  def put_capability(capabilities \\ %{}, opts \\ []) when is_map(capabilities) do
    extensions = capability_value(capabilities, "extensions")
    extensions = if is_map(extensions), do: extensions, else: %{}

    existing =
      case capability_value(extensions, @identifier) do
        settings when is_map(settings) -> stringify(settings)
        _other -> %{}
      end

    settings =
      if Keyword.get(opts, :directory_read, false) or existing["directoryRead"] == true,
        do: Map.put(existing, "directoryRead", true),
        else: existing

    resources = capability_value(capabilities, "resources")

    capabilities
    |> Map.drop([:extensions, :resources])
    |> Map.put("extensions", extensions |> stringify() |> Map.put(@identifier, settings))
    |> Map.put("resources", if(is_map(resources), do: resources, else: %{}))
  end

  @doc "Returns whether a server capabilities object declares the extension."
  @spec declared?(term()) :: boolean()
  def declared?(capabilities), do: is_map(settings(capabilities))

  @doc "Returns whether a server declared `directoryRead: true`."
  @spec directory_read?(term()) :: boolean()
  def directory_read?(capabilities) do
    case settings(capabilities) do
      %{} = settings -> capability_value(settings, "directoryRead") == true
      nil -> false
    end
  end

  defp settings(capabilities) when is_map(capabilities) do
    with extensions when is_map(extensions) <- capability_value(capabilities, "extensions"),
         settings when is_map(settings) <- capability_value(extensions, @identifier) do
      settings
    else
      _other -> nil
    end
  end

  defp settings(_capabilities), do: nil

  defp capability_value(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> atom_value(map, key)
    end
  end

  defp atom_value(map, key) do
    Enum.find_value(map, fn
      {atom, value} when is_atom(atom) -> if Atom.to_string(atom) == key, do: value
      _entry -> nil
    end)
  end

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
