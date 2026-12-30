// Regression test for Wave-3 Bug #1: FE-emitted non-generic and generic Enum
// TypeInfos must run ParseEnumCtor so EnumTypeInfo.constructors and
// EnumConstructorInfo.parameters resolve cleanly without reading Fn code as TI.
import std.reflect.*

public enum Color {
    | Red
    | Rgb(Int64, Int64, Int64)
}

main(): Int64 {
    let colorInfo = (TypeInfo.of<Color>() as EnumTypeInfo).getOrThrow()
    let ctors = colorInfo.constructors
    if (ctors.size != 2) { return 1 }
    var sawRed = false
    var sawRgb = false
    for (c in ctors) {
        if (c.name == "Red") {
            if (c.parameters.size != 0) { return 2 }
            sawRed = true
        } else if (c.name == "Rgb") {
            if (c.parameters.size != 3) { return 3 }
            sawRgb = true
        } else {
            return 4
        }
    }
    if (!sawRed || !sawRgb) { return 5 }

    let optInt = (TypeInfo.of<Option<Int64>>() as EnumTypeInfo).getOrThrow()
    let optIntCtors = optInt.constructors
    if (optIntCtors.size != 2) { return 6 }
    var intSome = 0
    var intNone = 0
    for (c in optIntCtors) {
        if (c.name == "Some" && c.parameters.size == 1) { intSome += 1 }
        else if (c.name == "None" && c.parameters.size == 0) { intNone += 1 }
        else { return 7 }
    }
    if (intSome != 1 || intNone != 1) { return 8 }

    let optObj = (TypeInfo.of<Option<Object>>() as EnumTypeInfo).getOrThrow()
    let optObjCtors = optObj.constructors
    if (optObjCtors.size != 2) { return 9 }
    var objSome = 0
    var objNone = 0
    for (c in optObjCtors) {
        if (c.name == "Some" && c.parameters.size == 1) { objSome += 1 }
        else if (c.name == "None" && c.parameters.size == 0) { objNone += 1 }
        else { return 10 }
    }
    if (objSome != 1 || objNone != 1) { return 11 }
    return 0
}
