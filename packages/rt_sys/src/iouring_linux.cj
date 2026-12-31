// Linux UAPI <linux/io_uring.h>, LP64 x86_64 and aarch64.
package rt_sys

@When[os == "Linux" || env == "ohos"]
public const SYS_NR_IO_URING_SETUP: Int64 = 425
@When[os == "Linux" || env == "ohos"]
public const SYS_NR_IO_URING_ENTER: Int64 = 426
@When[os == "Linux" || env == "ohos"]
public const SYS_NR_IO_URING_REGISTER: Int64 = 427
@When[os == "Linux" || env == "ohos"]
public const VMEM_MAP_POPULATE: Int32 = 0x8000

@When[os == "Linux" || env == "ohos"]
public const IORING_PARAMS_FLAGS: UInt64 = 8
@When[os == "Linux" || env == "ohos"]
public const IORING_OFF_SQ_RING: UInt64 = 0
@When[os == "Linux" || env == "ohos"]
public const IORING_OFF_CQ_RING: UInt64 = 0x8000000
@When[os == "Linux" || env == "ohos"]
public const IORING_OFF_SQES: UInt64 = 0x10000000

@When[os == "Linux" || env == "ohos"]
public const IORING_SETUP_COOP_TASKRUN: UInt32 = 0x100
@When[os == "Linux" || env == "ohos"]
public const IORING_SETUP_TASKRUN_FLAG: UInt32 = 0x200
@When[os == "Linux" || env == "ohos"]
public const IORING_SETUP_SINGLE_ISSUER: UInt32 = 0x1000
@When[os == "Linux" || env == "ohos"]
public const IORING_SETUP_DEFER_TASKRUN: UInt32 = 0x2000
@When[os == "Linux" || env == "ohos"]
public const IORING_SQ_CQ_OVERFLOW: UInt32 = 2
@When[os == "Linux" || env == "ohos"]
public const IORING_SQ_TASKRUN: UInt32 = 4
@When[os == "Linux" || env == "ohos"]
public const IORING_FEAT_SINGLE_MMAP: UInt32 = 1
@When[os == "Linux" || env == "ohos"]
public const IORING_FEAT_NODROP: UInt32 = 2
@When[os == "Linux" || env == "ohos"]
public const IORING_FEAT_EXT_ARG: UInt32 = 0x100
@When[os == "Linux" || env == "ohos"]
public const IORING_ENTER_GETEVENTS: UInt32 = 1
@When[os == "Linux" || env == "ohos"]
public const IORING_ENTER_EXT_ARG: UInt32 = 8

@When[os == "Linux" || env == "ohos"]
public const IORING_OP_NOP: UInt8 = 0
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_READ_FIXED: UInt8 = 4
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_WRITE_FIXED: UInt8 = 5
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_POLL_ADD: UInt8 = 6
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_POLL_REMOVE: UInt8 = 7
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_TIMEOUT: UInt8 = 11
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_ACCEPT: UInt8 = 13
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_ASYNC_CANCEL: UInt8 = 14
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_SEND: UInt8 = 26
@When[os == "Linux" || env == "ohos"]
public const IORING_OP_RECV: UInt8 = 27

@When[os == "Linux" || env == "ohos"]
public const IORING_REGISTER_BUFFERS: UInt32 = 0
@When[os == "Linux" || env == "ohos"]
public const IORING_UNREGISTER_BUFFERS: UInt32 = 1
@When[os == "Linux" || env == "ohos"]
public const IORING_REGISTER_PBUF_RING: UInt32 = 22
@When[os == "Linux" || env == "ohos"]
public const IORING_UNREGISTER_PBUF_RING: UInt32 = 23
@When[os == "Linux" || env == "ohos"]
public const IOSQE_BUFFER_SELECT: UInt8 = 0x20
@When[os == "Linux" || env == "ohos"]
public const IORING_CQE_F_BUFFER: UInt32 = 1
@When[os == "Linux" || env == "ohos"]
public const IORING_CQE_F_MORE: UInt32 = 2
@When[os == "Linux" || env == "ohos"]
public const IORING_CQE_BUFFER_SHIFT: UInt32 = 16
@When[os == "Linux" || env == "ohos"]
public const IORING_RECV_MULTISHOT: UInt16 = 2
@When[os == "Linux" || env == "ohos"]
public const IORING_ACCEPT_MULTISHOT: UInt16 = 1
@When[os == "Linux" || env == "ohos"]
public const IORING_POLL_ADD_MULTI: UInt32 = 1

