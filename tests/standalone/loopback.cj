import std.net.*

main(): Int64 {
    let server = TcpServerSocket(bindAt: 0)
    server.bind()
    let addr = server.localAddress
    let task = spawn {
        let socket = server.accept()
        let buf = Array<Byte>(4, repeat: 0)
        let n = socket.read(buf)
        socket.write(buf)
        socket.close()
        n
    }
    let client = TcpSocket("127.0.0.1", (addr as IPSocketAddress).getOrThrow().port)
    client.connect()
    client.write("ping".toArray())
    let buf = Array<Byte>(4, repeat: 0)
    let n = client.read(buf)
    client.close()
    server.close()
    println(String.fromUtf8(buf))
    return if (task.get() == 4 && n == 4 && String.fromUtf8(buf) == "ping") { 0 } else { 1 }
}
