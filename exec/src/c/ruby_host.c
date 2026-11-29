/* mruby host: runs a KLayout DRC deck after the recording prelude (stubs/klayout.rb) and
 * reports each stub call to Zig (lr_row), with the deck line found by walking mruby's call
 * stack. The `LR` module defined here is the prelude's only door out of the interpreter.
 * Sandbox: the amalgamation has no io/dir/socket/process gems; the code-fetch hook enforces
 * the instruction budget; cap_alloc.c enforces the memory cap. */
#include <string.h>

#include "mruby.h"
#include "host.h"

#ifndef MRB_USE_DEBUG_HOOK
#error "the instruction budget needs MRB_USE_DEBUG_HOOK (set by exec/build.zig)"
#endif

#define VALS_MAX 1024 /* flattened argument values per call */
#define DEPTH_MAX 8   /* list nesting reported before a value becomes opaque */

static const char prelude_name[] = "(prelude)";

typedef struct run {
    void *ctx;
    uint64_t budget, count;
    int over_budget, memory_reported;
    struct RClass *proxy, *length, *budget_exc, *denied_exc;
    mrb_sym id_sym, um_sym, dbu_sym;
    size_t vals_n;
    int vals_overflow;
    lr_val vals[VALS_MAX];
} run;

static run *run_of(mrb_state *mrb) { return (run *)mrb->ud; }

static lr_where where_in(mrb_state *mrb, const mrb_irep *irep, uint32_t idx) {
    lr_where w = {0};
    const char *f = mrb_debug_get_filename(mrb, irep, idx);
    if (!f || strcmp(f, prelude_name) == 0) return w;
    w.file = f;
    w.file_n = strlen(f);
    w.line = mrb_debug_get_line(mrb, irep, idx);
    return w;
}

/* The innermost frame that runs deck code (not the prelude, not mrblib or C). */
static lr_where where(mrb_state *mrb) {
    for (const mrb_callinfo *ci = mrb->c->ci; ci >= mrb->c->cibase; ci--) {
        if (!ci->proc || MRB_PROC_CFUNC_P(ci->proc) || !ci->pc) continue;
        const mrb_irep *irep = ci->proc->body.irep;
        if (ci->pc <= irep->iseq) continue;
        lr_where w = where_in(mrb, irep, (uint32_t)(ci->pc - irep->iseq - 1));
        if (w.file) return w;
    }
    return (lr_where){0};
}

static void put(run *r, lr_val v) {
    if (r->vals_n == VALS_MAX) {
        r->vals_overflow = 1;
        return;
    }
    r->vals[r->vals_n++] = v;
}

static double to_double(mrb_value v) {
    if (mrb_integer_p(v)) return (double)mrb_integer(v);
    if (mrb_float_p(v)) return mrb_float(v);
    return 0;
}

