/* The C side of the deck interpreters: what ruby_host.c and tcl_host.c call in Zig
 * (trace.zig exports these) and the memory cap both interpreters allocate through.
 * Every string is (pointer, length) and is copied by the callee before it returns. */
#ifndef LR_HOST_H
#define LR_HOST_H

#include <stddef.h>
#include <stdint.h>

/* One argument value, flattened in preorder: a LIST of `count` items or a HASH of `count`
 * key/value pairs is followed by its items; a RANGE by its two ends (i = 1: exclusive). */
enum lr_tag {
    LR_PROXY, LR_INT, LR_FLOAT, LR_STR, LR_SYM, LR_NIL, LR_TRUE, LR_FALSE,
    LR_LIST, LR_HASH, LR_RANGE, LR_LENGTH, LR_OPAQUE,
};

typedef struct lr_val {
    uint32_t tag;   /* enum lr_tag */
    uint32_t count; /* LIST, HASH: direct children */
    int64_t i;      /* PROXY id, INT value, RANGE exclusive flag */
    double f;       /* FLOAT; LENGTH: the micron part */
    double f2;      /* LENGTH: the dbu part */
    const char *s;  /* STR, SYM, OPAQUE (class name) */
    size_t n;
} lr_val;

/* Error kinds, the same order as trace.zig's `ErrorKind`. */
enum lr_err { LR_ERR_ERROR, LR_ERR_BUDGET, LR_ERR_MEMORY, LR_ERR_DENIED, LR_ERR_NOT_FOUND };

typedef struct lr_where {
    const char *file;
    size_t file_n;
    int32_t line;
} lr_where;

/* One recorded call. `recv` < 0 means no receiver (decisions have none). */
typedef struct lr_call {
    lr_where at;
    const char *op;
    size_t op_n;
    int64_t recv;
    const lr_val *args;
    size_t args_n;
} lr_call;

/* An include: `name`, relative to the directory of `from` (NULL: the deck), with `ext`
 * appended when `name` has no extension. On success `path` (NUL-terminated) and `bytes`
 * are set, valid until the trace ends. */
typedef struct lr_request {
    const char *name;
    size_t name_n;
    const char *from;
    size_t from_n;
    const char *ext;
    const char *path;
    size_t path_n;
    const char *bytes;
    size_t bytes_n;
} lr_request;

/* Implemented in Zig (trace.zig). lr_row returns the new row's id; lr_include returns -1
 * on success or the enum lr_err refusing it (only LR_ERR_DENIED, LR_ERR_NOT_FOUND). */
uint32_t lr_row(void *ctx, const lr_call *call);
void lr_decision(void *ctx, const lr_call *call);
void lr_error(void *ctx, int32_t kind, lr_where at, const char *msg, size_t msg_n);
int32_t lr_include(void *ctx, lr_request *req);

/* cap_alloc.c: the memory cap, per thread. `begin` allows `cap` bytes beyond what is
 * allocated now (0: no cap); `end` returns 1 when an allocation was refused since. */
void lr_mem_begin(size_t cap);
int lr_mem_end(void);
void *lr_mem_realloc(void *p, size_t n);

/* The interpreters. `rd` holds rd_n key/value pairs, keys at even indices. */
typedef struct lr_str {
    const char *s;
    size_t n;
} lr_str;

typedef struct lr_ruby_in {
    lr_str deck, path, prelude;
    const lr_str *rd;
    size_t rd_n;
    uint64_t budget;
    size_t mem_cap;
} lr_ruby_in;

typedef struct lr_tcl_in {
    lr_str deck, path, prelude;
    const lr_str *rd;
    size_t rd_n;
    const lr_str *cells;
    size_t cells_n;
    const lr_str *library; /* name/content pairs of the embedded script library */
    size_t library_n;
    lr_str symbolic_cell, cells_regexp;
    uint64_t budget;
    uint64_t time_ms;
    size_t mem_cap;
    int32_t blackbox;
} lr_tcl_in;

void lr_ruby_trace(void *ctx, const lr_ruby_in *in);
void lr_tcl_trace(void *ctx, const lr_tcl_in *in);

#endif
