/* Tcl host: a master interpreter runs the stub prelude (stubs/netgen.tcl), which creates a
 * safe child for the deck and aliases the child's commands to master procs. The `::lr::`
 * commands defined here report rows to Zig, with the line taken from the child's command
 * frames (TclInfoFrame, the code behind `info frame`), and evaluate deck files in the child
 * the way `source` does (TCL_EVAL_FILE), so frames carry the file and absolute lines.
 * Memory cap: an allocation the cap refuses makes Tcl panic; the panic jumps back here and
 * the run ends with a `memory` row. */
#include <setjmp.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "tclInt.h"
#include "host.h"

#define VALS_MAX 1024

typedef struct run {
    void *ctx;
    const lr_tcl_in *in;
    Tcl_Interp *kid;
    char file[1024]; /* the file of the last `where`, NUL-terminated */
    lr_val vals[VALS_MAX];
} run;

static _Thread_local jmp_buf *panic_jump;
static _Thread_local char panic_msg[256];

static void on_panic(const char *format, ...) {
    va_list ap;
    va_start(ap, format);
    vsnprintf(panic_msg, sizeof panic_msg, format, ap);
    va_end(ap);
    if (panic_jump) longjmp(*panic_jump, 1);
    fprintf(stderr, "%s\n", panic_msg);
}

static int dict_get(Tcl_Obj *d, const char *key, Tcl_Obj **out) {
    Tcl_Obj *k = Tcl_NewStringObj(key, -1);
    Tcl_IncrRefCount(k);
    int ok = Tcl_DictObjGet(NULL, d, k, out) == TCL_OK && *out;
    Tcl_DecrRefCount(k);
    return ok;
}

/* The innermost child frame of type "source": the deck (or included file) line running. */
static lr_where where(run *r) {
    lr_where w = {0};
    if (!r->kid) return w;
    for (CmdFrame *f = ((Interp *)r->kid)->cmdFramePtr; f && !w.file; f = f->nextPtr) {
        Tcl_Obj *d = TclInfoFrame(r->kid, f), *type, *line, *file;
        Tcl_IncrRefCount(d);
        if (dict_get(d, "type", &type) && strcmp(Tcl_GetString(type), "source") == 0 &&
            dict_get(d, "line", &line) && dict_get(d, "file", &file)) {
            int l = 0, n = 0;
            const char *s = Tcl_GetStringFromObj(file, &n);
            Tcl_GetIntFromObj(NULL, line, &l);
            if ((size_t)n >= sizeof r->file) n = sizeof r->file - 1;
            memcpy(r->file, s, (size_t)n);
            r->file[n] = 0;
            w = (lr_where){r->file, (size_t)n, l};
        }
        Tcl_DecrRefCount(d);
    }
    return w;
}

static size_t string_args(run *r, int objc, Tcl_Obj *const objv[]) {
    size_t n = 0;
    for (int i = 0; i < objc && n < VALS_MAX; i++) {
        int len = 0;
        const char *s = Tcl_GetStringFromObj(objv[i], &len);
        r->vals[n++] = (lr_val){.tag = LR_STR, .s = s, .n = (size_t)len};
    }
    return n;
}

/* ::lr::row op ?arg ...? and ::lr::decision op ?arg ...? */
static int c_row(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    if (objc < 2) return TCL_ERROR;
    int op_n = 0;
    const char *op = Tcl_GetStringFromObj(objv[1], &op_n);
    size_t n = string_args(r, objc - 2, objv + 2);
    lr_call call = {where(r), op, (size_t)op_n, -1, r->vals, n};
    lr_row(r->ctx, &call);
    Tcl_ResetResult(interp);
    return TCL_OK;
}

static int c_decision(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    if (objc < 2) return TCL_ERROR;
    int op_n = 0;
    const char *op = Tcl_GetStringFromObj(objv[1], &op_n);
    size_t n = string_args(r, objc - 2, objv + 2);
    lr_call call = {where(r), op, (size_t)op_n, -1, r->vals, n};
    lr_decision(r->ctx, &call);
    Tcl_ResetResult(interp);
    return TCL_OK;
}

static int32_t kind_code(const char *k) {
    if (strcmp(k, "budget") == 0) return LR_ERR_BUDGET;
    if (strcmp(k, "denied") == 0) return LR_ERR_DENIED;
    if (strcmp(k, "memory") == 0) return LR_ERR_MEMORY;
    if (strcmp(k, "not_found") == 0) return LR_ERR_NOT_FOUND;
    return LR_ERR_ERROR;
}