static void convert(mrb_state *mrb, run *r, mrb_value v, int depth) {
    lr_val out = {0};
    if (mrb_obj_is_kind_of(mrb, v, r->proxy)) {
        out.tag = LR_PROXY;
        out.i = mrb_integer(mrb_iv_get(mrb, v, r->id_sym));
    } else if (mrb_obj_is_kind_of(mrb, v, r->length)) {
        out.tag = LR_LENGTH;
        out.f = to_double(mrb_iv_get(mrb, v, r->um_sym));
        out.f2 = to_double(mrb_iv_get(mrb, v, r->dbu_sym));
    } else if (mrb_integer_p(v)) {
        out.tag = LR_INT;
        out.i = mrb_integer(v);
    } else if (mrb_float_p(v)) {
        out.tag = LR_FLOAT;
        out.f = mrb_float(v);
    } else if (mrb_string_p(v)) {
        out.tag = LR_STR;
        out.s = RSTRING_PTR(v);
        out.n = (size_t)RSTRING_LEN(v);
    } else if (mrb_symbol_p(v)) {
        /* A short inline symbol's name shares a scratch buffer with the next symbol.
         * The Ruby string stays in the GC arena until this recording call returns. */
        mrb_value str = mrb_sym_str(mrb, mrb_symbol(v));
        out.tag = LR_SYM;
        out.s = RSTRING_PTR(str);
        out.n = (size_t)RSTRING_LEN(str);
    } else if (mrb_nil_p(v)) {
        out.tag = LR_NIL;
    } else if (mrb_true_p(v)) {
        out.tag = LR_TRUE;
    } else if (mrb_false_p(v)) {
        out.tag = LR_FALSE;
    } else if (depth < DEPTH_MAX && mrb_array_p(v)) {
        mrb_int n = RARRAY_LEN(v);
        out.tag = LR_LIST;
        out.count = (uint32_t)n;
        put(r, out);
        for (mrb_int i = 0; i < n; i++) convert(mrb, r, RARRAY_PTR(v)[i], depth + 1);
        return;
    } else if (depth < DEPTH_MAX && mrb_hash_p(v)) {
        mrb_value keys = mrb_hash_keys(mrb, v);
        mrb_int n = RARRAY_LEN(keys);
        out.tag = LR_HASH;
        out.count = (uint32_t)n;
        put(r, out);
        for (mrb_int i = 0; i < n; i++) {
            mrb_value k = RARRAY_PTR(keys)[i];
            convert(mrb, r, k, depth + 1);
            convert(mrb, r, mrb_hash_get(mrb, v, k), depth + 1);
        }
        return;
    } else if (depth < DEPTH_MAX && mrb_range_p(v)) {
        out.tag = LR_RANGE;
        out.i = mrb_range_excl_p(mrb, v) ? 1 : 0;
        put(r, out);
        convert(mrb, r, mrb_range_beg(mrb, v), depth + 1);
        convert(mrb, r, mrb_range_end(mrb, v), depth + 1);
        return;
    } else {
        out.tag = LR_OPAQUE;
        out.s = mrb_obj_classname(mrb, v);
        out.n = strlen(out.s);
    }
    put(r, out);
}

static mrb_value new_proxy(mrb_state *mrb, run *r, uint32_t id) {
    mrb_value p = mrb_obj_value(mrb_obj_alloc(mrb, MRB_TT_OBJECT, r->proxy));
    mrb_iv_set(mrb, p, r->id_sym, mrb_int_value(mrb, (mrb_int)id));
    return p;
}

static void convert_args(mrb_state *mrb, run *r, mrb_value args) {
    r->vals_n = 0;
    r->vals_overflow = 0;
    for (mrb_int i = 0; i < RARRAY_LEN(args); i++) convert(mrb, r, RARRAY_PTR(args)[i], 0);
    if (r->vals_overflow) {
        static const char big[] = "<arguments too large>";
        r->vals_n = 1;
        r->vals[0] = (lr_val){.tag = LR_OPAQUE, .s = big, .n = sizeof big - 1};
    }
}

/* LR.rec(op, recv, args, file = nil, line = nil) -> a new proxy for the appended row. */
static mrb_value m_rec(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    mrb_sym op;
    mrb_value recv, args, file = mrb_nil_value();
    mrb_int line = 0, op_n = 0;
    (void)self;
    mrb_get_args(mrb, "noA|Si", &op, &recv, &args, &file, &line);
    lr_where at = where(mrb);
    if (mrb_string_p(file)) {
        at.file = RSTRING_PTR(file);
        at.file_n = (size_t)RSTRING_LEN(file);
        at.line = (int32_t)line;
    }
    int64_t recv_id = -1;
    if (mrb_obj_is_kind_of(mrb, recv, r->proxy)) recv_id = mrb_integer(mrb_iv_get(mrb, recv, r->id_sym));
    convert_args(mrb, r, args);
    const char *name = mrb_sym_name_len(mrb, op, &op_n);
    lr_call call = {at, name, (size_t)op_n, recv_id, r->vals, r->vals_n};
    uint32_t id = lr_row(r->ctx, &call);
    return new_proxy(mrb, r, id);
}

