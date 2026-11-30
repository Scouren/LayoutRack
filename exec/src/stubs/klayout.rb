# KLayout DRC DSL as recording stubs, run before the deck (loaded as "(prelude)", so its
# frames never give a row its line). Every DSL call appends one row through LR.rec, which
# ruby_host.c defines, and returns an LRProxy holding the row id.
# Ported from the measurement session's prototype (docs/verification.md section 3).

class LRBudget < Exception; end # raised by the instruction budget; not a StandardError
class LRDenied < Exception; end # raised by every sandbox refusal

module LR
  CMP = %i[< <= > >= == !=].freeze

  # A recorded call. A block is a check-time callback: it runs once, on a symbolic
  # argument, between block_begin and block_end rows. With `$__lr_decide` set (the
  # `decide` option), a comparison on a proxy inside a block is a decision instead.
  def self.call(name, recv, args, blk)
    r = rec(name, recv, args)
    return decide(r) if $__lr_decide && $__lr_depth.to_i > 0 && CMP.include?(name)
    if blk
      rec(:block_begin, r, [])
      n = blk.arity.abs
      n = 1 if n < 1
      $__lr_depth = $__lr_depth.to_i + 1
      begin
        blk.call(*(0...n).map { |i| rec(:block_arg, r, [i]) })
      ensure
        $__lr_depth -= 1
      end
      rec(:block_end, r, [])
    end
    r
  end

  # The answer to the run's next decision: character N of `$__lr_decide` ("0" no, else
  # yes; past the end, yes), recorded as a `decide` row on the comparison.
  def self.decide(r)
    n = $__lr_n.to_i
    $__lr_n = n + 1
    yes = $__lr_decide[n] != "0"
    rec(:decide, r, [yes])
    yes
  end
end

class LRProxy < BasicObject
  def self.new(*a) = ::LR.rec(:"DRCLayer.new", nil, a)
  def method_missing(n, *a, &b) = ::LR.call(n, self, a, b)
  def ==(o) = ::LR.call(:==, self, [o], nil)
  def !=(o) = ::LR.call(:!=, self, [o], nil)
  def !() = ::LR.rec(:!, self, [])
  def to_s = "<#{@id}>"
  def inspect = to_s
  def is_a?(c) = c == ::LRProxy
  def kind_of?(c) = c == ::LRProxy
  def respond_to?(*) = true
  # `a.andnot(b)` is `[a & b, a - b]`: two rows, destructured by the deck.
  def andnot(o) = [::LR.call(:and, self, [o], nil), ::LR.call(:not, self, [o], nil)]
  # Counts are queried for diagnostics on a symbolic layer with no geometry.
  def count = (::LR.rec(:count, self, []); 0)

  # A method the deck defines on DRC::DRCLayer is one `def` row at its line. Its body
  # runs (on proxies) only where the deck calls it, so its rows appear there.
  def self.method_added(n) = ::LR.rec(:def, nil, [n.to_s])
end

# A length that depends on the layout's database unit: `um` microns plus `dbu` units.
class LRLength
  def initialize(um, dbu)
    @um = um
    @dbu = dbu
  end
  attr_reader :um, :dbu

  def +(o) = o.is_a?(LRLength) ? LRLength.new(@um + o.um, @dbu + o.dbu) : LRLength.new(@um + o, @dbu)
  def -(o) = self + -o
  def -@ = LRLength.new(-@um, -@dbu)
  def *(k) = LRLength.new(@um * k, @dbu * k)
  def coerce(n) = [LRLength.new(n, 0), self]
  def to_s = "<um:#{@um} dbu:#{@dbu}>"
  def inspect = to_s
end

# mruby's Float#+ does not try `coerce`: `0.2 + 1.dbu` and `0.5 * (d - 1.dbu)` need these.
[Integer, Float].each do |k|
  k.class_eval do
    alias_method :__lr_plus, :+
    alias_method :__lr_minus, :-
    alias_method :__lr_times, :*
    def +(o) = o.is_a?(LRLength) ? o + self : __lr_plus(o)
    def -(o) = o.is_a?(LRLength) ? -o + self : __lr_minus(o)
    def *(o) = o.is_a?(LRLength) ? o * self : __lr_times(o)
  end
