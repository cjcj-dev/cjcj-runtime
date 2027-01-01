import std.env.*
import std.net.*
import std.runtime.*

// Linux abstract sockets exercise the off-heap SocketBuffer implementation.
// TcpSocket uses the separate nonblocking read + wait API in this SDK.
main(): Int64 {
    let path = "\0cj-socket-${getProcessId()}"
    let server = UnixServerSocket(bindAt: path)
    server.bind()
    try {
        let _ = server.accept(timeout: Duration.millisecond * 5)
        return 1
    } catch (_: SocketTimeoutException) { println("accept expired") }

    let count = 2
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
    if (passed != count) { return 2 }

    let peer = UnixSocket(path)
    peer.connect()
    let socket = server.accept()
    socket.readTimeout = Duration.millisecond * 5
    let input = Array<Byte>(1, repeat: 0)
    try {
        let _ = socket.read(input)
        return 3
    } catch (_: SocketTimeoutException) { println("read expired") }
    peer.write([17])
    if (socket.read(input) != 1 || input[0] != 17) { return 4 }
    socket.sendBufferSize = 4096
    socket.writeTimeout = Duration.millisecond * 30
    let large = Array<Byte>(1048576, repeat: 43)
    try {
        socket.write(large)
        return 5
    } catch (_: SocketTimeoutException) { println("write expired") }
    socket.close()
    peer.close()
    let waiter = spawn {
        try {
            let _ = server.accept()
            false
        } catch (_: SocketException) { true }
    }
    while (getBlockingThreadCount() == 0) { sleep(Duration.millisecond) }
    server.close()
    if (!waiter.get()) { return 6 }
    println("accept, read and write deadlines and listener close passed")
    return tcpFragments()
}

// Exercise the SDK split TCP read/wait ABI. Read in fragments smaller
// than a provided buffer, reusing the descriptor after an expired deadline.
func tcpFragments(): Int64 {
    let server = TcpServerSocket(bindAt: 0)
    server.bind()
    let port = (server.localAddress as IPSocketAddress).getOrThrow().port
    let block = Array<Byte>(65536, { i => UInt8(i % 251) })
    let input = Array<Byte>(317, repeat: 0)
    let client = TcpSocket("127.0.0.1", port)
    client.connect()
    let socket = server.accept()
    socket.readTimeout = Duration.millisecond * 5
    try {
        let _ = socket.read(input)
        return 12
    } catch (_: SocketTimeoutException) { println("TCP read expired") }
    socket.readTimeout = Duration.second * 10
    let sender = spawn {
        client.write(block)
        client.close()
    }
    var offset = 0
    while (true) {
        let n = socket.read(input)
        if (n == 0) { break }
        for (j in 0..n) {
            if (input[j] != block[(offset + j) % block.size]) { return 7 }
        }
        offset += n
        if (offset == n) { gc(heavy: true) }
    }
    sender.get()
    socket.close()
    if (offset != block.size) { return 8 }

    // Keep several reads armed as other tasks submit sends. Overwrite
    // each borrowed send buffer immediately and check ordering at the peer.
    let peers = Array<(TcpSocket, TcpSocket)>(2, { _ =>
        let peer = TcpSocket("127.0.0.1", port)
        peer.connect()
        let reader = server.accept()
        reader.readTimeout = Duration.second * 10
        peer.readTimeout = Duration.second * 10
        (peer, reader)
    })
    let echoes = Array<Future<Bool>>(peers.size, { i =>
        let reader = peers[i][1]
        spawn {
            let bytes = Array<Byte>(1, repeat: 0)
            for (j in 0..2) {
                if (reader.read(bytes) != 1 || bytes[0] != UInt8(i + j)) { return false }
                reader.write(bytes)
                bytes[0] = 255
            }
            true
        }
    })
    let clients = Array<Future<Bool>>(peers.size, { i =>
        let peer = peers[i][0]
        spawn {
            let bytes = Array<Byte>(1, repeat: 0)
            for (j in 0..2) {
                bytes[0] = UInt8(i + j)
                peer.write(bytes)
                bytes[0] = 255
                if (peer.read(bytes) != 1 || bytes[0] != UInt8(i + j)) { return false }
            }
            true
        }
    })
    for (i in 0..peers.size) {
        if (!clients[i].get() || !echoes[i].get()) { return 11 }
        peers[i][0].close()
        peers[i][1].close()
    }

    // Reuse the same small set of descriptors. Alternate closing a parked
    // reader with closing while a selected buffer still has unread bytes.
    for (i in 0..4) {
        let peer = TcpSocket("127.0.0.1", port)
        peer.connect()
        let reader = server.accept()
        let task = spawn {
            try {
                let n = reader.read(input)
                if (i % 2 == 0) { n == 0 } else { n > 0 && input[0] == UInt8(i) }
            } catch (_: SocketException) { i % 2 == 0 }
        }
        if (i % 2 == 0) {
            while (getBlockingThreadCount() == 0) { sleep(Duration.millisecond) }
            reader.close()
        } else {
            peer.write(Array<Byte>(8192, repeat: UInt8(i)))
        }
        if (!task.get()) { return 9 }
        if (i % 2 != 0) { reader.close() }
        peer.close()
    }
    let pending = spawn {
        try {
            let _ = server.accept()
            false
        } catch (_: SocketException) { true }
    }
    while (getBlockingThreadCount() == 0) { sleep(Duration.millisecond) }
    server.close()
    if (!pending.get()) { return 10 }
    return 0
}
