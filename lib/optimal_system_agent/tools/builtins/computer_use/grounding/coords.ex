defmodule OptimalSystemAgent.Tools.Builtins.ComputerUse.Grounding.Coords do
  @moduledoc """
  Coordinate transforms, foveated crop planning, frame digests and 128×128 tone
  drift, ported from Optimal Sky (`skyFoveatedCapture.ts`).

  Three coordinate spaces stay strictly separate:
    1. image pixels of the screenshot returned to the model,
    2. logical screen points (DIP) used by AX / CGEvent / window frames,
    3. normalized fovea/display coordinates (`[0..1]` or `[0..1000]`).

  All helpers are negative-origin safe and handle mixed 1×/2× Retina scaling.
  """

  @fovea_size 512
  @peripheral_width 384
  @peripheral_height 216
  @patch_size 14
  @cursor_bucket_size 32
  @digest_sample_threshold 512 * 1024
  @digest_max_sampled 256 * 1024
  @digest_ttl_ms 30_000

  @tone_frame_tolerance 0.22
  @tone_local_tolerance 0.3
  @tone_local_radius 6

  def fovea_size, do: @fovea_size
  def peripheral_width, do: @peripheral_width
  def peripheral_height, do: @peripheral_height
  def patch_size, do: @patch_size
  def cursor_bucket_size, do: @cursor_bucket_size
  def digest_ttl_ms, do: @digest_ttl_ms
  def tone_frame_tolerance, do: @tone_frame_tolerance
  def tone_local_tolerance, do: @tone_local_tolerance
  def tone_local_radius, do: @tone_local_radius

  # ── Patches / peripheral ────────────────────────────────────────────

  def count_vision_patches(width, height, patch_size \\ @patch_size) do
    p = if is_number(patch_size) and patch_size > 0, do: patch_size, else: @patch_size
    w = max(1, round(width))
    h = max(1, round(height))
    ceil(w / p) * ceil(h / p)
  end

  def compute_peripheral_size(
        width,
        height,
        max_width \\ @peripheral_width,
        max_height \\ @peripheral_height
      ) do
    safe_w = max(1, width)
    safe_h = max(1, height)
    bound_w = max(1, min(max_width, safe_w))
    bound_h = max(1, min(max_height, safe_h))
    scale = min(bound_w / safe_w, bound_h / safe_h)

    %{
      width: max(1, round(safe_w * scale)),
      height: max(1, round(safe_h * scale))
    }
  end

  # ── Foveated plan ───────────────────────────────────────────────────

  @doc """
  Plan a foveated capture: a 512×512 crop clamped inside the display centered on
  the target region (or focus), plus a 384×216 peripheral thumbnail, with the
  exact 14×14 ViT patch token-savings ratio.
  """
  def plan_foveated(input) when is_map(input) do
    screen = Map.get(input, :screen_bounds) || Map.get(input, "screen_bounds") || %{}
    origin_x = num(screen, :x, 0)
    origin_y = num(screen, :y, 0)
    screen_w = max(1, round(num(screen, :width, 1)))
    screen_h = max(1, round(num(screen, :height, 1)))
    scale_factor = safe_scale(num(screen, :scale_factor, 1))
    patch = num(input, :patch_size, @patch_size)

    requested_fovea = max(1, round(num(input, :fovea_size, @fovea_size)))
    crop_w = min(requested_fovea, screen_w)
    crop_h = min(requested_fovea, screen_h)

    target = Map.get(input, :target_region) || Map.get(input, "target_region")
    focus = Map.get(input, :focus) || Map.get(input, "focus") || %{}

    raw_center_x =
      if target do
        num(target, :x, 0) + num(target, :width, 0) / 2
      else
        num(focus, :x, origin_x)
      end

    raw_center_y =
      if target do
        num(target, :y, 0) + num(target, :height, 0) / 2
      else
        num(focus, :y, origin_y)
      end

    center_x = clamp(raw_center_x, origin_x, origin_x + screen_w)
    center_y = clamp(raw_center_y, origin_y, origin_y + screen_h)

    crop_x = clamp(round(center_x - crop_w / 2), origin_x, origin_x + screen_w - crop_w)
    crop_y = clamp(round(center_y - crop_h / 2), origin_y, origin_y + screen_h - crop_h)

    local_x = crop_x - origin_x
    local_y = crop_y - origin_y

    fovea_crop = %{
      x: crop_x,
      y: crop_y,
      width: crop_w,
      height: crop_h,
      local_x: local_x,
      local_y: local_y,
      physical_x: round(local_x * scale_factor),
      physical_y: round(local_y * scale_factor),
      physical_width: round(crop_w * scale_factor),
      physical_height: round(crop_h * scale_factor),
      scale_factor: scale_factor
    }

    peripheral =
      compute_peripheral_size(
        screen_w,
        screen_h,
        num(input, :peripheral_max_width, @peripheral_width),
        num(input, :peripheral_max_height, @peripheral_height)
      )

    full_physical_w = round(screen_w * scale_factor)
    full_physical_h = round(screen_h * scale_factor)
    full_frame_patches = count_vision_patches(full_physical_w, full_physical_h, patch)
    fovea_patches = count_vision_patches(crop_w, crop_h, patch)

    peripheral_patches =
      count_vision_patches(peripheral.width, peripheral.height, patch)

    total = fovea_patches + peripheral_patches

    token_savings_ratio =
      if total > 0, do: full_frame_patches / total, else: 1.0

    %{
      fovea_crop: fovea_crop,
      peripheral_size: peripheral,
      full_frame_patches: full_frame_patches,
      fovea_patches: fovea_patches,
      peripheral_patches: peripheral_patches,
      total_foveated_patches: total,
      token_savings_ratio: token_savings_ratio,
      screen_bounds: %{
        x: origin_x,
        y: origin_y,
        width: screen_w,
        height: screen_h,
        scale_factor: scale_factor
      }
    }
  end

  # ── Coordinate mapping ──────────────────────────────────────────────

  @doc """
  Map a normalized point inside `crop` back to logical virtual-desktop and
  physical display coordinates. `opts[:scale]` may be `1`, `1000` or `:auto`.
  """
  def map_fovea_point(crop, norm_x, norm_y, screen_bounds, opts \\ []) do
    origin_x = num(screen_bounds, :x, 0)
    origin_y = num(screen_bounds, :y, 0)
    screen_w = max(1, num(screen_bounds, :width, 1))
    screen_h = max(1, num(screen_bounds, :height, 1))
    scale_factor = safe_scale(num(screen_bounds, :scale_factor, 1))

    scale = resolve_scale([norm_x, norm_y], Keyword.get(opts, :scale, :auto))
    u = clamp(norm_x / scale, 0.0, 1.0)
    v = clamp(norm_y / scale, 0.0, 1.0)

    crop_x = num(crop, :x, 0)
    crop_y = num(crop, :y, 0)
    crop_w = num(crop, :width, 1)
    crop_h = num(crop, :height, 1)

    logical_x = clamp(crop_x + u * crop_w, origin_x, origin_x + screen_w)
    logical_y = clamp(crop_y + v * crop_h, origin_y, origin_y + screen_h)
    local_logical_x = logical_x - origin_x
    local_logical_y = logical_y - origin_y

    %{
      x: logical_x,
      y: logical_y,
      logical_x: logical_x,
      logical_y: logical_y,
      local_logical_x: local_logical_x,
      local_logical_y: local_logical_y,
      physical_x: round(local_logical_x * scale_factor),
      physical_y: round(local_logical_y * scale_factor),
      scale_factor: scale_factor
    }
  end

  @doc """
  Map a normalized bounding box inside `crop` back to logical and physical
  screen coordinates. Accepts `[x1, y1, x2, y2]`, `%{x1:, y1:, x2:, y2:}` or
  `%{x:, y:, width:, height:}`.
  """
  def map_fovea_bbox(crop, bbox, screen_bounds, opts \\ []) do
    {raw_x1, raw_y1, raw_x2, raw_y2} =
      cond do
        is_list(bbox) and length(bbox) == 4 ->
          [a, b, c, d] = bbox
          {a, b, c, d}

        is_map(bbox) and Map.has_key?(bbox, :x1) ->
          {num(bbox, :x1, 0), num(bbox, :y1, 0), num(bbox, :x2, 0), num(bbox, :y2, 0)}

        is_map(bbox) and Map.has_key?(bbox, "x1") ->
          {num(bbox, :x1, 0), num(bbox, :y1, 0), num(bbox, :x2, 0), num(bbox, :y2, 0)}

        is_map(bbox) ->
          x = num(bbox, :x, 0)
          y = num(bbox, :y, 0)
          w = num(bbox, :width, 0)
          h = num(bbox, :height, 0)
          {x, y, x + w, y + h}

        true ->
          {0, 0, 0, 0}
      end

    detected_scale =
      resolve_scale([raw_x1, raw_y1, raw_x2, raw_y2], Keyword.get(opts, :scale, :auto))

    min_x = min(raw_x1, raw_x2)
    max_x = max(raw_x1, raw_x2)
    min_y = min(raw_y1, raw_y2)
    max_y = max(raw_y1, raw_y2)

    top_left = map_fovea_point(crop, min_x, min_y, screen_bounds, scale: detected_scale)

    bottom_right =
      map_fovea_point(crop, max_x, max_y, screen_bounds, scale: detected_scale)

    width = max(0.0, bottom_right.logical_x - top_left.logical_x)
    height = max(0.0, bottom_right.logical_y - top_left.logical_y)
    physical_width = max(0, bottom_right.physical_x - top_left.physical_x)
    physical_height = max(0, bottom_right.physical_y - top_left.physical_y)

    %{
      x: top_left.logical_x,
      y: top_left.logical_y,
      width: width,
      height: height,
      center_x: top_left.logical_x + width / 2,
      center_y: top_left.logical_y + height / 2,
      local_logical_x: top_left.local_logical_x,
      local_logical_y: top_left.local_logical_y,
      physical_x: top_left.physical_x,
      physical_y: top_left.physical_y,
      physical_width: physical_width,
      physical_height: physical_height,
      physical_center_x: round(top_left.physical_x + physical_width / 2),
      physical_center_y: round(top_left.physical_y + physical_height / 2),
      scale_factor: top_left.scale_factor
    }
  end

  defp resolve_scale(_values, 1), do: 1
  defp resolve_scale(_values, 1000), do: 1000

  defp resolve_scale(values, _auto) do
    if Enum.any?(values, fn v -> is_number(v) and abs(v) > 1 end), do: 1000, else: 1
  end

  # ── Frame digest ────────────────────────────────────────────────────

  def bucket_cursor(coord, bucket_size \\ @cursor_bucket_size) do
    step =
      if is_number(bucket_size) and bucket_size > 0, do: bucket_size, else: @cursor_bucket_size

    if is_number(coord), do: floor(coord / step), else: 0
  end

  @doc """
  Deterministic SHA-256 frame digest. Hashes every byte for frames ≤ 512 KB
  (or `exact: true`); larger buffers hash length + head 4 KB + tail 4 KB +
  1 KB chunks at stride covering ≤ 256 KB.
  """
  def compute_frame_digest(bytes, opts \\ []) when is_binary(bytes) do
    len = byte_size(bytes)
    threshold = Keyword.get(opts, :sample_threshold_bytes, @digest_sample_threshold)

    if Keyword.get(opts, :exact, false) or len <= threshold do
      :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    else
      edge = min(4096, div(len, 4))
      head = binary_part(bytes, 0, edge)
      tail = binary_part(bytes, len - edge, edge)

      max_sampled =
        max(16 * 1024, Keyword.get(opts, :max_sampled_bytes, @digest_max_sampled))

      body_budget = max(8 * 1024, max_sampled - edge * 2)
      chunk_size = 1024
      num_chunks = max(1, div(body_budget, chunk_size))
      interior_start = edge
      interior_len = max(0, len - edge * 2)

      chunks =
        if interior_len > 0 do
          stride = max(chunk_size, div(interior_len, num_chunks))

          Stream.iterate(interior_start, &(&1 + stride))
          |> Enum.take_while(&(&1 < len - edge))
          |> Enum.map(fn offset ->
            take = min(chunk_size, len - edge - offset)
            binary_part(bytes, offset, take)
          end)
        else
          []
        end

      :crypto.hash(:sha256, ["strided:v1:", Integer.to_string(len), ":", head, tail | chunks])
      |> Base.encode16(case: :lower)
    end
  end

  # ── Tone drift (128×128 BGRA maps) ──────────────────────────────────

  @doc """
  Compare two 128×128 BGRA tone maps. Returns `%{frame_diff, local_diff}`:
  `frame_diff` is the mean normalized RGB absolute shift across the frame;
  `local_diff` is the mean shift inside a 13×13 patch (radius 6) centered on
  `at` (`{x, y}` cell coordinates, default center).
  """
  def tone_drift(prev, next, at \\ nil)

  def tone_drift(prev, next, at) when is_binary(prev) and is_binary(next) do
    size = 128
    expected = size * size * 4

    if byte_size(prev) < expected or byte_size(next) < expected do
      %{frame_diff: 0.0, local_diff: 0.0}
    else
      {cx, cy} =
        case at do
          {x, y} -> {clamp(round(x), 0, size - 1), clamp(round(y), 0, size - 1)}
          _ -> {div(size, 2), div(size, 2)}
        end

      frame_sum =
        for i <- 0..(size * size - 1), reduce: 0.0 do
          acc ->
            off = i * 4

            <<pb, pg, pr, _::8>> = binary_part(prev, off, 4)
            <<nb, ng, nr, _::8>> = binary_part(next, off, 4)

            acc +
              (abs(pr - nr) + abs(pg - ng) + abs(pb - nb)) / (3.0 * 255.0)
        end

      x0 = max(0, cx - @tone_local_radius)
      x1 = min(size - 1, cx + @tone_local_radius)
      y0 = max(0, cy - @tone_local_radius)
      y1 = min(size - 1, cy + @tone_local_radius)
      count = (x1 - x0 + 1) * (y1 - y0 + 1)

      local_sum =
        for y <- y0..y1, x <- x0..x1, reduce: 0.0 do
          acc ->
            off = (y * size + x) * 4

            <<pb, pg, pr, _::8>> = binary_part(prev, off, 4)
            <<nb, ng, nr, _::8>> = binary_part(next, off, 4)

            acc +
              (abs(pr - nr) + abs(pg - ng) + abs(pb - nb)) / (3.0 * 255.0)
        end

      %{
        frame_diff: frame_sum / (size * size),
        local_diff: local_sum / max(count, 1)
      }
    end
  end

  def tone_drift(_prev, _next, _at), do: %{frame_diff: 0.0, local_diff: 0.0}

  @doc """
  True when a changed frame stamp is only blinking cursor / clock noise:
  local drift ≤ 0.3 at the target, or frame drift ≤ 0.22 with local ≤ 0.3.
  """
  def tone_unchanged?(prev_tone, next_tone, at \\ nil) do
    %{frame_diff: frame_diff, local_diff: local_diff} = tone_drift(prev_tone, next_tone, at)

    local_diff <= @tone_local_tolerance or
      (frame_diff <= @tone_frame_tolerance and local_diff <= @tone_local_tolerance)
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp safe_scale(v) when is_number(v) and v > 0, do: v * 1.0
  defp safe_scale(_), do: 1.0

  defp num(map, key, default) when is_map(map) do
    v =
      Map.get(map, key) ||
        Map.get(map, to_string(key)) ||
        default

    if is_number(v), do: v * 1.0, else: default * 1.0
  end

  defp clamp(v, lo, hi) do
    if lo > hi, do: lo, else: min(hi, max(lo, v))
  end
end