end

# KLayout reads a float distance as µm and an integer one as database units, so `.um` gives
# a float, as KLayout's does.
class Numeric
  def um = to_f
  def micron = to_f
  def um2 = to_f
  def nm = self / 1000.0
  def mm = to_f * 1000.0
  def dbu = LRLength.new(0, self)
end

module DRC
  DRCLayer = ::LRProxy
  def self.const_missing(n) = LRClassProxy.new("DRC::#{n}")
end

# RBA::Region, RBA::CellView and the rest: class-level calls record "RBA::Name.method".
class LRClassProxy < BasicObject
  def initialize(name)
    @name = name
  end

  def method_missing(n, *a, &b) = ::LR.call(:"#{@name}.#{n}", nil, a, b)
end

# RBA classes can be subclassed by a deck (e.g. GenericDeviceExtractor).
# Constructing one registers its descriptor. KLayout executes its callbacks later.
class LRBacking
  def self.new(*a) = ::LR.rec(:"#{name}.new", nil, a)
  def self.method_missing(n, *a, &b) = ::LR.call(:"#{name}.#{n}", nil, a, b)
end
module RBA
  def self.const_missing(n) = const_set(n, Class.new(LRBacking))
end

# Ruby library objects KLayout decks touch for logging; they record nothing.
class Logger
  def initialize(*) = nil
  def method_missing(*) = nil
end
STDOUT = nil
$stdout = $stderr = Logger.new
# `Time.now`, `Etc.nprocessors`: decks log run times and pick thread counts; both are inert.
class Time
  def self.now = LRTime.new
end
class LRTime
  def -(o) = 0
  def +(o) = self
  def to_f = 0.0
  def to_i = 0
  def strftime(*) = ""
  def to_s = ""
end
module Etc
  def self.nprocessors = 1
end

# The sandbox, as rows: none of these exist in this mruby, so each only says `denied`.
module Kernel
  def system(*) = ::LR.deny("system")
  def exec(*) = ::LR.deny("exec")
  def spawn(*) = ::LR.deny("spawn")
  def fork(*) = ::LR.deny("fork")
  def `(*) = ::LR.deny("`")
  def open(*) = ::LR.deny("open")
  def syscall(*) = ::LR.deny("syscall")

  # Files load only from under the deck's directory and the caller's include roots. A bare
  # name that resolves to nothing (`require "logger"`) is KLayout's Ruby library: assumed.
  def require(name) = __lr_require(name, true)
  def load(name, *) = __lr_require(name, false)
  def require_relative(name) = __lr_require(name, true)

  def __lr_require(name, once)
    path = ::LR.resolve(name, once ? ".rb" : "")
    if path.nil?
      return true unless name.include?("/") || name.end_with?(".rb")
      ::LR.error(:not_found, *::LR.here, name)
      raise LoadError, "cannot load such file -- #{name}"
    end
    $__lr_loaded ||= {}
    return false if once && $__lr_loaded[path]
    $__lr_loaded[path] = true
    ::LR.load(path)
  end
end

class LRSandboxed
  def self.new(*) = ::LR.deny("#{name}.new")
  def self.method_missing(n, *) = ::LR.deny("#{name}.#{n}")
end