// Used to read the initial process environment without libc.
@When[arch == "x86_64" && (os == "Linux" || env == "ohos")]
public const SYS_NR_OPENAT: Int64 = 257
@When[arch == "aarch64" && (os == "Linux" || env == "ohos")]
public const SYS_NR_OPENAT: Int64 = 56

// Both offset tables are 40 bytes. Values are byte offsets from the
// corresponding mapping, including when SQ and CQ share a mapping.
@When[os == "Linux" || env == "ohos"]
@C
public struct IoSqringOffsets {
    public var head: UInt32 = 0
    public var tail: UInt32 = 0
    public var ringMask: UInt32 = 0
    public var ringEntries: UInt32 = 0
    public var flags: UInt32 = 0
    public var dropped: UInt32 = 0
    public var array: UInt32 = 0
    public var reserved: UInt32 = 0
    public var userAddr: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoCqringOffsets {
    public var head: UInt32 = 0
    public var tail: UInt32 = 0
    public var ringMask: UInt32 = 0
    public var ringEntries: UInt32 = 0
    public var overflow: UInt32 = 0
    public var cqes: UInt32 = 0
    public var flags: UInt32 = 0
    public var reserved: UInt32 = 0
    public var userAddr: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringParams {
    public var sqEntries: UInt32 = 0
    public var cqEntries: UInt32 = 0
    public var flags: UInt32 = 0
    public var sqThreadCpu: UInt32 = 0
    public var sqThreadIdle: UInt32 = 0
    public var features: UInt32 = 0
    public var wqFd: UInt32 = 0
    public var reserved0: UInt32 = 0
    public var reserved1: UInt32 = 0
    public var reserved2: UInt32 = 0
    public var sqOff = IoSqringOffsets() // +40
    public var cqOff = IoCqringOffsets() // +80
}

// Standard 64-byte SQE. Union members share the indicated offsets.
@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringSqe {
    public var opcode: UInt8 = 0
    public var flags: UInt8 = 0
    public var ioprio: UInt16 = 0
    public var fd: Int32 = -1
    public var off: UInt64 = 0       // +8, addr2 for accept
    public var addr: UInt64 = 0
    public var len: UInt32 = 0
    public var opFlags: UInt32 = 0   // +28, poll32_events/msg_flags/accept_flags
    public var userData: UInt64 = 0
    public var bufGroup: UInt16 = 0  // +40, also buf_index
    public var personality: UInt16 = 0
    public var fileIndex: UInt32 = 0
    public var addr3: UInt64 = 0
    public var reserved: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringCqe {
    public var userData: UInt64 = 0
    public var res: Int32 = 0
    public var flags: UInt32 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringBufReg {
    public var ringAddr: UInt64 = 0
    public var ringEntries: UInt32 = 0
    public var bgid: UInt16 = 0
    public var flags: UInt16 = 0
    public var reserved0: UInt64 = 0
    public var reserved1: UInt64 = 0
    public var reserved2: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringGeteventsArg {
    public var sigmask: UInt64 = 0
    public var sigmaskSize: UInt32 = 0
    public var minWaitUsec: UInt32 = 0
    public var ts: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@C
public struct IoUringIovec {
    public var base: UInt64 = 0
    public var len: UInt64 = 0
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysIoUringSetup(entries: UInt32, params: CPointer<IoUringParams>): SysResult {
    return sysSyscall2(SYS_NR_IO_URING_SETUP, Int64(entries), Int64(params.toUIntNative()))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysIoUringEnter(fd: Int32, submit: UInt32, minComplete: UInt32, flags: UInt32,
    arg: UInt64, argSize: UInt64): SysResult {
    return sysSyscall6(SYS_NR_IO_URING_ENTER, Int64(fd), Int64(submit), Int64(minComplete),
        Int64(flags), Int64(arg), Int64(argSize))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysIoUringRegister(fd: Int32, opcode: UInt32, arg: UInt64, count: UInt32): SysResult {
    return sysSyscall4(SYS_NR_IO_URING_REGISTER, Int64(fd), Int64(opcode), Int64(arg), Int64(count))
}

@When[os == "Linux" || env == "ohos"]
@OverflowWrapping @NoHeapAlloc @NoStackGrow @NoWriteBarrierRec
public func sysMmapFd(fd: Int32, length: UInt64, offset: UInt64): SysResult {
    return sysMmap(0u64, length, VMEM_PROT_RW, VMEM_MAP_SHARED | VMEM_MAP_POPULATE, fd, offset)
}
