func descend(depth: Int64): Int64 {
    if (depth == 0) { throw Exception("leaf") }
    return descend(depth - 1) + depth
}

main(): Int64 {
    var caught = 0
    for (i in 0..200) {
        try {
            descend(i % 10 + 1)
        } catch (e: Exception) {
            if (e.message == "leaf") { caught++ }
        }
    }
    println("caught ${caught} nested exceptions")
    return if (caught == 200) { 0 } else { 1 }
}
