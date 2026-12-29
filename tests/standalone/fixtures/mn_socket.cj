import std.env.*
import std.net.*
import std.runtime.*

// Linux abstract sockets exercise the off-heap SocketBuffer implementation.
// TcpSocket uses the separate nonblocking read + wait API in this SDK.
main(): Int64 {
    let path = "\0cj-mn-${getProcessId()}"
    let server = UnixServerSocket(bindAt: path)
    server.bind()
    try {
        let _ = server.accept(timeout: Duration.millisecond * 5)
        return 1
    } catch (_: SocketTimeoutException) {}

    let count = 1000
    let pairs = Array<(UnixSocket, UnixSocket)>(count, { _ =>
        let client = UnixSocket(path)
        client.connect()
        (client, server.accept())
    })
    let tasks = Array<Future<Int64>>(count, { i =>
        let reader = pairs[i][1]
        spawn {
            let bytes = Array<Byte>(1, repeat: 0)
            try {
                let n = reader.read(bytes)
                if (i % 2 == 0) { if (n == 0) { 1 } else { 0 } }
                else { if (n == 1 && bytes[0] == 42) { 1 } else { 0 } }
            } catch (_: SocketException) {
                if (i % 2 == 0) { 1 } else { 0 }
            }
        }
    })
    while (getBlockingThreadCount() < count) { sleep(Duration.millisecond) }
    gc(heavy: false)
    gc(heavy: true)
    for (i in 0..count) {
        if (i % 2 == 0) { pairs[i][1].close() }
        else { pairs[i][0].write([42]) }
    }
    var passed = 0
    for (i in 0..count) {
        passed += tasks[i].get()
        if (i % 2 != 0) { pairs[i][1].close() }
        pairs[i][0].close()
    }
    println("parked reads=${passed} closed=500 delivered=500")
    if (passed != count) { return 2 }

    let peer = UnixSocket(path)
    peer.connect()
    let socket = server.accept()
    socket.readTimeout = Duration.millisecond * 5
    let input = Array<Byte>(1, repeat: 0)
    try {
        let _ = socket.read(input)
        return 3
    } catch (_: SocketTimeoutException) {}
    peer.write([17])
    if (socket.read(input) != 1 || input[0] != 17) { return 4 }
    socket.sendBufferSize = 4096
    socket.writeTimeout = Duration.millisecond * 30
    let large = Array<Byte>(1048576, repeat: 43)
    try {
        socket.write(large)
        return 5
    } catch (_: SocketTimeoutException) {}
    socket.close()
    peer.close()
    let waiter = spawn {
        try {
            let _ = server.accept()
            false
        } catch (_: SocketException) { true }
    }
    sleep(Duration.millisecond * 10)
    server.close()
    if (!waiter.get()) { return 6 }
    println("accept, read and write deadlines and listener close passed")
    return 0
}
