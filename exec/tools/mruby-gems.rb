# LayoutRack's sandboxed mruby: the language and its core extensions only.
# Deliberately absent: mruby-io, mruby-dir, mruby-socket, mruby-process, mruby-task,
# mruby-time, mruby-random, mruby-print (no file, network, process or clock access).
MRuby::Build.new do |conf|
  conf.toolchain :gcc
  conf.gem File.expand_path("../src/stubs/mruby-regexp", __dir__)
  %w[mruby-compiler mruby-array-ext mruby-hash-ext mruby-string-ext mruby-numeric-ext
     mruby-range-ext mruby-proc-ext mruby-symbol-ext mruby-object-ext mruby-kernel-ext
     mruby-class-ext mruby-enum-ext mruby-compar-ext mruby-sprintf mruby-struct
     mruby-metaprog mruby-error mruby-catch mruby-math mruby-eval].each { |g| conf.gem core: g }
end
