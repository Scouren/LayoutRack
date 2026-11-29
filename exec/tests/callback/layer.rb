# A deck-defined DRCLayer method with a per-polygon block, then a call to it.
class DRC::DRCLayer
  def with_big_holes(n)
    out = RBA::Region::new
    self.data.each do |p|
      if p.holes >= n
        out.insert(p)
      end
    end
    DRC::DRCLayer::new(@engine, out)
  end
end

def helper = 1
m1 = polygons(68, 20)
m1.with_big_holes(2).output("m1.holes", "polygons with two holes or more")
