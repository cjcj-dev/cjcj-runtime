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