/* LR.here -> [file, line] of the innermost deck frame, or [nil, 0]. */
static mrb_value m_here(mrb_state *mrb, mrb_value self) {
    lr_where at = where(mrb);
    mrb_value pair[2] = {at.file ? mrb_str_new(mrb, at.file, (mrb_int)at.file_n) : mrb_nil_value(),
                         mrb_int_value(mrb, at.line)};
    (void)self;
    return mrb_ary_new_from_values(mrb, 2, pair);
}

/* LR.deny(what): records a `denied` error at the deck line and raises LRDenied. */
static mrb_value m_deny(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    const char *what;
    mrb_int n;
    (void)self;
    mrb_get_args(mrb, "s", &what, &n);
    lr_error(r->ctx, LR_ERR_DENIED, where(mrb), what, (size_t)n);
    mrb_raisef(mrb, r->denied_exc, "denied by the sandbox: %s", what);
    return mrb_nil_value();
}

/* LR.error(kind, file, line, message): kind is :error, :memory or :not_found. */
static mrb_value m_error(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    mrb_sym kind;
    mrb_value file;
    mrb_int line, n, kind_n;
    const char *msg;
    (void)self;
    mrb_get_args(mrb, "nois", &kind, &file, &line, &msg, &n);
    const char *k = mrb_sym_name_len(mrb, kind, &kind_n);
    int32_t code = strcmp(k, "memory") == 0      ? LR_ERR_MEMORY
                   : strcmp(k, "not_found") == 0 ? LR_ERR_NOT_FOUND
                                                 : LR_ERR_ERROR;
    if (code == LR_ERR_MEMORY) r->memory_reported = 1;
    lr_where at = {0};
    if (mrb_string_p(file)) at = (lr_where){RSTRING_PTR(file), (size_t)RSTRING_LEN(file), (int32_t)line};
    lr_error(r->ctx, code, at, msg, (size_t)n);
    return mrb_nil_value();
}

static mrb_value load_source(mrb_state *mrb, const char *path, const char *src, size_t n) {
    mrb_ccontext *cxt = mrb_ccontext_new(mrb);
    mrb_ccontext_filename(mrb, cxt, path);
    mrb_value v = mrb_load_nstring_cxt(mrb, src, n, cxt);
    mrb_ccontext_free(mrb, cxt);
    return v;
}

/* LR.resolve(name, ext) -> the absolute path under the allowed roots, or nil when there is
 * no such file. A path outside the roots is `denied` (recorded, LRDenied raised). */
static mrb_value m_resolve(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    const char *name, *ext;
    mrb_int name_n, ext_n;
    (void)self;
    mrb_get_args(mrb, "ss", &name, &name_n, &ext, &ext_n);
    lr_where at = where(mrb);
    lr_request req = {.name = name, .name_n = (size_t)name_n, .from = at.file, .from_n = at.file_n, .ext = ext};
    int32_t e = lr_include(r->ctx, &req);
    if (e == LR_ERR_NOT_FOUND) return mrb_nil_value();
    if (e >= 0) {
        lr_error(r->ctx, e, at, name, (size_t)name_n);
        mrb_raisef(mrb, r->denied_exc, "denied by the sandbox: %s", name);
    }
    return mrb_str_new(mrb, req.path, (mrb_int)req.path_n);
}

/* LR.read(name) -> the bytes of the file `name` names (as LR.resolve finds it), or nil when
 * there is no such file. A path outside the roots is `denied` (recorded, LRDenied raised).
 * Read-only: the include resolver is the only way to a file. */
static mrb_value m_read(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    const char *name;
    mrb_int name_n;
    (void)self;
    mrb_get_args(mrb, "s", &name, &name_n);
    lr_where at = where(mrb);
    lr_request req = {.name = name, .name_n = (size_t)name_n, .from = at.file, .from_n = at.file_n, .ext = ""};
    int32_t e = lr_include(r->ctx, &req);
    if (e == LR_ERR_NOT_FOUND) return mrb_nil_value();
    if (e >= 0) {
        lr_error(r->ctx, e, at, name, (size_t)name_n);
        mrb_raisef(mrb, r->denied_exc, "denied by the sandbox: %s", name);
    }
    return mrb_str_new(mrb, req.bytes, (mrb_int)req.bytes_n);
}