/* ::lr::error kind message */
static int c_error(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    int n = 0;
    (void)interp;
    if (objc != 3) return TCL_ERROR;
    const char *msg = Tcl_GetStringFromObj(objv[2], &n);
    lr_error(r->ctx, kind_code(Tcl_GetString(objv[1])), where(r), msg, (size_t)n);
    return TCL_OK;
}

/* Evaluates `src` in the child as `source` would evaluate the file `path`. */
static int eval_file(Tcl_Interp *kid, const char *path, size_t path_n, const char *src, size_t n) {
    Interp *iPtr = (Interp *)kid;
    Tcl_Obj *p = Tcl_NewStringObj(path, (int)path_n);
    Tcl_Obj *old = iPtr->scriptFile;
    Tcl_IncrRefCount(p);
    iPtr->scriptFile = p;
    Tcl_IncrRefCount(p);
    iPtr->evalFlags |= TCL_EVAL_FILE;
    int result = TclEvalEx(kid, src, (int)n, 0, 1, NULL, src);
    if (iPtr->scriptFile) Tcl_DecrRefCount(iPtr->scriptFile);
    iPtr->scriptFile = old;
    if (result == TCL_RETURN) {
        result = TclUpdateReturnInfo(iPtr);
    } else if (result == TCL_ERROR) {
        Tcl_AppendObjToErrorInfo(kid, Tcl_ObjPrintf("\n    (file \"%s\" line %d)", Tcl_GetString(p),
                                                    Tcl_GetErrorLine(kid)));
    }
    Tcl_DecrRefCount(p);
    return result;
}

static int sandbox_message(const char *m) {
    return strncmp(m, "denied by the sandbox", 21) == 0 ||
           strcmp(m, "command count limit exceeded") == 0 || strcmp(m, "time limit exceeded") == 0;
}

/* ::lr::source: runs the deck in the child and records an error it does not catch.
 * ::lr::source name: the child's `source`, through the include resolver. */
static int c_source(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    const char *path = r->in->path.s, *bytes = r->in->deck.s;
    size_t path_n = r->in->path.n, bytes_n = r->in->deck.n;
    if (objc == 2) {
        int name_n = 0;
        const char *name = Tcl_GetStringFromObj(objv[1], &name_n);
        lr_where at = where(r);
        lr_request req = {.name = name, .name_n = (size_t)name_n, .from = at.file, .from_n = at.file_n, .ext = ""};
        int32_t e = lr_include(r->ctx, &req);
        path = req.path;
        path_n = req.path_n;
        bytes = req.bytes;
        bytes_n = req.bytes_n;
        if (e >= 0) {
            lr_error(r->ctx, e, at, name, (size_t)name_n);
            Tcl_SetObjResult(interp, Tcl_ObjPrintf("denied by the sandbox: source %s", name));
            return TCL_ERROR;
        }
    }
    int result = eval_file(r->kid, path, path_n, bytes, bytes_n);
    Tcl_SetObjResult(interp, Tcl_GetObjResult(r->kid));
    if (objc == 1 && result == TCL_ERROR && !sandbox_message(Tcl_GetString(Tcl_GetObjResult(r->kid)))) {
        int n = 0;
        const char *msg = Tcl_GetStringFromObj(Tcl_GetObjResult(r->kid), &n);
        lr_where at = {path, path_n, Tcl_GetErrorLine(r->kid)};
        lr_error(r->ctx, LR_ERR_ERROR, at, msg, (size_t)n);
    }
    return objc == 1 ? TCL_OK : result;
}

/* ::lr::readfile name: the bytes of the file `name`, through the include resolver (the deck's
 * directory, the working directory and the include roots); the child's read-only `open`. */
static int c_readfile(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    if (objc != 2) return TCL_ERROR;
    int name_n = 0;
    const char *name = Tcl_GetStringFromObj(objv[1], &name_n);
    lr_where at = where(r);
    lr_request req = {.name = name, .name_n = (size_t)name_n, .from = at.file, .from_n = at.file_n, .ext = ""};
    int32_t e = lr_include(r->ctx, &req);
    if (e == LR_ERR_NOT_FOUND) {
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("couldn't open \"%s\": no such file or directory", name));
        return TCL_ERROR;
    }
    if (e >= 0) {
        lr_error(r->ctx, e, at, name, (size_t)name_n);
        Tcl_SetObjResult(interp, Tcl_ObjPrintf("denied by the sandbox: open %s", name));
        return TCL_ERROR;
    }
    Tcl_SetObjResult(interp, Tcl_NewStringObj(req.bytes, (int)req.bytes_n));
    return TCL_OK;
}

