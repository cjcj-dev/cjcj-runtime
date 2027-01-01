import std.reflect.*
import std.deriving.*

@Annotation
public class Label {
    public let value: Int64
    public const init(value: Int64) { this.value = value }
}

@Derive[ToString]
public class Record {
    @Label[73]
    public var count: Int64 = 42
}

class Payload {
    public var record = Record()
    public var text = "first"
}

main(): Int64 {
    let record = Record()
    let field = ClassTypeInfo.of(record).getInstanceVariable("count")
    if ((field.getValue(record) as Int64).getOrThrow() != 42) { return 1 }
    if (field.findAnnotation<Label>().getOrThrow().value != 73) { return 2 }
    if (record.toString() != "Record(count: 42)") { return 3 }
    let payload = Payload()
    let info = ClassTypeInfo.of(payload)
    let ref = info.getInstanceVariable("record")
    ref.setValue(payload, record)
    if (!refEq((ref.getValue(payload) as Record).getOrThrow(), record)) { return 4 }
    let text = info.getInstanceVariable("text")
    text.setValue(payload, "second")
    if ((text.getValue(payload) as String).getOrThrow() != "second") { return 5 }
    println("verified reflected field, annotation and derived ToString")
    return 0
}