/* LR.load(path): runs a file that LR.resolve returned, under its own file name. */
static mrb_value m_load(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    const char *name;
    mrb_int name_n;
    (void)self;
    mrb_get_args(mrb, "s", &name, &name_n);
    lr_where at = where(mrb);
    lr_request req = {.name = name, .name_n = (size_t)name_n, .from = at.file, .from_n = at.file_n, .ext = ""};
    if (lr_include(r->ctx, &req) >= 0) mrb_raisef(mrb, r->denied_exc, "denied by the sandbox: %s", name);
    load_source(mrb, req.path, req.bytes, req.bytes_n);
    if (mrb->exc) {
        mrb_value e = mrb_obj_value(mrb->exc);
        mrb->exc = NULL;
        mrb_exc_raise(mrb, e);
    }
    return mrb_true_value();
}

static void fetch_hook(mrb_state *mrb, const mrb_irep *irep, const mrb_code *pc, mrb_value *regs) {
    run *r = run_of(mrb);
    (void)regs;
    if (++r->count <= r->budget) return;
    if (!r->over_budget) {
        static const char msg[] = "instruction budget exhausted";
        lr_where at = where_in(mrb, irep, (uint32_t)(pc - irep->iseq));
        if (!at.file) at = where(mrb);
        r->over_budget = 1;
        lr_error(r->ctx, LR_ERR_BUDGET, at, msg, sizeof msg - 1);
    }
    /* Raised again at every fetch, so a deck's own `rescue Exception` cannot outlive it. */
    mrb_raise(mrb, r->budget_exc, "instruction budget exhausted");
}

static mrb_value report_body(mrb_state *mrb, void *exc) {
    return mrb_funcall(mrb, mrb_top_self(mrb), "__lr_error_row", 1, *(mrb_value *)exc);
}

/* Records an uncaught exception, unless it is one the sandbox already recorded. */
static void report(mrb_state *mrb, run *r) {
    if (!mrb->exc) return;
    mrb_value exc = mrb_obj_value(mrb->exc);
    mrb->exc = NULL;
    if (mrb_obj_is_kind_of(mrb, exc, r->budget_exc) || mrb_obj_is_kind_of(mrb, exc, r->denied_exc))
        return;
    mrb_bool failed = FALSE;
    mrb_protect_error(mrb, report_body, &exc, &failed);
    if (failed) {
        const char *c = mrb_obj_classname(mrb, exc);
        lr_error(r->ctx, LR_ERR_ERROR, (lr_where){0}, c, strlen(c));
    }
    mrb->exc = NULL;
}

/* Zig scanner with capped scratch. Ruby construction can raise, so protect the call
 * and release scratch before rethrowing. The scanner itself never calls Ruby. */
enum json_kind { INVALID, OBJECT, ARRAY, END, STRING, INTEGER, FLOAT, YES, NO, NIL, EOD };
typedef struct json_token {
    const char *s;
    size_t n;
    int64_t i;
    double f;
} json_token;
extern size_t lr_json_size(void);
extern void lr_json_init(void *, const char *, size_t, char *, size_t);
extern int lr_json_next(void *, json_token *);

static void json_error(mrb_state *mrb) {
    mrb_raise(mrb, mrb_class_get_under(mrb, mrb_module_get(mrb, "JSON"), "ParserError"),
              "invalid JSON or value exceeds the parser limit");
}

