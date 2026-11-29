#!/usr/bin/env bash
# Regenerates exec/vendor/mruby/{mruby.c,mruby.h}: the mruby 4.0.0 amalgamation with
# LayoutRack's gem set (tools/mruby-gems.rb) and tools/mruby-4.0.0.patch applied.
# Ruby, rake and a C preprocessor come from the nixpkgs pinned in ../flake.lock; nothing
# here is needed at `zig build` time. Idempotent: the same inputs give the same two files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$here/../vendor/mruby"
version=4.0.0
sha256=e2ea271dbed14e9f2b33df773ae447b747dbc242ce2675022c0a57efea85a7b4
nixpkgs=github:NixOS/nixpkgs/9e92285f211dad236540fd617d7e30e0b99bc0e1

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/mruby.tar.gz" "https://github.com/mruby/mruby/archive/refs/tags/$version.tar.gz"
echo "$sha256  $work/mruby.tar.gz" | sha256sum -c --quiet
tar xzf "$work/mruby.tar.gz" -C "$work"
src="$work/mruby-$version"
patch -d "$src" -p0 --quiet < "$here/mruby-$version.patch"
(cd "$src" && nix shell "$nixpkgs#ruby" "$nixpkgs#gcc" -c \
    env MRUBY_CONFIG="$here/mruby-gems.rb" rake -q amalgam > "$work/rake.log" 2>&1) \
    || { tail -20 "$work/rake.log"; exit 1; }
mkdir -p "$out"
cp "$src/build/host/amalgam/mruby.c" "$src/build/host/amalgam/mruby.h" "$out/"
# Large expanded decks exceed upstream's short relative branches and 8-bit closure
# lengths. Apply the recording host ABI to the final amalgam (including VM and compiler).
patch -d "$out" -p0 --quiet <<'LR_LARGE_DECKS'
--- mruby.h
+++ mruby.h
@@ -5518,4 +5518,5 @@
 
 /* Program data array struct */
+struct lr_long_jump { uint32_t pos; int32_t offset; };
 struct mrb_irep {
   uint16_t nlocals; /* Number of local variables */
@@ -5543,4 +5544,6 @@
   uint16_t rlen;
   uint16_t refcnt;
+  struct lr_long_jump *long_jumps;
+  size_t long_jump_count;
 };
 
@@ -5626,9 +5629,10 @@
   struct mrb_context *cxt; /* if not null, it means that the stack is shared with the call frame */
   mrb_sym mid;
+  uint16_t stack_len;
 };
 
 /* flags (20bits): 1(ZERO):1(separate module):2(visibility):8(cioff/bidx):8(stack_len) */
-#define MRB_ENV_SET_LEN(e,len) ((e)->flags = (((e)->flags & ~0xff)|((unsigned int)(len) & 0xff)))
-#define MRB_ENV_LEN(e) ((mrb_int)((e)->flags & 0xff))
+#define MRB_ENV_SET_LEN(e,len) ((e)->stack_len = (uint16_t)(len))
+#define MRB_ENV_LEN(e) ((mrb_int)(e)->stack_len)
 #define MRB_ENV_CLOSE(e) ((e)->cxt = NULL)
 #define MRB_ENV_ONSTACK_P(e) ((e)->cxt != NULL)
--- mruby.c
+++ mruby.c
@@ -10,4 +10,16 @@
 /* ======== Internal headers ======== */
 /* Forward declarations for amalgamation */
+/* Expanded rule decks can jump more than 32 KiB. Keep short branches and all
+ * embedded library bytecode unchanged. Only overflowing offsets need a table entry. */
+static int32_t
+lr_jump_offset(const mrb_irep *irep, uint32_t pos, uint16_t value)
+{
+  if (value == 0x8000) {
+    for (size_t i = 0; i < irep->long_jump_count; ++i)
+      if (irep->long_jumps[i].pos == pos) return irep->long_jumps[i].offset;
+  }
+  return (int16_t)value;
+}
+
 static void mrb_irep_free(mrb_state *mrb, mrb_irep *irep);
 static mrb_value mrb_class_find_path(mrb_state *mrb, struct RClass *c);
@@ -2205,4 +2217,5 @@
 
   if (irep->flags & MRB_IREP_NO_FREE) return;
+  mrb_free(mrb, irep->long_jumps);
   consolidated = (irep->flags & MRB_IREP_CONSOLIDATED) != 0;
   if (!(irep->flags & MRB_ISEQ_NO_FREE))
