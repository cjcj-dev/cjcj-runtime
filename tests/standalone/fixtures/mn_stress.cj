import std.net.*
import std.runtime.*
import std.sync.*

class Witness {
    let id: Int64
    let words: Array<Int64>
    init(id: Int64) {
        this.id = id
        words = Array<Int64>(128, { i => id * 131 + i })
    }
    func valid(id: Int64): Bool {
        return this.id == id && words[0] == id * 131 && words[127] == id * 131 + 127
    }
}

main(): Int64 {
    let count = 1000
    let rounds = 12
    let server = TcpServerSocket(bindAt: 0)
    server.bind()
    let port = (server.localAddress as IPSocketAddress).getOrThrow().port
    let lock = Mutex()
    let reached = Array<Int64>(1, repeat: 0)
    let clients = Array<TcpSocket>(count, { _ =>
        let socket = TcpSocket("127.0.0.1", port)
        socket
    })
    let before = getGCCount()
    let tasks = Array<Future<Int64>>(count, { i =>
        clients[i].connect()
        let socket = server.accept()
        spawn {
            let owner = Thread.currentThread
            let keep = Witness(i)
            let buf = Array<Byte>(1, repeat: 0)
            var valid = true
            for (r in 0..rounds) {
                let local = Witness(count * r + i)
                synchronized(lock) { reached[0]++ }
                let n = socket.read(buf)
                synchronized(lock) {
                    if (n != 1 || buf[0] != UInt8(r) || !keep.valid(i) ||
                        !local.valid(count * r + i) || owner.id != Thread.currentThread.id) {
                        valid = false
                    }
                }
                if ((i + r) % 8 == 0) { sleep(Duration.millisecond) }
            }
            socket.close()
            if (valid) { i + 1 } else { 0 }
        }
    })
    server.close()
    for (r in 0..rounds) {
        while (synchronized(lock) { reached[0] } < count * (r + 1)) {
            sleep(Duration.millisecond)
        }
        gc(heavy: r % 2 == 0)
        let buf = Array<Byte>(1, repeat: UInt8(r))
        synchronized(lock) {
            for (client in clients) { client.write(buf) }
            gc(heavy: r % 2 != 0)
        }
    }
    var total = 0
    for (i in 0..count) {
        total += tasks[i].get()
        clients[i].close()
    }
    let cycles = getGCCount() - before
    println("tasks=${count} rounds=${rounds} cycles=${cycles} sum=${total}")
    return if (total == count * (count + 1) / 2 && cycles >= rounds * 2) { 0 } else { 1 }
}