/* ::lr::lib name: a file of the embedded script library. */
static int c_lib(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    if (objc != 2) return TCL_ERROR;
    const char *name = Tcl_GetString(objv[1]);
    for (size_t i = 0; i + 1 < r->in->library_n; i += 2) {
        if (strlen(name) == r->in->library[i].n && memcmp(name, r->in->library[i].s, r->in->library[i].n) == 0) {
            Tcl_SetObjResult(interp, Tcl_NewStringObj(r->in->library[i + 1].s, (int)r->in->library[i + 1].n));
            return TCL_OK;
        }
    }
    Tcl_SetObjResult(interp, Tcl_ObjPrintf("no embedded library file %s", name));
    return TCL_ERROR;
}

/* ::lr::setkid name: the safe child the deck runs in. */
static int c_setkid(ClientData cd, Tcl_Interp *interp, int objc, Tcl_Obj *const objv[]) {
    run *r = cd;
    if (objc != 2) return TCL_ERROR;
    r->kid = Tcl_GetChild(interp, Tcl_GetString(objv[1]));
    return r->kid ? TCL_OK : TCL_ERROR;
}

static Tcl_Obj *str_list(const lr_str *s, size_t n) {
    Tcl_Obj *l = Tcl_NewListObj(0, NULL);
    for (size_t i = 0; i < n; i++) Tcl_ListObjAppendElement(NULL, l, Tcl_NewStringObj(s[i].s, (int)s[i].n));
    return l;
}

static void set_inputs(Tcl_Interp *m, const lr_tcl_in *in) {
    Tcl_SetVar2Ex(m, "::lr::deck_text", NULL, Tcl_NewStringObj(in->deck.s, (int)in->deck.n), 0);
    Tcl_SetVar2Ex(m, "::lr::cells", NULL, str_list(in->cells, in->cells_n), 0);
    Tcl_SetVar2Ex(m, "::lr::rd", NULL, str_list(in->rd, in->rd_n), 0);
    Tcl_SetVar2Ex(m, "::lr::symbolic", NULL, Tcl_NewStringObj(in->symbolic_cell.s, (int)in->symbolic_cell.n), 0);
    Tcl_SetVar2Ex(m, "::lr::cells_regexp", NULL, Tcl_NewStringObj(in->cells_regexp.s, (int)in->cells_regexp.n), 0);
    Tcl_SetVar2Ex(m, "::lr::blackbox", NULL, Tcl_NewIntObj(in->blackbox), 0);
    Tcl_SetVar2Ex(m, "::lr::budget", NULL, Tcl_NewWideIntObj((Tcl_WideInt)in->budget), 0);
    Tcl_SetVar2Ex(m, "::lr::time_ms", NULL, Tcl_NewWideIntObj((Tcl_WideInt)in->time_ms), 0);
}

