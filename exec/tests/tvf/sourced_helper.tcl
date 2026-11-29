# Read by sourced.tvf: sees its variables, defines a proc it calls.
set helper_state "loaded for $prefix"
tvf::LAYOUT PRIMARY $prefix
proc helper_rule {layer v} {
    tvf::RULECHECK $layer.W { tvf::OUTLAYER INT $layer < $v }
}