static mrb_value json_value(mrb_state *mrb, void *scan, int kind, json_token *t, int depth) {
    if (depth > 128) json_error(mrb);
    switch (kind) {
    case NIL: return mrb_nil_value();
    case YES: return mrb_true_value();
    case NO: return mrb_false_value();
    case INTEGER: return mrb_int_value(mrb, t->i);
    case FLOAT: return mrb_float_value(mrb, t->f);
    case STRING: return mrb_str_new(mrb, t->s, t->n);
    case OBJECT:
    case ARRAY: {
        mrb_value v = kind == OBJECT ? mrb_hash_new(mrb) : mrb_ary_new(mrb);
        const int ai = mrb_gc_arena_save(mrb);
        int k;
        while ((k = lr_json_next(scan, t)) != END) {
            if (kind == OBJECT) {
                if (k != STRING) json_error(mrb);
                mrb_value key = mrb_str_new(mrb, t->s, t->n);
                k = lr_json_next(scan, t);
                mrb_hash_set(mrb, v, key, json_value(mrb, scan, k, t, depth + 1));
            } else {
                mrb_ary_push(mrb, v, json_value(mrb, scan, k, t, depth + 1));
            }
            mrb_gc_arena_restore(mrb, ai);
        }
        return v;
    }
    default: json_error(mrb); return mrb_nil_value();
    }
}

static mrb_value json_document(mrb_state *mrb, void *scan) {
    json_token t;
    mrb_value v = json_value(mrb, scan, lr_json_next(scan, &t), &t, 0);
    if (lr_json_next(scan, &t) != EOD) json_error(mrb);
    return v;
}

static mrb_value m_parse_json(mrb_state *mrb, mrb_value self) {
    char *s;
    mrb_int n;
    mrb_get_args(mrb, "s", &s, &n);
    if ((size_t)n > (SIZE_MAX - 256 - lr_json_size()) / 2) json_error(mrb);
    size_t scratch = 2 * (size_t)n + 256;
    char *scan = mrb_malloc(mrb, lr_json_size() + scratch);
    lr_json_init(scan, s, n, scan + lr_json_size(), scratch);
    mrb_bool failed = FALSE;
    mrb_value v = mrb_protect_error(mrb, json_document, scan, &failed);
    mrb_free(mrb, scan);
    if (failed) mrb_exc_raise(mrb, v);
    return v;
}

extern int lr_re_match(const char *, int, const char *, int, int, int *, int);

static mrb_value m_regex(mrb_state *mrb, mrb_value self) {
    mrb_value pat, str;
    mrb_int flags;
    mrb_get_args(mrb, "SSi", &pat, &str, &flags);
    int ranges[64];
    if (RSTRING_LEN(pat) > 4096 || RSTRING_LEN(str) > (1 << 20))
        mrb_raise(mrb, E_REGEXP_ERROR, "regexp exceeds the recording host's budget");
    int n = lr_re_match(RSTRING_PTR(pat), (int)RSTRING_LEN(pat), RSTRING_PTR(str),
                        (int)RSTRING_LEN(str), (int)flags, ranges, 32);
    if (n < 0) mrb_raise(mrb, E_REGEXP_ERROR, "unsupported regexp");
    if (n == 0) return mrb_nil_value();
    mrb_value v = mrb_ary_new_capa(mrb, n * 2);
    for (int i = 0; i < n * 2; i++) mrb_ary_push(mrb, v, mrb_fixnum_value(ranges[i]));
    return v;
}

extern int32_t lr_path(void *, lr_request *, int);
static mrb_value m_path(mrb_state *mrb, mrb_value self) {
    run *r = run_of(mrb);
    const char *name;
    mrb_int n, mode;
    mrb_get_args(mrb, "si", &name, &n, &mode);
    if (mode < 0 || mode > 2) mrb_raise(mrb, E_ARGUMENT_ERROR, "invalid metadata operation");
    lr_where at = where(mrb);
    lr_request req = {.name = name, .name_n = n, .from = at.file, .from_n = at.file_n};
    int e = lr_path(r->ctx, &req, (int)mode);
    if (e == LR_ERR_NOT_FOUND) return mrb_nil_value();
    if (e >= 0) {
        lr_error(r->ctx, e, at, name, n);
        mrb_raise(mrb, r->denied_exc, "path is outside the include roots");
    }
    return mrb_str_new(mrb, req.bytes, req.bytes_n);
}

