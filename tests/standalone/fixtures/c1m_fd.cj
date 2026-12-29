import std.convert.*
import std.runtime.*
import std.sync.*
import std.time.*

@FastNative
foreign func eventfd(initial: UInt32, flags: Int32): Int32
@FastNative
foreign func eventfd_write(fd: Int32, value: UInt64): Int32
@FastNative
foreign func CJ_SchdfdWait(fd: Int32, ev: Int32): Int32
@FastNative
foreign func dup2(src: Int32, dst: Int32): Int32
@FastNative
foreign func close(fd: Int32): Int32
@FastNative
foreign func CJ_SchdfdRegister(fd: Int32): Int32
@FastNative
foreign func CJ_SchdfdRegisterAndNetpollAdd(fd: Int32): Int32
@FastNative
foreign func CJ_SchdfdWaitTimeout(fd: Int32, ev: Int32, ns: UInt64): Int32
@FastNative
foreign func CJ_SchdfdDeregister(fd: Int32): Int32

@FastNative
foreign func eventfd_read(fd: Int32, value: CPointer<UInt64>): Int32
@FastNative
foreign func socketpair(domain: Int32, kind: Int32, protocol: Int32, pair: CPointer<Int32>): Int32
@FastNative
foreign func shutdown(fd: Int32, how: Int32): Int32
@FastNative
foreign func send(fd: Int32, data: CPointer<UInt8>, size: UIntNative, flags: Int32): IntNative

// Both directions are initially ready. Waiting for OUT ensures the poller
// has seen IN. Drain the kernel counter before consuming the latched edge.
func earlyEdge(): Bool {
    unsafe {
        let fd = eventfd(1, 0x800)
        var value = 0u64
        if (fd < 0 || CJ_SchdfdRegisterAndNetpollAdd(fd) != 0 ||
            CJ_SchdfdWaitTimeout(fd, 1, 2000000000) != 0 ||
            eventfd_read(fd, CPointer<UInt64>(inout value)) != 0 || value != 1 ||
            CJ_SchdfdWaitTimeout(fd, 0, 200000000) != 0) { return false }
        // Neither the edge nor a deadline may satisfy a second wait.
        for (_ in 0..2) {
            if (CJ_SchdfdWaitTimeout(fd, 0, 2000000) != 0x10100006) { return false }
        }
        // Alternate signal-before-wait and racing the park callback.
        for (i in 0..512) {
            let signal = spawn { unsafe { eventfd_write(fd, 1) } }
            if (i % 2 == 0 && signal.get() != 0) { return false }
            if (CJ_SchdfdWaitTimeout(fd, 0, 2000000000) != 0 || signal.get() != 0 ||
                eventfd_read(fd, CPointer<UInt64>(inout value)) != 0 || value != 1) { return false }
        }
        // Retire the registration with an edge in flight or still latched.
        // Re-register an empty counter at the same index. No old IN may leak.
        for (_ in 0..32) {
            if (eventfd_write(fd, 1) != 0 || CJ_SchdfdDeregister(fd) != 0 ||
                eventfd_read(fd, CPointer<UInt64>(inout value)) != 0 ||
                CJ_SchdfdRegisterAndNetpollAdd(fd) != 0 ||
                CJ_SchdfdWaitTimeout(fd, 0, 2000000) != 0x10100006) { return false }
        }
        return CJ_SchdfdDeregister(fd) == 0 && close(fd) == 0
    }
}

// Fill the send queue before ADD so there is no EPOLLOUT. A peer
// half-close must release both directions even though it reads no data.
func halfClose(): Bool {
    unsafe {
        var pair = VArray<Int32, $2>(repeat: -1)
        if (socketpair(1, 0x801, 0, CPointer<Int32>(inout pair)) != 0) { return false }
        let fd = pair[0]
        var data = VArray<UInt8, $1024>(repeat: 0)
        while (send(fd, CPointer<UInt8>(inout data), 1024, 0) > 0) {}
        if (CJ_SchdfdRegisterAndNetpollAdd(fd) != 0) { return false }
        let r = spawn { unsafe { CJ_SchdfdWaitTimeout(fd, 0, 2000000000) } }
        let w = spawn { unsafe { CJ_SchdfdWaitTimeout(fd, 1, 2000000000) } }
        let start = MonoTime.now()
        while (getBlockingThreadCount() < 2) {
            if ((MonoTime.now() - start).toNanoseconds() > 2000000000) { return false }
            sleep(Duration.millisecond)
        }
        if (shutdown(pair[1], 1) != 0 || r.get() != 0 || w.get() != 0) { return false }
        return CJ_SchdfdDeregister(fd) == 0 && close(fd) == 0 && close(pair[1]) == 0
    }
}

