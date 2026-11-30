# LayoutRack ERC templates (PLAN 4.4, 6): fixed Ruby appended to a KLayout LVS script by
# klayout_erc.zig. Each template walks the extracted netlist and writes markers, one report
# category per rule id, each marker with its anchor (PLAN 7.3):
#   anchor:labels=A|B   the label names of the net (sorted)
#   anchor:point=x,y    a point on one shape of an unlabelled net, nm
#   anchor:region=l,b,r,t  the device's gate region, nm
# Inputs the generated calls define before this text: lr_net_classes, lr_ratings, lr_layers
# (every layer of a connect statement), lr_label_pairs ([label layer, conductor layer]).
# A template takes the check's input layers twice: a, the layers themselves (for shapes_of_net),
# and b, copies made before extraction (for plain geometry: extraction adds device terminal
# shapes to the layers it names).
lr_nl = netlist
lr_l2n = l2n_data
lr_dbu = lr_l2n.internal_layout.dbu
lr_rdb = RBA::ReportDatabase.new("layoutrack_erc")
lr_rdb.top_cell_name = lr_nl.top_circuit ? lr_nl.top_circuit.name : $top_cell
lr_cells = {}
lr_failed = false
lr_nm = lambda { |v| (v * lr_dbu * 1000).round }

lr_item = lambda do |cat, circuit, geom, anchor|
  cell = (lr_cells[circuit.name] ||= lr_rdb.create_cell(circuit.name))
  it = lr_rdb.create_item(cell.rdb_id, cat.rdb_id)
  it.add_value(geom.to_dtype(lr_dbu)) if geom
  it.add_value("anchor:" + anchor)
end

lr_names = lambda { |n| (n.name || "").split(",").reject(&:empty?).sort }
lr_terms = lambda { |n| n.each_terminal.map { |t| t.terminal_def.name } }
lr_point = lambda { |poly| pt = poly.each_point_hull.first; "point=#{lr_nm.call(pt.x)},#{lr_nm.call(pt.y)}" }

lr_net_region = lambda do |n, layers|
  layers.each do |l|
    r = lr_l2n.shapes_of_net(n, l.data, true)
    return r.merged unless r.is_empty?
  end
  RBA::Region.new
end

# Marks net n in circuit c: its first shape as geometry, labels or a point as anchor.
lr_mark_net = lambda do |cat, c, n, layers|
  poly = lr_net_region.call(n, layers).each.first
  names = lr_names.call(n)
  anchor = names.empty? ? (poly ? lr_point.call(poly) : "point=0,0") : "labels=" + names.join("|")
  lr_item.call(cat, c, poly, anchor)
end

lr_classes = lambda do |n|
  lr_names.call(n).map { |nm| lr_net_classes.find { |pat, _k, _v| File.fnmatch(pat, nm, File::FNM_CASEFOLD) } }.compact
end
lr_kinds = lambda { |n| lr_classes.call(n).map { |c| c[1] }.uniq }  # [] : a net with no class
lr_volt = lambda { |n| lr_classes.call(n).map { |c| c[2] }.compact.max }

lr_term_id = lambda { |d, name| d.device_class.terminal_definitions.find { |t| t.name == name }&.id }
lr_term_net = lambda { |d, name| (i = lr_term_id.call(d, name)) ? d.net_for_terminal(i) : nil }

# A device marker: the gate region (layer G of the device abstract), moved to the device.
lr_mark_device = lambda do |cat, c, d|
  lay = lr_l2n.internal_layout
  box = lay.cell(d.device_abstract.cell_index).bbox
  box = box.transformed(RBA::ICplxTrans.new(RBA::CplxTrans.new(lr_dbu).inverse * d.trans)) rescue box
  lr_item.call(cat, c, box, "region=#{lr_nm.call(box.left)},#{lr_nm.call(box.bottom)},#{lr_nm.call(box.right)},#{lr_nm.call(box.top)}")
end

# ---- the templates: lambda { |cat, o, ls, a, b| } with o the options, ls lr_layers, a the inputs ----

lr_t_label_short = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit { |c| c.each_net { |n| lr_mark_net.call(cat, c, n, ls) if lr_names.call(n).size > 1 } }
end

lr_t_label_open = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit do |c|
    by = Hash.new { |h, k| h[k] = [] }
    c.each_net { |n| lr_names.call(n).each { |nm| by[nm] << n } }
    by.each_value { |ns| ns.each { |n| lr_mark_net.call(cat, c, n, ls) } if ns.size > 1 }
  end
end

lr_t_label_off_shape = lambda do |cat, o, ls, a, b|
  top = lr_nl.top_circuit
  lr_label_pairs.each do |lab, cond|
    lab.data.not_interacting(cond.data).each do |t|
      box = RBA::Box.new(t.x - 50, t.y - 50, t.x + 50, t.y + 50)
      lr_item.call(cat, top, box, "labels=" + t.string)
    end
  end
