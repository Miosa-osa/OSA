defmodule OptimalSystemAgent.Tools.Builtins.Computer.GetUrl do
  @moduledoc """
  Return the URL currently loaded in the foreground browser tab.

  Ported from Optimal CUA's `computer.get_url`, with a best-effort
  implementation over the active adapter's accessibility tree: looks for an
  address-bar / omnibox element whose value (or name) is an http(s) URL. When
  the active adapter has no tree or no address bar is visible, returns
  `{:ok, %{url: nil, note: ...}}` rather than guessing.
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext

  @address_labels [
    "address",
    "address bar",
    "address and search bar",
    "url",
    "location",
    "search or type url",
    "type a web address",
    "omnibox"
  ]

  @url_regex ~r{https?://[^\s"'<>]+}i

  @impl true
  def name, do: "computer_get_url"

  @impl true
  def search_hint, do: "read the URL loaded in the foreground browser"

  @impl true
  def description do
    "Return the URL currently loaded in the foreground browser. " <>
      "Uses the accessibility tree to read the address bar."
  end

  @impl true
  def parameters do
    %{"type" => "object", "properties" => %{}}
  end

  @impl true
  def available?, do: Helpers.enabled?()

  @impl true
  def should_defer?, do: true

  @impl true
  def concurrency_safe?(_input, _ctx), do: true

  @impl true
  def read_only?(_input, _ctx), do: true

  @impl true
  def destructive?(_input, _ctx), do: false

  @impl true
  def execute(_args, %UseContext{} = _ctx) do
    case Helpers.adapter() do
      {:error, reason} ->
        {:ok, %{url: nil, note: "No desktop adapter available: #{reason}"}}

      {:ok, mod, _platform} ->
        if Helpers.exports?(mod, :get_tree, 0) do
          case mod.get_tree() do
            {:ok, elements} when is_list(elements) ->
              case extract_url(elements) do
                nil ->
                  {:ok,
                   %{
                     url: nil,
                     note: "No browser address bar found in the accessibility tree"
                   }}

                url ->
                  {:ok, %{url: url, source: "accessibility_tree"}}
              end

            {:error, reason} ->
              {:ok, %{url: nil, note: "Accessibility tree unavailable: #{reason}"}}

            other ->
              {:ok, %{url: nil, note: "Accessibility tree unavailable: #{inspect(other)}"}}
          end
        else
          {:ok, %{url: nil, note: "Active adapter does not expose an accessibility tree"}}
        end
    end
  end

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: execute(%{}, UseContext.new(%{}))

  @doc """
  Extract a browser URL from a list of accessibility elements (atom or string
  keys). Public for tests.
  """
  @spec extract_url(list()) :: String.t() | nil
  def extract_url(elements) when is_list(elements) do
    normalized = Enum.map(elements, &normalize_element/1)

    Enum.find_value(normalized, fn el ->
      value = el.value
      name = el.name
      role = String.downcase(el.role)

      cond do
        url_like?(value) ->
          value

        role in ["textfield", "combobox", "searchfield", "entry"] and
          address_label?(name) and value != "" ->
          ensure_scheme(value)

        address_label?(name) and url_like?(name) ->
          extract_first_url(name)

        true ->
          extract_first_url(name)
      end
    end)
  end

  def extract_url(_), do: nil

  defp normalize_element(elem) when is_map(elem) do
    %{
      role: to_string(field(elem, :role)),
      name: to_string(field(elem, :name)),
      value: to_string(field(elem, :value))
    }
  end

  defp normalize_element(_), do: %{role: "", name: "", value: ""}

  defp field(map, key), do: Map.get(map, key) || Map.get(map, to_string(key)) || ""

  defp url_like?(str) when is_binary(str), do: Regex.match?(@url_regex, str)
  defp url_like?(_), do: false

  defp address_label?(name) when is_binary(name) do
    n = String.downcase(name)
    Enum.any?(@address_labels, &String.contains?(n, &1))
  end

  defp address_label?(_), do: false

  defp ensure_scheme(value) do
    case Regex.run(@url_regex, value) do
      [url] -> url
      _ -> if String.contains?(value, "."), do: "https://" <> String.trim(value), else: value
    end
  end

  defp extract_first_url(text) do
    case Regex.run(@url_regex, to_string(text)) do
      [url] -> url
      _ -> nil
    end
  end
end
