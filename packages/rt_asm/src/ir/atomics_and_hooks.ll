; Native rt_asm ABI. The build supplies the triple and data layout.
; Loads are at least acquire, stores at least release. Order 5 is seq_cst.
; RMW operations return the observed value, including on a failed strong CAS.

define i32 @cj_atomic_load_u32(ptr %p, i32 %order) {
  %v = load atomic i32, ptr %p seq_cst, align 4
  ret i32 %v
}

define void @cj_atomic_store_u32(ptr %p, i32 %v, i32 %order) {
  %sc = icmp eq i32 %order, 5
  br i1 %sc, label %strong, label %release
strong:
  store atomic i32 %v, ptr %p seq_cst, align 4
  ret void
release:
  store atomic i32 %v, ptr %p release, align 4
  ret void
}

define i32 @cj_atomic_cas_u32(ptr %p, i32 %expected, i32 %desired) {
  %pair = cmpxchg ptr %p, i32 %expected, i32 %desired seq_cst seq_cst, align 4
  %old = extractvalue { i32, i1 } %pair, 0
  ret i32 %old
}

define i32 @cj_atomic_xchg_u32(ptr %p, i32 %v) {
  %old = atomicrmw xchg ptr %p, i32 %v seq_cst, align 4
  ret i32 %old
}

define i32 @cj_atomic_fetch_add_u32(ptr %p, i32 %v) {
  %old = atomicrmw add ptr %p, i32 %v seq_cst, align 4
  ret i32 %old
}

define i32 @cj_atomic_fetch_or_u32(ptr %p, i32 %v) {
  %old = atomicrmw or ptr %p, i32 %v seq_cst, align 4
  ret i32 %old
}

define i32 @cj_atomic_fetch_and_u32(ptr %p, i32 %v) {
  %old = atomicrmw and ptr %p, i32 %v seq_cst, align 4
  ret i32 %old
}

define i64 @cj_atomic_load_u64(ptr %p, i32 %order) {
  %v = load atomic i64, ptr %p seq_cst, align 8
  ret i64 %v
}

define void @cj_atomic_store_u64(ptr %p, i64 %v, i32 %order) {
  %sc = icmp eq i32 %order, 5
  br i1 %sc, label %strong, label %release
strong:
  store atomic i64 %v, ptr %p seq_cst, align 8
  ret void
release:
  store atomic i64 %v, ptr %p release, align 8
  ret void
}

define i64 @cj_atomic_cas_u64(ptr %p, i64 %expected, i64 %desired) {
  %pair = cmpxchg ptr %p, i64 %expected, i64 %desired seq_cst seq_cst, align 8
  %old = extractvalue { i64, i1 } %pair, 0
  ret i64 %old
}

define i64 @cj_atomic_xchg_u64(ptr %p, i64 %v) {
  %old = atomicrmw xchg ptr %p, i64 %v seq_cst, align 8
  ret i64 %old
}

define i64 @cj_atomic_fetch_add_u64(ptr %p, i64 %v) {
  %old = atomicrmw add ptr %p, i64 %v seq_cst, align 8
  ret i64 %old
}

define i64 @cj_atomic_fetch_or_u64(ptr %p, i64 %v) {
  %old = atomicrmw or ptr %p, i64 %v seq_cst, align 8
  ret i64 %old
}

define i64 @cj_atomic_fetch_and_u64(ptr %p, i64 %v) {
  %old = atomicrmw and ptr %p, i64 %v seq_cst, align 8
  ret i64 %old
}

define void @cj_atomic_fence_acq() {
  fence acquire
  ret void
}

define void @cj_atomic_fence_rel() {
  fence release
  ret void
}

define void @cj_atomic_fence_seqcst() {
  fence seq_cst
  ret void
}

; rt_obj's compiler ABI uses byte widths. The native link localizes or
; renames these symbols so they cannot interpose on the system libatomic.
@__atomic_load_4 = alias i32 (ptr, i32), ptr @cj_atomic_load_u32
@__atomic_load_8 = alias i64 (ptr, i32), ptr @cj_atomic_load_u64
@__atomic_store_4 = alias void (ptr, i32, i32), ptr @cj_atomic_store_u32
@__atomic_store_8 = alias void (ptr, i64, i32), ptr @cj_atomic_store_u64

define zeroext i16 @__atomic_load_2(ptr %p, i32 %order) {
  %v = load atomic i16, ptr %p seq_cst, align 2
  ret i16 %v
}

define void @__atomic_store_2(ptr %p, i16 %v, i32 %order) {
  store atomic i16 %v, ptr %p seq_cst, align 2
  ret void
}

define zeroext i16 @__atomic_fetch_or_2(ptr %p, i16 %v, i32 %order) {
  %old = atomicrmw or ptr %p, i16 %v seq_cst, align 2
  ret i16 %old
}

define zeroext i16 @__atomic_fetch_and_2(ptr %p, i16 %v, i32 %order) {
  %old = atomicrmw and ptr %p, i16 %v seq_cst, align 2
  ret i16 %old
}

@cj_rt_root_slots_bss = internal global [8 x i64] zeroinitializer, align 64