class File < LRSandboxed
  # Path construction is local. Metadata and reads use the host resolver.
  def self.join(*a) = a.join("/")
  def self.dirname(p) = (i = p.rindex("/")) ? (i.zero? ? "/" : p[0, i]) : "."
  def self.basename(p, ext = nil)
    b = p.split("/").last || p
    ext && b.end_with?(ext) ? b[0, b.size - ext.size] : b
  end

  def self.extname(p) = (i = basename(p).rindex(".")) && i > 0 ? basename(p)[i..] : ""

  def self.expand_path(p, dir = nil)
    path = p.to_s
    path = join(dir.to_s, path) if dir && !path.start_with?("/")
    ::LR.path(path, 0) || raise(LRNotFound, "No such directory - #{path}")
  end

  # Read-only, through the include resolver: under the deck's directory and the caller's
  # include roots, nothing else.
  def self.read(p, *) = ::LR.read(p.to_s) || raise(LRNotFound, "No such file or directory - #{p}")
  def self.exist?(p) = !::LR.path(p.to_s, 1).nil?
  def self.file?(p) = ::LR.path(p.to_s, 1) == "f"
  def self.directory?(p) = ::LR.path(p.to_s, 1) == "d"
  def self.readlines(p) = read(p).lines
  def self.readable?(p) = exist?(p)
end
class LRNotFound < StandardError; end

# `Pathname`: path arithmetic only, as `File`'s.
class Pathname
  def initialize(p) = @p = p.to_s
  def parent = Pathname.new(File.dirname(@p))
  def realpath = Pathname.new(File.expand_path(@p))
  def expand_path = realpath
  def join(*a) = Pathname.new(File.join(@p, *a.map(&:to_s)))
  def +(o) = join(o)
  def dirname = parent
  def basename(*a) = Pathname.new(File.basename(@p, *a))
  def to_s = @p
  def to_path = @p
end

module JSON
  class ParserError < StandardError; end
  def self.parse(text) = LR.parse_json(text)
end
class IO < LRSandboxed; end
class Dir < LRSandboxed
  def self.glob(pattern, &blk)
    parts = pattern.to_s.split("/").reject(&:empty?)
    first = parts.index { |p| p.chars.any? { |c| "*?[".include?(c) } } || parts.size
    base = (pattern.start_with?("/") ? "/" : "") + parts[0, first].join("/")
    found = walk(base, parts[first..], []).uniq.sort
    blk ? (found.each(&blk); nil) : found
  end

  def self.walk(base, parts, parents)
    path = base.empty? ? "." : base
    return File.exist?(path) ? [path] : [] if parts.empty?
    names = LR.path(path, 2)
    return [] unless names
    pat = parts.first
    descend = pat == "**" && parts.size > 1
    real = File.expand_path(path)
    return [] if parents.include?(real)
    result = descend ? walk(base, parts[1..], parents) : []
    names.split("\0").each do |name|
      next if name.start_with?(".") && !pat.start_with?(".")
      next unless descend || LR.glob_match(pat, name)
      child = base.empty? ? name : File.join(base, name)
      result.concat(walk(child, descend ? parts : parts[1..], parents + [real]))
    end
    result
  end
end
class Socket < LRSandboxed; end
class TCPSocket < LRSandboxed; end
class TCPServer < LRSandboxed; end
class UDPSocket < LRSandboxed; end
module Process
  def self.method_missing(n, *) = ::LR.deny("Process.#{n}")
end

# `cheat(cells) { ... }`: KLayout extracts devices of those cells in their parents; the
# block is ordinary deck code, so it runs here as written, after one `cheat` row.
def cheat(*cells) = (::LR.rec(:cheat, nil, cells); yield)

# The deck's own top level is KLayout's DRC engine: any call it does not define records.
def self.method_missing(n, *a, &b) = ::LR.call(n, nil, a, b)

# Error rows for exceptions the deck did not rescue (ruby_host.c calls this).
def __lr_error_row(e)
  file, line = nil, 0
  (e.backtrace || []).each do |l|
    next if l.start_with?("(prelude)")
    i = l.index(":in ")
    head = i ? l[0, i] : l
    f, _, n = head.rpartition(":")
    next if f.empty?
    file, line = f, n.to_i
    break
  end
  kind = e.is_a?(NoMemoryError) ? :memory : :error
  ::LR.error(kind, file, line, "#{e.class}: #{e.message}")
end

# A method the deck defines at its top level is a `def` row too (only Object's own: a
# deck's other classes inherit this hook and record nothing).
def Object.method_added(n) = (::LR.rec(:def, nil, [n.to_s]) if equal?(Object))