end

lr_t_floating = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit do |c|
    c.each_net do |n|
      next unless lr_names.call(n).empty? && n.pin_count == 0 && n.each_terminal.none? && n.each_subcircuit_pin.none?
      r = lr_l2n.shapes_of_net(n, a[0].data, true)
      next if r.is_empty?
      poly = r.merged.each.first
      lr_item.call(cat, c, poly, lr_point.call(poly))
    end
  end
end

lr_t_floating_gate = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit do |c|
    c.each_net do |n|
      t = lr_terms.call(n)
      next unless t.include?("G")
      next if t.include?("S") || t.include?("D")
      next if o["ports"] && n.pin_count > 0
      next if o["pin_labels"] && !lr_names.call(n).empty?
      lr_mark_net.call(cat, c, n, ls)
    end
  end
end

lr_t_floating_well = lambda do |cat, o, ls, a, b|
  top = lr_nl.top_circuit
  b[0].data.merged.not_interacting(b[1].data).each { |w| lr_item.call(cat, top, w, lr_point.call(w)) }
end

lr_t_well_tie = lambda do |cat, o, ls, a, b|
  top = lr_nl.top_circuit
  unk = lr_rdb.create_category(cat.name + ".unknown")
  tied = RBA::Region.new
  unclassed = RBA::Region.new
  lr_nl.each_circuit do |c|
    c.each_net do |n|
      r = lr_l2n.shapes_of_net(n, a[1].data, true)
      next if r.is_empty?
      ks = lr_kinds.call(n)
      (ks.include?(o["net_kind"]) ? tied : (ks.empty? ? unclassed : RBA::Region.new)).insert(r)
    end
  end
  wells = b[0].data.merged
  wells.not_interacting(tied).interacting(b[1].data).each do |w|
    lr_item.call(unclassed.interacting(RBA::Region.new(w)).is_empty? ? cat : unk, top, w, lr_point.call(w))
  end
end

lr_t_bulk = lambda do |cat, o, ls, a, b|
  unk = lr_rdb.create_category(cat.name + ".unknown")
  lr_nl.each_circuit do |c|
    c.each_device do |d|
      next unless o["device"].nil? || d.device_class.name.casecmp?(o["device"])
      body = lr_term_net.call(d, "B")
      next if body.nil?
      ks = lr_kinds.call(body)
      next if ks.include?(o["net_kind"])
      next if ks.empty? && lr_names.call(body).empty? && lr_terms.call(body).all? { |t| t == "B" }
      lr_mark_device.call(ks.empty? ? unk : cat, c, d)
    end
  end
end

lr_t_soft_connect = lambda do |cat, o, ls, a, b|
  top = lr_nl.top_circuit
  taps = []
  lr_nl.each_circuit do |c|
    c.each_net do |n|
      r = lr_l2n.shapes_of_net(n, a[1].data, true)
      taps << r unless r.is_empty?
    end
  end
  b[0].data.merged.each do |isl|
    ireg = RBA::Region.new(isl)
    next unless taps.count { |r| !r.interacting(ireg).is_empty? } > 1
    lr_item.call(cat, top, isl, lr_point.call(isl))
  end
end

lr_t_tap_distance = lambda do |cat, o, ls, a, b|
  # Diffusion (b[0]) farther than value from every tap (b[1]) on some axis-aligned step: the part
  # of the diffusion outside the tap grown by value with square corners (`sized`, mode 2).
  top = lr_nl.top_circuit
  d = (o["value"] / lr_dbu).round
  b[0].data.merged.not(b[1].data.merged.sized(d, 2)).each do |p|
    lr_item.call(cat, top, p, lr_point.call(p))
  end
end

lr_t_esd_path = lambda do |cat, o, ls, a, b|
  # A pad is a net with shapes of the input layer; it is clamped when a device named `device` has
  # one channel end (S or D) on it and the other on a net of kind `net_kind` (any supply when absent).
  supply = lambda { |ks| ks.include?("power") || ks.include?("ground") }
  want = lambda { |ks| o["net_kind"] ? ks.include?(o["net_kind"]) : supply.call(ks) }
  lr_nl.each_circuit do |c|
    devices = c.each_device.to_a.select { |d| o["device"].nil? || d.device_class.name.casecmp?(o["device"]) }
    c.each_net do |n|
      next if lr_l2n.shapes_of_net(n, a[0].data, true).is_empty?
      clamped = devices.any? do |d|
        ends = %w[S D].map { |t| lr_term_net.call(d, t) }.compact
        ends.any? { |x| x.cluster_id == n.cluster_id } &&
          ends.any? { |x| x.cluster_id != n.cluster_id && want.call(lr_kinds.call(x)) }
      end
      lr_mark_net.call(cat, c, n, ls) unless clamped
    end
  end