@@ -28535,10 +28548,10 @@
 
     CASE(OP_JMP, S) {
-      ci->pc += (int16_t)a;
+      ci->pc += lr_jump_offset(irep, (uint32_t)(ci->pc - irep->iseq - 2), a);
       JUMP;
     }
     CASE(OP_JMPIF, BS) {
       if (mrb_test(regs[a])) {
-        ci->pc += (int16_t)b;
+        ci->pc += lr_jump_offset(irep, (uint32_t)(ci->pc - irep->iseq - 2), b);
         JUMP;
       }
@@ -28547,5 +28560,5 @@
     CASE(OP_JMPNOT, BS) {
       if (!mrb_test(regs[a])) {
-        ci->pc += (int16_t)b;
+        ci->pc += lr_jump_offset(irep, (uint32_t)(ci->pc - irep->iseq - 2), b);
         JUMP;
       }
@@ -28554,5 +28567,5 @@
     CASE(OP_JMPNIL, BS) {
       if (mrb_nil_p(regs[a])) {
-        ci->pc += (int16_t)b;
+        ci->pc += lr_jump_offset(irep, (uint32_t)(ci->pc - irep->iseq - 2), b);
         JUMP;
       }
@@ -28561,5 +28574,5 @@
 
     CASE(OP_JMPUW, S) {
-      a = (uint32_t)((ci->pc - irep->iseq) + (int16_t)a);
+      a = (uint32_t)((ci->pc - irep->iseq) + lr_jump_offset(irep, (uint32_t)(ci->pc - irep->iseq - 2), a));
       CHECKPOINT_RESTORE(RBREAK_TAG_JUMP) {
         struct RBreak *brk = (struct RBreak*)mrb->exc;
@@ -39853,17 +39866,28 @@
  */
 static void
+lr_emit_jump(codegen_scope *s, uint32_t pos, int32_t off)
+{
+  if (off <= INT16_MIN || off > INT16_MAX) {
+    mrb_irep *irep = s->irep;
+    size_t i = 0;
+    for (; i < irep->long_jump_count; ++i)
+      if (irep->long_jumps[i].pos == pos) break;
+    if (i == irep->long_jump_count) {
+      irep->long_jumps = mrb_realloc(s->mrb, irep->long_jumps,
+                                     (i + 1) * sizeof(*irep->long_jumps));
+      irep->long_jump_count++;
+    }
+    irep->long_jumps[i] = (struct lr_long_jump){pos, off};
+    off = INT16_MIN;
+  }
+  emit_S(s, pos, (uint16_t)off);
+}
+
+static void
 gen_jmpdst(codegen_scope *s, uint32_t pc)
 {
-
-  if (pc == JMPLINK_START) {
-    pc = 0;
-  }
-  uint32_t pos2 = s->pc+2;
-  int32_t off = pc - pos2;
-
-  if (off > INT16_MAX || INT16_MIN > off) {
-    codegen_error(s, "too big jump offset");
-  }
-  gen_S(s, (uint16_t)off);
+  uint32_t pos = s->pc;
+  gen_S(s, 0);
+  if (pc != JMPLINK_START) lr_emit_jump(s, pos, pc - s->pc);
 }
 
@@ -40754,20 +40778,9 @@
 dispatch(codegen_scope *s, uint32_t pos0)
 {
-  int32_t pos1;
-  int32_t offset;
-  int16_t newpos;
-
   if (pos0 == JMPLINK_START) return 0;
-
-  pos1 = pos0 + 2;
-  offset = s->pc - pos1;
-  if (offset > INT16_MAX) {
-    codegen_error(s, "too big jmp offset");
-  }
+  int32_t old = lr_jump_offset(s->irep, pos0, PEEK_S(s->iseq+pos0));
   s->lastlabel = s->pc;
-  newpos = (int16_t)PEEK_S(s->iseq+pos0);
-  emit_S(s, pos0, (uint16_t)offset);
-  if (newpos == 0) return 0;
-  return pos1+newpos;
+  lr_emit_jump(s, pos0, s->pc - (pos0 + 2));
+  return old == 0 ? 0 : pos0 + 2 + old;
 }
 
@@ -43657,7 +43670,7 @@
          * The chain uses relative offsets where the end is marked by
          * an offset that points to address 0 (i.e., (pos+2)+offset == 0) */
-        int16_t prev_offset = (int16_t)PEEK_S(s->iseq + left_fail);
+        int32_t prev_offset = lr_jump_offset(s->irep, left_fail, PEEK_S(s->iseq + left_fail));
         int32_t next_addr = (int32_t)(left_fail + 2) + prev_offset;
-        uint32_t prev_link = (next_addr == 0) ? JMPLINK_START : (uint32_t)next_addr;
+        uint32_t prev_link = (prev_offset == 0) ? JMPLINK_START : (uint32_t)next_addr;
         /* Convert JMPNOT to JMPIF */
         s->iseq[left_fail - 2] = OP_JMPIF;
@@ -45844,5 +45857,5 @@
          * (2) JMPNOT is immediately before current position (no code between), and
          * (3) the instruction is actually JMPNOT (not JMP from undefined pinned var) */
-        if ((int32_t)(fail_pos + 2) + (int16_t)PEEK_S(s->iseq+fail_pos) == 0 &&
+        if (fail_pos != JMPLINK_START && PEEK_S(s->iseq+fail_pos) == 0 &&
             fail_pos + 2 == s->pc &&
             s->iseq[fail_pos - 2] == OP_JMPNOT) {
@@ -46205,5 +46218,7 @@
 
   s->lv = nlv;
-  s->sp += (nlv ? node_len(nlv) : 0) + 1;        /* add self */
+  size_t locals = (nlv ? node_len(nlv) : 0) + 1; /* add self */
+  if (locals >= UINT16_MAX) codegen_error(s, "too many local variables");
+  s->sp += (uint16_t)locals;
   s->nlocals = s->nregs = s->sp;
   if (nlv) {
@@ -46248,7 +46263,4 @@
   mrb_irep *irep = s->irep;
 
-  if (s->nlocals > 0xff) {
-    codegen_error(s, "too many local variables");
-  }
   irep->flags = 0;
   if (s->iseq) {
LR_LARGE_DECKS
cp "$src/LICENSE" "$out/LICENSE"
# The sandbox claim, checked on the output: no file, process or socket call survives.
if grep -nE '\b(fopen|popen|system|socket|execv|execl|fork)\s*\(' "$out/mruby.c"; then
    echo "vendor-mruby: a sandbox-breaking call is in mruby.c" >&2; exit 1
fi
wc -c "$out/mruby.c" "$out/mruby.h"
