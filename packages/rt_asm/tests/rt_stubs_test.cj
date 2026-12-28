// Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
// This source file is part of the Cangjie project, licensed under Apache-2.0
// with Runtime Library Exception.
//
// Freestanding pure-Cangjie live verification driver for `rt_stubs_x86_64.cj`.
// Compiled with `cjc --freestanding -O2`, linked directly with `rt_stubs_x86_64.o`
// + `x86_64.o` + `rt_stubs_test_harness.o` (zero C/C++, zero libc, zero
// libcangjie-runtime.so).

package rt_asm_tests

@FastNative
foreign func probe_callee_saved_stub(): Int64
@FastNative
foreign func probe_local_region_stub(): Int64
@FastNative
foreign func probe_apply_cj_stub(): Int64
@FastNative
foreign func probe_c2n_stub(): Int64
@FastNative
foreign func probe_n2c_and_apply_stubs(): Int64
@FastNative
foreign func probe_i2n_stub(): Int64
@FastNative
foreign func probe_safepoint_and_stackgrow_stubs(): Int64
@FastNative
foreign func probe_restore_context_eh(): Int64
@FastNative
foreign func probe_exclusive_scope_stub(): Int64
@FastNative
foreign func probe_syscall_wrap_stubs(): Int64
@FastNative
foreign func probe_unwind_ranges(): Int64

// Returns 0 if ALL 11 live stub suites pass; otherwise returns
// (suite_index * 1000 + detail_code) so failures pinpoint exact stub & invariant.
@OverflowWrapping
@NoHeapAlloc
@NoStackGrow
@NoWriteBarrierRec
public func test_main(): Int64 {
    var rc: Int64 = 0

    rc = unsafe { probe_callee_saved_stub() }
    if (rc != 0) { return 1000 + rc }

    rc = unsafe { probe_local_region_stub() }
    if (rc != 0) { return 2000 + rc }

    rc = unsafe { probe_apply_cj_stub() }
    if (rc != 0) { return 3000 + rc }

    rc = unsafe { probe_c2n_stub() }
    if (rc != 0) { return 4000 + rc }

    rc = unsafe { probe_n2c_and_apply_stubs() }
    if (rc != 0) { return 5000 + rc }

    rc = unsafe { probe_i2n_stub() }
    if (rc != 0) { return 6000 + rc }

    rc = unsafe { probe_safepoint_and_stackgrow_stubs() }
    if (rc != 0) { return 7000 + rc }

    rc = unsafe { probe_restore_context_eh() }
    if (rc != 0) { return 8000 + rc }

    rc = unsafe { probe_exclusive_scope_stub() }
    if (rc != 0) { return 9000 + rc }

    rc = unsafe { probe_syscall_wrap_stubs() }
    if (rc != 0) { return 10000 + rc }

    rc = unsafe { probe_unwind_ranges() }
    if (rc != 0) { return 11000 + rc }

    return 0
}