define ptr @cj_rt_root_slot(i64 %index) {
  %slot = and i64 %index, 7
  %p = getelementptr [8 x i64], ptr @cj_rt_root_slots_bss, i64 0, i64 %slot
  ret ptr %p
}

; Publish initialized tables through the UInt64 foreign ABI.
@g_cj_sync_hooks = internal global i64 0, align 8
@g_cj_sched_hooks = internal global i64 0, align 8
@g_cj_api_hooks = internal global i64 0, align 8

define void @cj_sync_set_hooks(i64 %table) {
  store atomic i64 %table, ptr @g_cj_sync_hooks release, align 8
  ret void
}

define void @cj_sched_set_hooks(i64 %table) {
  store atomic i64 %table, ptr @g_cj_sched_hooks release, align 8
  ret void
}

define void @cj_api_set_hooks(i64 %table) {
  store atomic i64 %table, ptr @g_cj_api_hooks release, align 8
  ret void
}

define internal ptr @lookup_hook(ptr %hooks, i64 %index) alwaysinline {
  %addr = load atomic i64, ptr %hooks acquire, align 8
  %empty = icmp eq i64 %addr, 0
  br i1 %empty, label %missing, label %lookup
missing:
  ret ptr null
lookup:
  %table = inttoptr i64 %addr to ptr
  %slot = getelementptr ptr, ptr %table, i64 %index
  %fn = load ptr, ptr %slot, align 8
  ret ptr %fn
}

; Keep a walkable frame across callbacks, even after whole-runtime LTO.
attributes #0 = { noinline uwtable "frame-pointer"="all" "stackrealign" }

define internal i64 @call3(ptr %fn, i64 %a, i64 %b, i64 %c) alwaysinline {
  %empty = icmp eq ptr %fn, null
  br i1 %empty, label %missing, label %invoke
missing:
  ret i64 0
invoke:
  %r = notail call i64 %fn(i64 %a, i64 %b, i64 %c)
  ret i64 %r
}

define i64 @cj_call_fn3(i64 %addr, i64 %a, i64 %b, i64 %c) #0 {
  %fn = inttoptr i64 %addr to ptr
  %r = call i64 @call3(ptr %fn, i64 %a, i64 %b, i64 %c)
  ret i64 %r
}

define i64 @cj_sync_hook_call(i64 %index, i64 %a, i64 %b, i64 %c) #0 {
  %fn = call ptr @lookup_hook(ptr @g_cj_sync_hooks, i64 %index)
  %r = call i64 @call3(ptr %fn, i64 %a, i64 %b, i64 %c)
  ret i64 %r
}

define internal i64 @call4(ptr %hooks, i64 %index, i64 %a, i64 %b, i64 %c, i64 %d) alwaysinline {
  %fn = call ptr @lookup_hook(ptr %hooks, i64 %index)
  %empty = icmp eq ptr %fn, null
  br i1 %empty, label %missing, label %invoke
missing:
  ret i64 0
invoke:
  %r = notail call i64 %fn(i64 %a, i64 %b, i64 %c, i64 %d)
  ret i64 %r
}

define i64 @cj_sched_hook_call(i64 %index, i64 %a, i64 %b, i64 %c, i64 %d) #0 {
  %r = call i64 @call4(ptr @g_cj_sched_hooks, i64 %index, i64 %a, i64 %b, i64 %c, i64 %d)
  ret i64 %r
}

define i64 @cj_api_hook_call(i64 %index, i64 %a, i64 %b, i64 %c, i64 %d) #0 {
  %r = call i64 @call4(ptr @g_cj_api_hooks, i64 %index, i64 %a, i64 %b, i64 %c, i64 %d)
  ret i64 %r
}

;--- darwin
; Mach-O uses a Cangjie fallback in place of a kernel syscall instruction.
@g_cj_darwin_syscall_handler = internal global i64 0, align 8

define void @cj_darwin_set_syscall_handler(i64 %addr) {
  store atomic i64 %addr, ptr @g_cj_darwin_syscall_handler release, align 8
  ret void
}

declare i64 @cjDarwinSyscall6(i64, i64, i64, i64, i64, i64, i64)

define i64 @cj_sys_syscall6(i64 %nr, i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f) {
  %addr = load atomic i64, ptr @g_cj_darwin_syscall_handler acquire, align 8
  %handler = inttoptr i64 %addr to ptr
  %empty = icmp eq i64 %addr, 0
  %fn = select i1 %empty, ptr @cjDarwinSyscall6, ptr %handler
  %r = musttail call i64 %fn(i64 %nr, i64 %a, i64 %b, i64 %c, i64 %d, i64 %e, i64 %f)
  ret i64 %r
}

;--- bounds
; Only cjNativeStartAndEnd.o owns these empty, 16-byte aligned ELF sections.
@start = private constant [0 x i8] zeroinitializer, section ".cjnative.start", align 16
@end = private constant [0 x i8] zeroinitializer, section ".cjnative.end", align 16
@llvm.compiler.used = appending global [2 x ptr] [ptr @start, ptr @end], section "llvm.metadata"