extern int Tcl_StringMatch(const char *, const char *);
static mrb_value m_glob_match(mrb_state *mrb, mrb_value self) {
    const char *pattern, *name;
    mrb_get_args(mrb, "zz", &pattern, &name);
    return mrb_bool_value(Tcl_StringMatch(name, pattern));
}

static void define_lr(mrb_state *mrb) {
    struct RClass *lr = mrb_define_module(mrb, "LR");
    mrb_define_module_function(mrb, lr, "rec", m_rec, MRB_ARGS_ARG(3, 2));
    mrb_define_module_function(mrb, lr, "here", m_here, MRB_ARGS_NONE());
    mrb_define_module_function(mrb, lr, "deny", m_deny, MRB_ARGS_REQ(1));
    mrb_define_module_function(mrb, lr, "error", m_error, MRB_ARGS_REQ(4));
    mrb_define_module_function(mrb, lr, "resolve", m_resolve, MRB_ARGS_REQ(2));
    mrb_define_module_function(mrb, lr, "load", m_load, MRB_ARGS_REQ(1));
    mrb_define_module_function(mrb, lr, "parse_json", m_parse_json, MRB_ARGS_REQ(1));
    mrb_define_module_function(mrb, lr, "regex", m_regex, MRB_ARGS_REQ(3));
    mrb_define_module_function(mrb, lr, "path", m_path, MRB_ARGS_REQ(2));
    mrb_define_module_function(mrb, lr, "glob_match", m_glob_match, MRB_ARGS_REQ(2));
    mrb_define_module_function(mrb, lr, "read", m_read, MRB_ARGS_REQ(1));
}

static void set_switches(mrb_state *mrb, const lr_ruby_in *in) {
    for (size_t i = 0; i + 1 < in->rd_n; i += 2) {
        mrb_value name = mrb_str_new_lit(mrb, "$");
        mrb_str_cat(mrb, name, in->rd[i].s, in->rd[i].n);
        mrb_gv_set(mrb, mrb_intern_str(mrb, name), mrb_str_new(mrb, in->rd[i + 1].s, (mrb_int)in->rd[i + 1].n));
    }
}

void lr_ruby_trace(void *ctx, const lr_ruby_in *in) {
    static const char no_memory[] = "the memory cap refused an allocation";
    run *r = mrb_basic_alloc_func(NULL, sizeof(run));
    if (!r) return;
    memset(r, 0, sizeof *r);
    r->ctx = ctx;
    r->budget = in->budget;
    lr_mem_begin(in->mem_cap);
    mrb_state *mrb = mrb_open();
    if (!mrb) {
        lr_mem_end();
        lr_error(ctx, LR_ERR_MEMORY, (lr_where){0}, no_memory, sizeof no_memory - 1);
        mrb_basic_alloc_func(r, 0);
        return;
    }
    mrb->ud = r;
    define_lr(mrb);
    set_switches(mrb, in);
    load_source(mrb, prelude_name, in->prelude.s, in->prelude.n);
    report(mrb, r);
    r->proxy = mrb_class_get(mrb, "LRProxy");
    r->length = mrb_class_get(mrb, "LRLength");
    r->budget_exc = mrb_class_get(mrb, "LRBudget");
    r->denied_exc = mrb_class_get(mrb, "LRDenied");
    r->id_sym = mrb_intern_lit(mrb, "@id");
    r->um_sym = mrb_intern_lit(mrb, "@um");
    r->dbu_sym = mrb_intern_lit(mrb, "@dbu");

    mrb->code_fetch_hook = fetch_hook;
    load_source(mrb, in->path.s, in->deck.s, in->deck.n);
    mrb->code_fetch_hook = NULL;
    int refused = lr_mem_end(); /* reporting below runs uncapped */
    report(mrb, r);
    if (refused && !r->memory_reported)
        lr_error(ctx, LR_ERR_MEMORY, (lr_where){0}, no_memory, sizeof no_memory - 1);
    mrb_close(mrb);
    mrb_basic_alloc_func(r, 0);
}
