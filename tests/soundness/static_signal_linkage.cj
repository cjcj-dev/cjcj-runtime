// libc signal calls must reach libc when the runtime is linked into the
// executable. A runtime definition of the same name would be exported by the
// executable and resolve back to itself.
import std.env.getStdOut
import std.process.*
import std.sync.*

foreign func getpid(): Int32
foreign func kill(pid: Int32, sig: Int32): Int32
foreign func signal(sig: Int32, handler: UIntNative): UIntNative
foreign func sigprocmask(how: Int32, set: CPointer<SigSet>, old: CPointer<SigSet>): Int32
foreign func sigaction(sig: Int32, act: CPointer<LibcAction>, old: CPointer<LibcAction>): Int32
foreign func CJ_MCC_AddSignalHandler(sig: Int32, action: CPointer<RuntimeAction>): Unit
foreign func CJ_MCC_RemoveSignalHandler(sig: Int32, handler: Handler): Unit
foreign func AddHandlerToSignalStack(sig: Int32, action: CPointer<RuntimeAction>): Unit
foreign func RemoveHandlerFromSignalStack(sig: Int32, handler: Handler): Unit

type Handler = CFunc<(Int32, CPointer<Unit>, CPointer<Unit>) -> Bool>

@C
struct SigSet {
    var bits = VArray<UInt64, $16>(repeat: 0)
}

@C
struct LibcAction {
    var handler: UIntNative = 0
    var mask = SigSet()
    var flags: Int32 = 0
    var restorer: UIntNative = 0
}

// SignalAction in Cangjie.h.
@C
struct RuntimeAction {
    let handler: Handler
    let mask = SigSet()
    let flags: UInt64 = 0
    init(handler: Handler) { this.handler = handler }
}

const SIG_DFL: UIntNative = 0
const SIG_IGN: UIntNative = 1
const SIG_BLOCK: Int32 = 0
const SIG_UNBLOCK: Int32 = 1
const SIGUSR1: Int32 = 10
const SIGUSR2: Int32 = 12
const SIGWINCH: Int32 = 28

let hits = AtomicInt64(0)

@C
func count(_: Int32, _: CPointer<Unit>, _: CPointer<Unit>): Bool {
    hits.fetchAdd(1)
    true
}

func check(what: String, ok: Bool): Unit {
    if (!ok) { throw Exception(what) }
}

func disposition(sig: Int32): UIntNative {
    var current = LibcAction()
    check("sigaction query", unsafe { sigaction(sig, CPointer<LibcAction>(), inout current) } == 0)
    current.handler
}

func libcSignal(): Unit {
    check("signal returns the default", unsafe { signal(SIGUSR2, SIG_IGN) } == SIG_DFL)
    check("sigaction sees signal()", disposition(SIGUSR2) == SIG_IGN)
    check("kill", unsafe { kill(getpid(), SIGUSR2) } == 0)
    check("signal returns the previous handler", unsafe { signal(SIGUSR2, SIG_DFL) } == SIG_IGN)
}

func libcSigprocmask(): Unit {
    // The task can move to another thread between two calls, so allow retries.
    for (_ in 0..20) {
        var set = SigSet()
        var old = SigSet()
        set.bits[0] = 1u64 << (SIGWINCH - 1)
        check("SIG_BLOCK", unsafe { sigprocmask(SIG_BLOCK, inout set, CPointer<SigSet>()) } == 0)
        check("SIG_UNBLOCK", unsafe { sigprocmask(SIG_UNBLOCK, inout set, inout old) } == 0)
        if ((old.bits[0] & set.bits[0]) != 0) { return }
    }
    throw Exception("sigprocmask does not change the mask")
}

func libcSigaction(): Unit {
    var ignore = LibcAction()
    var old = LibcAction()
    ignore.handler = SIG_IGN
    check("sigaction", unsafe { sigaction(SIGUSR2, inout ignore, inout old) } == 0)
    check("sigaction old", old.handler == SIG_DFL)
    check("sigaction installs", disposition(SIGUSR2) == SIG_IGN)
    check("sigaction restore", unsafe { sigaction(SIGUSR2, inout old, CPointer<LibcAction>()) } == 0)
}

func awaitHits(want: Int64): Unit {
    check("kill", unsafe { kill(getpid(), SIGUSR1) } == 0)
    for (_ in 0..500) {
        if (hits.load() == want) { return }
        sleep(10 * Duration.millisecond)
    }
    throw Exception("handler ran ${hits.load()} times, want ${want}")
}

func runtimeHandlers(): Unit {
    var action = RuntimeAction(count)
    unsafe { CJ_MCC_AddSignalHandler(SIGUSR1, inout action) }
    check("the runtime owns SIGUSR1", disposition(SIGUSR1) > SIG_IGN)
    awaitHits(1)
    unsafe {
        CJ_MCC_RemoveSignalHandler(SIGUSR1, count)
        AddHandlerToSignalStack(SIGUSR1, inout action)
    }
    awaitHits(2)
    unsafe { RemoveHandlerFromSignalStack(SIGUSR1, count) }
}

// The child resets its signal mask before exec.
func subprocess(): Unit {
    let (rc, out, _) = executeWithOutput("/bin/echo", ["child"])
    check("subprocess", rc == 0 && String.fromUtf8(out) == "child\n")
}

main(args: Array<String>): Int64 {
    let steps = [("signal", libcSignal), ("sigprocmask", libcSigprocmask), ("sigaction", libcSigaction),
        ("handlers", runtimeHandlers), ("subprocess", subprocess)]
    for ((name, step) in steps where args.isEmpty() || args[0] == name) {
        println(name)
        getStdOut().flush()
        step()
    }
    println("ok")
    return 0
}
