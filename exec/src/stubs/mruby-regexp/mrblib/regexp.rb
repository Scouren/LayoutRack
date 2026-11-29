# SPDX-License-Identifier: MIT
# Ruby regexp literals lower to Regexp.compile(pattern, flags).
class RegexpError < StandardError; end
class Regexp
  def self.compile(*args) = new(*args)
  def self.escape(s)
    s.chars.map { |c| "\\.^$|?*+()[]{}-# ".include?(c) ? "\\#{c}" : c }.join
  end
  def initialize(pattern, flags = "", encoding = nil)
    @pattern = pattern
    @flags = (flags.to_s.include?("i") ? 1 : 0) |
             (flags.to_s.include?("x") ? 2 : 0) |
             (flags.to_s.include?("m") ? 4 : 0)
  end
  def =~(s)
    ranges = LR.regex(@pattern, s, @flags)
    matches = ranges && (0...ranges.size / 2).map do |i|
      a, b = ranges[2*i], ranges[2*i + 1]
      a < 0 ? nil : s[a...b]
    end
    Regexp.instance_variable_set(:@last_match, matches)
    ranges && ranges.first
  end
  def self.last_match(i = nil) = (i && @last_match) ? @last_match[i] : @last_match
  def ===(s) = s.is_a?(String) && !(self =~ s).nil?
  def match?(s) = !(self =~ s).nil?
end
class String
  def =~(re) = re =~ self
  def match?(re) = re.match?(self)
end
