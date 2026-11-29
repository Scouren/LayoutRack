/* The memory cap: every mruby and Tcl allocation goes through lr_mem_realloc, which keeps
 * a 16-byte size header so frees can be counted, and refuses (returns NULL) once the bytes
 * in use would pass the cap set by lr_mem_begin. mruby then raises NoMemoryError; Tcl
 * panics, which tcl_host.c turns into a `memory` error row. Counters are per thread. */
#include <stdlib.h>
#include <string.h>

#include "host.h"

#define HEADER 16

static _Thread_local size_t used;
static _Thread_local size_t limit; /* 0: no cap */
static _Thread_local int refused;

void lr_mem_begin(size_t cap) {
    limit = cap ? used + cap : 0;
    refused = 0;
}

int lr_mem_end(void) {
    limit = 0;
    return refused;
}

void *lr_mem_realloc(void *p, size_t n) {
    size_t old = 0;
    char *base = NULL;
    if (p) {
        base = (char *)p - HEADER;
        memcpy(&old, base, sizeof old);
    }
    if (n == 0) {
        used -= old;
        free(base);
        return NULL;
    }
    if (n > ((size_t)-1) / 2 || (limit && used - old + n > limit)) {
        refused = 1;
        return NULL;
    }
    char *q = realloc(base, n + HEADER);
    if (!q) {
        refused = 1;
        return NULL;
    }
    used = used - old + n;
    memcpy(q, &n, sizeof n);
    return q + HEADER;
}

/* mruby (vendor/mruby is built with MRB_NO_DEFAULT_ALLOCF, see tools/mruby-4.0.0.patch). */
void *mrb_basic_alloc_func(void *p, size_t n) { return lr_mem_realloc(p, n); }

/* Tcl (built without generic/tclAlloc.c, so these are its allocator; unthreaded, so
 * USE_TCLALLOC is 0 and nothing else calls malloc for Tcl objects). */
char *TclpAlloc(unsigned int n) { return lr_mem_realloc(NULL, n ? n : 1); }
void TclpFree(char *p) { lr_mem_realloc(p, 0); }
char *TclpRealloc(char *p, unsigned int n) { return lr_mem_realloc(p, n ? n : 1); }
