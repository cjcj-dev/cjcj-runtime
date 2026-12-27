package broken

func fail(): Int64 { throw Exception("intentional initializer failure") }
public let number = fail()
