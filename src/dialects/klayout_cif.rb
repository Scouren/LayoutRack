# Magic's cifoutput `grow-min` and `bridge`, for the KLayout deck (docs/verification.md 18).
# `klayout.zig` copies this text into a deck that has a `grow_min` or `bridge` layer, and the
# layer expressions call `lr_grow_min` and `lr_bridge`. Magic's operations are tile algorithms
# (cif/CIFgen.c) with integer arithmetic in its CIF unit; both functions redo that arithmetic
# on the layer's rectangles and were run against Magic on the fixtures of
# `tools/measure/cif_probe.py`. Lengths come in micrometres; `unit` is Magic's CIF unit and
# `grid` its output grid (`gridlimit` units), both in micrometres.

# C's integer division truncates toward zero.
def lr_cdiv(a, b)
  q = a.abs / b.abs
  (a < 0) ^ (b < 0) ? -q : q
end

# Every side of [x0, y0, x1, y1] moved outward to a multiple of `limit` (Magic's SetBoxGrid).
def lr_snap(r, limit)
  return r if limit <= 1
  [r[0].div(limit) * limit, r[1].div(limit) * limit,
   -((-r[2]).div(limit)) * limit, -((-r[3]).div(limit)) * limit]
end

# Magic's solid tiles of one polygon: horizontal strips cut at every vertex height, a strip
# joined to the one above it when both span the same x range. Manhattan polygons only.
def lr_strips(p)
  ys = p.each_point_hull.map(&:y)
  p.holes.times { |h| ys += p.each_point_hole(h).map(&:y) }
  ys = ys.uniq.sort
  bb = p.bbox
  open = {}
  tiles = []
  ys.each_cons(2) do |y0, y1|
    band = RBA::Region::new(p) & RBA::Region::new(RBA::Box::new(bb.left, y0, bb.right, y1))
    here = {}
    band.each do |q|
      b = q.bbox
      key = [b.left, b.right]
      here[key] = open.delete(key) || [b.left, y0, b.right, y0]
      here[key][3] = y1
    end
    tiles.concat(open.values)
    open = here
  end
  tiles.concat(open.values)
end

# The tiles of `layer` as integer boxes in Magic units. A polygon that is not a rectangle is
# cut into strips and counted in `$lr_not_rect`, so a deck can say when its output is not the
# measured case.
def lr_tiles(layer, unit)
  s = dbu / unit
  tiles = []
  layer.data.merged.each do |p|
    $lr_not_rect = ($lr_not_rect || 0) + 1 unless p.is_box?
    (p.is_box? ? [[p.bbox.left, p.bbox.bottom, p.bbox.right, p.bbox.top]] : lr_strips(p)).each do |b|
      tiles << [(b[0] * s).round, (b[1] * s).round, (b[2] * s).round, (b[3] * s).round]
    end
  end
  tiles
end

def lr_region(boxes, unit)
  r = RBA::Region::new
  k = unit / dbu
  boxes.each { |b| r.insert(RBA::Box::new((b[0] * k).round, (b[1] * k).round, (b[2] * k).round, (b[3] * k).round)) }
  r
end

# `grow-min d`: a tile narrower than `d` grows to `d` about its centre, then the box moves out
# to the grid. A tile that is also short grows in both directions (Magic's bordering-tile case,
# where it grows only toward one side, is not written).
def lr_grow_min(layer, d, grid, unit)
  dd = (d / unit).round
  limit = (grid / unit).round
  out = []
  lr_tiles(layer, unit).each do |t|
    x0, y0, x1, y1 = t
    narrow = x1 - x0 < dd
    short = y1 - y0 < dd
    if narrow
      m = lr_cdiv(dd - (x1 - x0), 2)
      x0 -= m
      x1 += m
    end
    if short
      m = lr_cdiv(dd - (y1 - y0), 2)
      y0 -= m
      y1 += m
    end
    if narrow || short
      sum = x0 + x1
      if x1 - x0 < dd
        x0 = lr_cdiv(sum - dd, 2)
        x1 = lr_cdiv(sum + dd, 2)
      end
      sum = y0 + y1
      if y1 - y0 < dd
        y0 = lr_cdiv(sum - dd, 2)
        y1 = lr_cdiv(sum + dd, 2)
      end
      out << lr_snap([x0, y0, x1, y1], limit)
    else
      out << t
    end
  end
  DRC::DRCLayer::new(self, lr_region(out, unit))
end

# Magic's GetExpandedAreaGrid: the bridge rectangle between corner points `a` (inverted when
# the tiles overlap in one direction), at least `w` wide on the diagonal, on the output grid.
def lr_expand(w, space, a, limit)
  overlap = false
  horiz = false
  if a[0] > a[2]
    overlap = true
    horiz = !space
  end
  if a[1] > a[3]
    overlap = true
    horiz = space
  end
  r = [[a[0], a[2]].min, [a[1], a[3]].min, [a[0], a[2]].max, [a[1], a[3]].max]
  width = r[2] - r[0]
  height = r[3] - r[1]
  horiz = width > height unless overlap
  root = lambda { |b| b < 0 ? nil : Math.sqrt(b) }
  if horiz
    dx = ((w - width) / 2.0).ceil
    b = (overlap || space) ? w * w - (width + dx)**2 : w * w - dx * dx
    s = root.call(b)
    return nil unless s
    dy = (space && !overlap) ? (s - height).ceil : s.ceil
    s2 = root.call(w * w - width * width)
    dy2 = s2 ? ((s2 - height) / 2.0).ceil : dy
    dy = dy2 if dy2 > dy
  else
    dy = ((w - height) / 2.0).ceil
    b = (overlap || space) ? w * w - (height + dy)**2 : w * w - dy * dy
    s = root.call(b)
    return nil unless s
    dx = (space && !overlap) ? (s - width).ceil : s.ceil
    s2 = root.call(w * w - height * height)
    dx2 = s2 ? ((s2 - width) / 2.0).ceil : dx
    dx = dx2 if dx2 > dx
  end
  lr_snap([r[0] - dx, r[1] - dy, r[2] + dx, r[3] + dy], limit)
end

# `bridge s w`: between two tiles at an outside corner of each other, `s` apart at most and
# overlapping by less than `w`, Magic fills the box GetExpandedAreaGrid gives. The layer is kept.
# Tiles that touch or overlap, and the bridge between overlapping corners (cifBridgeFunc2),
# are not written.
def lr_bridge(layer, s, w, grid, unit)
  ss = (s / unit).round
  ww = (w / unit).round
  limit = (grid / unit).round
  tiles = lr_tiles(layer, unit)
  out = tiles.dup
  hit = lambda do |box, t|
    tiles.select { |x| !x.equal?(t) && x[0] < box[2] && x[2] > box[0] && x[1] < box[3] && x[3] > box[1] }
         .sort_by { |x| [-x[3], x[0]] }
  end
  tiles.each do |t|
    ne = [t[2] - ww, t[3] - ww, t[2] + ss, t[3] + ss]
    x = hit.call(ne, t).find { |q| q[0] > ne[0] && q[1] > ne[1] }
    if x
      b = lr_expand(ww, false, [t[2], t[3], x[0], x[1]], limit)
      out << b if b
    end
    se = [t[2] - ww, t[1] - ss, t[2] + ss, t[1] + ww]
    x = hit.call(se, t).find { |q| q[0] > se[0] && q[3] < se[3] }
    if x
      b = lr_expand(ww, false, [t[2], x[3], x[0], t[1]], limit)
      out << b if b
    end
  end
  DRC::DRCLayer::new(self, lr_region(out, unit))
end
