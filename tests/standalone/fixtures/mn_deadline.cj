import std.net.*
import std.runtime.*

main(): Int64 {
    let server = TcpServerSocket(bindAt: 0)
    server.bind()
    let port = (server.localAddress as IPSocketAddress).getOrThrow().port
    let peer = TcpSocket("127.0.0.1", port)
    peer.connect()
    let socket = server.accept()
    server.close()
    let input = Array<Byte>(1, repeat: 0)
    let output = Array<Byte>(1, repeat: 42)
    var expired = 0
    for (i in 0..64) {
        socket.readTimeout = Duration.millisecond * 2
        try {
            let _ = socket.read(input)
            return 1
        } catch (_: SocketTimeoutException) {
            expired++
        }
        // Reuse the same fd immediately. An old deadline must not wake
        // the next read or consume its readiness notification.
        socket.readTimeout = Duration.second * 2
        let reader = spawn { socket.read(input) }
        sleep(Duration.millisecond)
        if (i % 8 == 0) { gc(heavy: i % 16 == 0) }
        peer.write(output)
        if (reader.get() != 1 || input[0] != 42) { return 2 }
        input[0] = 0
    }
    socket.close()
    peer.close()
    println("expired=${expired} reads=64")
    return if (expired == 64) { 0 } else { 3 }
}