end

lr_t_domain_crossing = lambda do |cat, o, ls, a, b|
  # A signal net that drives gates is flagged when the supply of the devices that drive it (the
  # highest power net on their other channel end) is above the gate rating of a device it drives,
  # unless a driver is a device named `device` (a level shifter).
  lr_nl.each_circuit do |c|
    devices = c.each_device.to_a
    ends = lambda { |d| %w[S D].map { |t| lr_term_net.call(d, t) }.compact }
    c.each_net do |n|
      next unless lr_kinds.call(n).empty?
      id = n.cluster_id
      gates = devices.select { |d| (g = lr_term_net.call(d, "G")) && g.cluster_id == id }
      drivers = devices.select { |d| ends.call(d).any? { |x| x.cluster_id == id } }
      next if gates.empty? || drivers.empty?
      next if o["device"] && drivers.any? { |d| d.device_class.name.casecmp?(o["device"]) }
      vd = drivers.flat_map { |d| ends.call(d).reject { |x| x.cluster_id == id }.map { |x| lr_volt.call(x) } }.compact.max
      next if vd.nil?
      bad = gates.any? { |d| (r = lr_ratings[d.device_class.name.downcase]) && r[0] && vd > r[0] }
      lr_mark_net.call(cat, c, n, ls) if bad
    end
  end
end

lr_t_path_to = lambda do |cat, o, ls, a, b|
  # Nets joined by a channel (mos S-D, resistor A-B) form a group, supply nets not joining any.
  # A net with a channel terminal must have a group that touches a supply of kind net_kind
  # (either kind when absent).
  supply = lambda { |ks| ks.include?("power") || ks.include?("ground") }
  want = lambda { |ks| o["net_kind"] ? ks.include?(o["net_kind"]) : supply.call(ks) }
  lr_nl.each_circuit do |c|
    parent = {}
    find = lambda { |n| parent[n] ||= n; n = parent[n] while parent[n] != n; n }
    touches = {}
    ends = {}
    c.each_device do |d|
      pair = d.device_class.terminal_definitions.map(&:name) & %w[S D]
      pair = %w[A B] if pair.empty? && d.device_class.is_a?(RBA::DeviceClassResistor)
      next unless pair.size == 2
      x, y = pair.map { |t| lr_term_net.call(d, t) }
      next if x.nil? || y.nil?
      ends[x.cluster_id] = x
      ends[y.cluster_id] = y
      kx, ky = lr_kinds.call(x), lr_kinds.call(y)
      parent[find.call(x.cluster_id)] = find.call(y.cluster_id) unless supply.call(kx) || supply.call(ky)
      touches[x.cluster_id] = true if want.call(ky)
      touches[y.cluster_id] = true if want.call(kx)
    end
    good = {}
    touches.each_key { |id| good[find.call(id)] = true }
    ends.each do |id, n|
      next if supply.call(lr_kinds.call(n)) || good[find.call(id)]
      lr_mark_net.call(cat, c, n, ls)
    end
  end
end

lr_t_supply_short = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit do |c|
    c.each_net do |n|
      cl = lr_classes.call(n)
      kinds = cl.map { |x| x[1] }.uniq
      volts = cl.select { |x| x[1] == "power" }.map { |x| x[2] }.uniq
      lr_mark_net.call(cat, c, n, ls) if kinds.size > 1 || volts.size > 1
    end
  end
end

lr_t_overvoltage = lambda do |cat, o, ls, a, b|
  lr_nl.each_circuit do |c|
    c.each_device do |d|
      rate = lr_ratings[d.device_class.name.downcase]
      next if rate.nil? || !(o["device"].nil? || d.device_class.name.casecmp?(o["device"]))
      g = lr_term_net.call(d, "G")
      vg = g && lr_volt.call(g)
      vd = %w[S D].map { |t| (x = lr_term_net.call(d, t)) && lr_volt.call(x) }.compact.max
      bad = (rate[0] && vg && vg > rate[0]) || (rate[1] && vd && vd > rate[1])
      lr_mark_device.call(cat, c, d) if bad
    end
  end
end

# One check: its category (the rule id, its message as description), the template, and what a
# failure of the template does: a line on stdout that fails the run.
lr_check = lambda do |id, text, tmpl, o, ls, a, b|
  cat = lr_rdb.create_category(id)
  cat.description = text
  begin
    tmpl.call(cat, o, ls, a, b)
  rescue => e
    lr_failed = true
    puts "LR-ERC-ERROR #{id}: #{e.class}: #{e.message}"
  end
end