// With eight Ps this forces at least one heap past its initial 256 slots.
// Leave half the long waits pending while cancelling and rearming the
// others. A short deadline must not wait behind the old heap minimum.
func deadlineBatch(): Bool {
    let count = 2304
    let fds = Array<Int32>(count, { _ => unsafe { eventfd(0, 0x800) } })
    for (fd in fds) {
        if (fd < 0 || unsafe { CJ_SchdfdRegisterAndNetpollAdd(fd) } != 0) { return false }
    }
    let tasks = Array<Future<Bool>>(count, { i =>
        let fd = fds[i]
        spawn {
            unsafe {
                var value = 0u64
                let ns = if (i % 2 == 0) { 10000000000u64 } else { 20000000000u64 }
                CJ_SchdfdWaitTimeout(fd, 0, ns) == 0 &&
                    eventfd_read(fd, CPointer<UInt64>(inout value)) == 0 && value == 1 &&
                    (i % 2 == 0 || CJ_SchdfdWaitTimeout(fd, 0, 500000) == 0x10100006)
            }
        }
    })
    while (getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    for (parity in [1, 0]) {
        for (i in 0..count) {
            if (i % 2 == parity && unsafe { eventfd_write(fds[i], 1) } != 0) { return false }
        }
        for (i in 0..count) {
            if (i % 2 == parity && !tasks[i].get()) { return false }
        }
    }
    for (fd in fds) {
        if (unsafe { CJ_SchdfdDeregister(fd) != 0 || close(fd) != 0 }) { return false }
    }
    println("timed eventfds=${count} shorter deadlines and cancellation passed")
    return true
}

// Park one CJThread per distinct kernel poll descriptor before starting I/O.
func epollFanout(count: Int64): Int64 {
    let fds = Array<Int32>(count, { _ => unsafe { eventfd(0, 0) } })
    for (fd in fds) {
        if (fd < 0 || unsafe { CJ_SchdfdRegisterAndNetpollAdd(fd) } != 0) { return 12 }
    }
    let arrived = AtomicInt64(0)
    let tasks = Array<Future<Int32>>(count, { i =>
        let fd = fds[i]
        spawn {
            arrived.fetchAdd(1)
            unsafe { CJ_SchdfdWait(fd, 0) }
        }
    })
    while (arrived.load() < count || getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    let start = MonoTime.now()
    for (fd in fds) {
        if (unsafe { eventfd_write(fd, 1) } != 0) { return 13 }
    }
    for (task in tasks) {
        if (task.get() != 0) { return 14 }
    }
    let ns = (MonoTime.now() - start).toNanoseconds()
    for (fd in fds) {
        if (unsafe { CJ_SchdfdDeregister(fd) != 0 || close(fd) != 0 }) { return 15 }
    }
    println("epoll waiters=${count} signal+join_ns=${ns}")
    return 0
}

// Use real pollable descriptors where RLIMIT_NOFILE permits. Also exercise
// the table independently of the kernel's limit, including the last slot.
main(args: Array<String>): Int64 {
    if (args.size == 1) { return epollFanout(Int64.parse(args[0])) }
    if (!earlyEdge()) { return 16 }
    if (!halfClose()) { return 17 }
    if (!deadlineBatch()) { return 18 }
    println("early edge, repeated waits, stale events and half-close passed")
    let fds: Array<Int32> = [0, 1024, 65535, 65536, 100000, 200000, 1000000, 1048576, 2000000, 2097151]
    unsafe {
        if (CJ_SchdfdRegister(-1) == 0 || CJ_SchdfdRegister(2097152) == 0) { return 1 }
        let ready = eventfd(1, 0)
        if (ready < 0) { return 2 }
        var highest = 0i32
        var real = 0
        for (fd in fds) {
            for (_ in 0..2) {
                if (CJ_SchdfdRegister(fd) != 0 || CJ_SchdfdRegister(fd) == 0 ||
                    CJ_SchdfdDeregister(fd) != 0 || CJ_SchdfdDeregister(fd) == 0) { return 3 }
            }
            if (dup2(ready, fd) != fd) { continue }
            highest = fd
            real++
            for (_ in 0..4) {
                if (CJ_SchdfdRegisterAndNetpollAdd(fd) != 0 ||
                    CJ_SchdfdWaitTimeout(fd, 0, 2000000000) != 0 ||
                    CJ_SchdfdDeregister(fd) != 0) { return 4 }
            }
            if (close(fd) != 0) { return 5 }
        }
        println("FD boundaries=${fds.size} real eventfds=${real}")
        if (real == 0) { return 6 }
        // Close under a parked waiter and immediately reuse the same number.
        let empty = eventfd(0, 0)
        if (empty < 0 || empty == highest) { return 8 }
        for (_ in 0..32) {
            if (dup2(empty, highest) != highest || CJ_SchdfdRegisterAndNetpollAdd(highest) != 0) { return 9 }
            let fd = highest
            let waiter = spawn { unsafe { CJ_SchdfdWaitTimeout(fd, 0, 5000000000) } }
            while (getBlockingThreadCount() == 0) { sleep(Duration.millisecond) }
            if (CJ_SchdfdDeregister(fd) != 0 || dup2(ready, fd) != fd ||
                CJ_SchdfdRegisterAndNetpollAdd(fd) != 0 || waiter.get() != 0x10100004 ||
                CJ_SchdfdWaitTimeout(fd, 0, 2000000000) != 0 ||
                CJ_SchdfdDeregister(fd) != 0 || close(fd) != 0) { return 10 }
        }
        if (close(empty) != 0 || close(ready) != 0) { return 11 }
    }
    // Many threads racing the first allocation of the same leaf and entry.
    let slot = 1888888i32
    for (_ in 0..64) {
        let contenders = Array<Future<Int32>>(16, { _ =>
            spawn { unsafe { CJ_SchdfdRegister(slot) } }
        })
        var wins = 0
        for (task in contenders) {
            if (task.get() == 0) { wins++ }
        }
        if (wins != 1 || unsafe { CJ_SchdfdDeregister(slot) } != 0) { return 7 }
    }
    return 0
}
