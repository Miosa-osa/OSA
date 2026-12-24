defmodule OptimalSystemAgent.Tools.Builtins.Computer.ReadText do
  @moduledoc """
  OCR a rectangular region of the desktop and return the extracted text.

  Ported from Optimal CUA's `computer.read_text`: coordinates and dimensions
  use the UI-TARS 0-1000 normalized system and are scaled to pixels when the
  active adapter exposes `screen_info/0`.

  OCR comes from, in order:
    1. `:computer_ocr` config hook (fun/1 or fun/2 — tests / custom backends)
    2. the active adapter's `ocr/1` or `read_text/1` when it exports one
    3. an honest stub: `{:ok, %{text: "", available: false, note: ...}}`
  """

  use OptimalSystemAgent.Tools.Behaviour

  alias OptimalSystemAgent.Tools.Builtins.Computer.Helpers
  alias OptimalSystemAgent.Tools.UseContext

  @impl true
  def name, do: "computer_read_text"

  @impl true
  def search_hint, do: "OCR a screen region and return the text"

  @impl true
  def description do
    "OCR a rectangular screen region and return the extracted text. " <>
      "Coordinates and dimensions are normalized to 0-1000 (resolution-agnostic). " <>
      "x/y mark the top-left corner; width/height define the region size."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "x" => %{
          "type" => "number",
          "description" =>
            "Left edge of region, normalized 0-1000 (0=left, 1000=right). Resolution-agnostic.",
          "minimum" => 0,
          "maximum" => 1000
        },
        "y" => %{
          "type" => "number",
          "description" =>
            "Top edge of region, normalized 0-1000 (0=top, 1000=bottom). Resolution-agnostic.",
          "minimum" => 0,
          "maximum" => 1000
        },
        "width" => %{
          "type" => "number",
          "description" =>
            "Width of region normalized 0-1000 (1000 = full screen width). Resolution-agnostic.",
          "minimum" => 1,
          "maximum" => 1000
        },
        "height" => %{
          "type" => "number",
          "description" =>
            "Height of region normalized 0-1000 (1000 = full screen height). Resolution-agnostic.",
          "minimum" => 1,
          "maximum" => 1000
        }
      },
      "required" => ["x", "y", "width", "height"]
    }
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
  def validate_input(%{"x" => x, "y" => y, "width" => w, "height" => h} = input, _ctx) do
    if valid_region?(x, y, w, h),
      do: {:ok, input},
      else: Helpers.invalid("x and y must be in 0..1000, width and height in 1..1000 (numbers)")
  end

  def validate_input(_input, _ctx),
    do: Helpers.invalid("Missing required parameters: x, y, width, height")

  @impl true
  def execute(%{"x" => x, "y" => y, "width" => w, "height" => h} = args, %UseContext{} = ctx) do
    if not valid_region?(x, y, w, h) do
      {:error, "Invalid region: x and y must be in 0..1000, width and height in 1..1000"}
    else
      region_norm = %{x: x, y: y, width: w, height: h}

      case ocr(region_norm, ctx) do
        {:ok, text} when is_binary(text) ->
          {px_x, px_y, px_w, px_h, dims} = scale_for(args, region_norm)

          {:ok,
           %{
             text: text,
             available: true,
             x_norm: x,
             y_norm: y,
             width_norm: w,
             height_norm: h,
             x_px: px_x,
             y_px: px_y,
             width_px: px_w,
             height_px: px_h,
             screen: dims
           }}

        {:error, reason} ->
          {:error, "read_text failed: #{reason}"}

        :unavailable ->
          {:ok,
           %{
             text: "",
             available: false,
             x_norm: x,
             y_norm: y,
             width_norm: w,
             height_norm: h,
             note:
               "OCR is not available: the active adapter does not export ocr/1 or read_text/1 " <>
                 "and no :computer_ocr hook is configured"
           }}
      end
    end
  end

  def execute(_args, _ctx),
    do: {:error, "Missing required parameters: x, y, width, height"}

  @impl true
  def execute(args) when is_map(args), do: execute(args, UseContext.new(%{}))
  def execute(_), do: {:error, "Missing required parameters: x, y, width, height"}

  @doc """
  Scale a normalized 0-1000 region to pixel coordinates given screen dims.
  Public for tests.
  """
  @spec scale_region(map(), map() | nil) :: map()
  def scale_region(region, %{width: sw, height: sh})
      when is_number(sw) and is_number(sh) and sw > 0 and sh > 0 do
    %{
      x: round(region.x * sw / 1000),
      y: round(region.y * sh / 1000),
      width: max(round(region.width * sw / 1000), 1),
      height: max(round(region.height * sh / 1000), 1),
      x_norm: region.x,
      y_norm: region.y,
      width_norm: region.width,
      height_norm: region.height
    }
  end

  def scale_region(region, _dims) do
    Map.put(region, :normalized, true)
  end

  @doc false
  def ocr(region, ctx \\ %UseContext{}) do
    case Application.get_env(:optimal_system_agent, :computer_ocr) do
      fun when is_function(fun, 2) ->
        normalize_ocr(fun.(region, ctx))

      fun when is_function(fun, 1) ->
        normalize_ocr(fun.(region))

      _ ->
        ocr_from_adapter(region)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
  end

  defp ocr_from_adapter(region) do
    case Helpers.adapter() do
      {:error, _reason} ->
        :unavailable

      {:ok, mod, _platform} ->
        cond do
          Helpers.exports?(mod, :ocr, 1) -> normalize_ocr(mod.ocr(region))
          Helpers.exports?(mod, :read_text, 1) -> normalize_ocr(mod.read_text(region))
          true -> :unavailable
        end
    end
  end

  defp normalize_ocr({:ok, text}) when is_binary(text), do: {:ok, text}
  defp normalize_ocr({:ok, %{text: text}}) when is_binary(text), do: {:ok, text}
  defp normalize_ocr({:error, reason}), do: {:error, to_string(reason)}
  defp normalize_ocr(:unavailable), do: :unavailable
  defp normalize_ocr(text) when is_binary(text), do: {:ok, text}
  defp normalize_ocr(other), do: {:error, "unexpected OCR result: #{inspect(other)}"}

  defp scale_for(_args, region_norm) do
    case Helpers.adapter() do
      {:ok, mod, _platform} ->
        if Helpers.exports?(mod, :screen_info, 0) do
          dims =
            try do
              case mod.screen_info() do
                {:ok, %{width: w, height: h}} when is_number(w) and is_number(h) ->
                  %{width: w, height: h}

                _ ->
                  nil
              end
            rescue
              _ -> nil
            catch
              _, _ -> nil
            end

          scaled = scale_region(region_norm, dims)
          {scaled.x, scaled.y, scaled.width, scaled.height, dims}
        else
          {region_norm.x, region_norm.y, region_norm.width, region_norm.height, nil}
        end

      _ ->
        {region_norm.x, region_norm.y, region_norm.width, region_norm.height, nil}
    end
  end

  defp valid_region?(x, y, w, h) do
    is_number(x) and is_number(y) and is_number(w) and is_number(h) and
      x >= 0 and x <= 1000 and y >= 0 and y <= 1000 and w >= 1 and w <= 1000 and h >= 1 and
      h <= 1000
  end
end