static void run_master(run *r) {
    Tcl_Interp *m = Tcl_CreateInterp();
    Tcl_CreateObjCommand(m, "::lr::row", c_row, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::decision", c_decision, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::error", c_error, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::source", c_source, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::lib", c_lib, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::readfile", c_readfile, r, NULL);
    Tcl_CreateObjCommand(m, "::lr::setkid", c_setkid, r, NULL);
    set_inputs(m, r->in);
    if (Tcl_EvalEx(m, r->in->prelude.s, (int)r->in->prelude.n, TCL_EVAL_GLOBAL) != TCL_OK) {
        int n = 0;
        const char *msg = Tcl_GetStringFromObj(Tcl_GetObjResult(m), &n);
        lr_error(r->ctx, LR_ERR_ERROR, (lr_where){0}, msg, (size_t)n);
    }
    r->kid = NULL;
    Tcl_DeleteInterp(m);
}

/* The linked Tcl has one regexp workspace. A Ruby trace may match while
 * another thread runs a Tcl trace, so serialize those two entry points. */
static atomic_flag tcl_busy = ATOMIC_FLAG_INIT;
static void tcl_lock(void) {
    while (atomic_flag_test_and_set_explicit(&tcl_busy, memory_order_acquire)) {}
}
static void tcl_unlock(void) {
    atomic_flag_clear_explicit(&tcl_busy, memory_order_release);
}

void lr_tcl_trace(void *ctx, const lr_tcl_in *in) {
    tcl_lock();
    static int initialized; /* Tcl is built unthreaded: one thread traces Tcl decks */
    if (!initialized) {
        initialized = 1;
        Tcl_SetPanicProc(on_panic);
        Tcl_FindExecutable(NULL);
    }
    run *r = (run *)TclpAlloc(sizeof(run));
    if (!r) { tcl_unlock(); return; }
    memset(r, 0, sizeof *r);
    r->ctx = ctx;
    r->in = in;
    jmp_buf jump;
    lr_mem_begin(in->mem_cap);
    if (setjmp(jump) == 0) {
        panic_jump = &jump;
        run_master(r);
        panic_jump = NULL;
        if (lr_mem_end()) {
            static const char msg[] = "the memory cap refused an allocation";
            lr_error(ctx, LR_ERR_MEMORY, (lr_where){0}, msg, sizeof msg - 1);
        }
        TclpFree((char *)r);
        tcl_unlock();
        return;
    }
    /* ponytail: the panicked interpreters are abandoned, not deleted: their memory (at most
     * the cap) leaks. Deleting them safely would need Tcl's attempt* allocators everywhere. */
    panic_jump = NULL;
    lr_mem_end();
    lr_error(ctx, LR_ERR_MEMORY, (lr_where){0}, panic_msg, strlen(panic_msg));
    TclpFree((char *)r);
    tcl_unlock();
}
/* Ruby's regexp adapter uses the already vendored Henry Spencer ARE engine. The
 * engine accepts Unicode code units and performs no Tcl command evaluation. */
#include "regex.h"

static int utf16(const char *p, int n, Tcl_UniChar *out, int *byte_index) {
    const char *end = p + n;
    int count = 0;
    Tcl_UniChar c = 0;
    while (p < end) {
        if (byte_index) byte_index[count] = n - (int)(end - p);
        int step = Tcl_UtfToUniChar(p, &c);
        if (step <= 0 || step > end - p) return -1;
        p += step;
        out[count++] = c;
    }
    if (byte_index) byte_index[count] = n;
    return count;
}

static int re_match(const char *pattern, int pn, const char *text, int n, int options,
                int *ranges, int limit) {
    if (pn > 4096 || n > (1 << 20)) return -1;
    Tcl_UniChar *buf = lr_mem_realloc(NULL, ((size_t)n + pn + 2) * sizeof(*buf));
    if (!buf) return -1;
    Tcl_UniChar *input = buf + pn + 1;
    int *positions = lr_mem_realloc(NULL, ((size_t)n + 1) * sizeof(*positions));
    if (!positions) { lr_mem_realloc(buf, 0); return -1; }
    int psize = utf16(pattern, pn, buf, NULL), size = utf16(text, n, input, positions);
    int flags = REG_ADVANCED | REG_NLANCH;
    if (options & 1) flags |= REG_ICASE;
    if (options & 2) flags |= REG_EXPANDED;
    if (!(options & 4)) flags |= REG_NLSTOP;
    regex_t re;
    int result = -1;
    regmatch_t matches[32];
    if (psize >= 0 && size >= 0 && limit <= 32 && TclReComp(&re, buf, psize, flags) == REG_OKAY) {
        int count = (int)re.re_nsub + 1;
        if (count <= limit && !(re.re_info & REG_UBACKREF)) {
            int rc = TclReExec(&re, input, size, NULL, count, matches, 0);
            if (rc == REG_NOMATCH) result = 0;
            if (rc == REG_OKAY) {
                result = count;
                for (int i = 0; i < count; i++) {
                    ranges[2*i] = matches[i].rm_so < 0 ? -1 : positions[matches[i].rm_so];
                    ranges[2*i+1] = matches[i].rm_eo < 0 ? -1 : positions[matches[i].rm_eo];
                }
            }
        }
        TclReFree(&re);
    }
    lr_mem_realloc(positions, 0);
    lr_mem_realloc(buf, 0);
    return result;
}

int lr_re_match(const char *pattern, int pn, const char *text, int n, int options,
                int *ranges, int limit) {
    tcl_lock();
    Tcl_SetPanicProc(on_panic);
    jmp_buf jump;
    int result = -1;
    if (setjmp(jump) == 0) {
        panic_jump = &jump;
        result = re_match(pattern, pn, text, n, options, ranges, limit);
    }
    panic_jump = NULL;
    tcl_unlock();
    return result;
}
