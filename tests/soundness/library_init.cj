foreign {
    func LoadCJLibrary(path: CString): Int32
    func FindCJSymbol(path: CString, name: CString): CPointer<Unit>
    func InitCJLibrary(path: CString): Int32
    func UnloadCJLibrary(path: CString): Int32
}

main(): Int64 {
    unsafe {
        // A failed initializer must not escape to the caller, run twice,
        // or leave an exception pending for the next image.
        let failing = LibC.mallocCString("libthrowing_initializer.so")
        if (LoadCJLibrary(failing) != 0) { return 5 }
        if (InitCJLibrary(failing) == 0 || InitCJLibrary(failing) == 0) { return 6 }
        if (UnloadCJLibrary(failing) != 0) { return 7 }
        LibC.free(failing)

        let path = LibC.mallocCString("libcangjie-std-deriving.so")
        let symbol = LibC.mallocCString("macroCall_a_Derive_std_deriving")
        if (LoadCJLibrary(path) != 0) { return 1 }
        if (FindCJSymbol(path, symbol).isNull()) { return 2 }
        if (InitCJLibrary(path) != 0 || InitCJLibrary(path) != 0) { return 3 }
        if (UnloadCJLibrary(path) != 0) { return 4 }
        LibC.free(symbol)
        LibC.free(path)
    }
    println("verified load, lookup, repeated init and unload")
    return 0
}
