/*
 * Build script of the cjcj runtime, run by `cjpm build`.
 *
 * It compiles the freestanding rt_* packages in dependency order, lowers the
 * assembly-only sources, links the runtime and stages an SDK-shaped tree:
 *   lib/<tuple>, runtime/lib/<tuple>, runtime/include, modules/<tuple>; intermediates in target/.
 *
 * cjpm passes its inputs through the environment (OUT_DIR, TARGET, CJPM_*).
 * Releases that predate that protocol run the script with a phase argument.
 * `build-script global-asm KEY=VALUE...` lowers a single assembly source.
 */
import std.collection.*
import std.convert.*
import std.env.*
import std.fs.*
import std.process.*
import std.sort.*
import std.sync.*

@When[arch == "x86_64"]
let HOST_ARCH = "x86_64"
@When[arch == "aarch64"]
let HOST_ARCH = "aarch64"
@When[os == "Linux"]
let HOST_OS = "linux"
@When[os == "macOS"]
let HOST_OS = "darwin"
@When[os == "Windows"]
let HOST_OS = "windows"

let EXE = if (HOST_OS == "windows") { ".exe" } else { "" }
let PATH_LIST_SEPARATOR = if (HOST_OS == "windows") { ";" } else { ":" }

// Every variable that selects tools, target or flags. Each one is declared to cjpm.
let ENV_INPUTS = ["CANGJIE_HOME", "CC", "NM", "OBJCOPY", "SDKROOT", "CJCJ_TARGET_PLATFORM", "CJCJ_TARGET_TRIPLE",
    "CJCJ_INSTALL_PREFIX", "CJCJ_COMPILE_ONLY", "CJCJ_RUNTIME_LTO", "CJCJ_CJC_JOBS", "CJCJ_SYSROOT",
    "CJCJ_LINK_OPTIONS", "CJCJ_CLANG", "CJCJ_LD", "CJCJ_AR", "CJCJ_NM", "CJCJ_OBJCOPY", "CJW_THREADS"]

func env(name: String): String {
    getVariable(name) ?? ""
}

func flag(name: String, fallback: Bool): Bool {
    match (env(name).toAsciiUpper()) {
        case "" => fallback
        case "ON" | "1" | "TRUE" | "YES" => true
        case _ => false
    }
}

func fail(message: String): Nothing {
    throw Exception(message)
}

func readText(path: String): String {
    String.fromUtf8(File.readFrom(path))
}

func writeText(path: String, text: String): Unit {
    File.writeTo(path, text.toArray())
}

func baseName(path: String): String {
    Path(path).fileName
}

func isIdent(c: Byte): Bool {
    (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z') || (c >= b'0' && c <= b'9') || c == b'_'
}

func isAlnum(text: String): Bool {
    for (c in text) {
        if (!isIdent(c) || c == b'_') {
            return false
        }
    }
    return !text.isEmpty()
}

func cIdentifier(text: String): String {
    let bytes = text.toArray()
    for (i in 0..bytes.size where !isIdent(bytes[i])) {
        bytes[i] = b'_'
    }
    return String.fromUtf8(bytes)
}

func words(text: String): ArrayList<String> {
    let result = ArrayList<String>()
    for (word in text.replace(";", " ").split(" ") where !word.isEmpty()) {
        result.add(word)
    }
    return result
}

func list(items: Array<String>): ArrayList<String> {
    ArrayList<String>(items)
}

// Keep the number of concurrent tools within cjpm's job budget.
let SLOTS = Semaphore(Int64.tryParse(env("NUM_JOBS")) ?? 8)

func runProcess(tool: String, args: Collection<String>, cwd!: String = ".",
    environment!: ?Map<String, String> = None): String {
    SLOTS.acquire()
    try {
        let (rc, out, err) = executeWithOutput(tool, args.toArray(), workingDirectory: Path(cwd),
            environment: environment)
        if (rc != 0) {
            fail("${tool} exited with ${rc}\n${String.join(args.toArray(), delimiter: " ")}\n${String.fromUtf8(out)}${String.fromUtf8(err)}")
        }
        return String.fromUtf8(out)
    } finally {
        SLOTS.release()
    }
}

func stripTrailingSeparators(path: String): String {
    var text = path
    while (text.size > 1 && (text.endsWith("/") || (HOST_OS == "windows" && text.endsWith("\\")))) {
        text = text[0..text.size - 1]
    }
    return text
}

func canonicalPath(path: String): String {
    try {
        return stripTrailingSeparators(canonicalize(path).toString())
    } catch (_: Exception) {
        return ""
    }
}

func isUnderDir(path: String, dir: String): Bool {
    let base = stripTrailingSeparators(dir)
    if (path == base || path.startsWith("${base}/") || (HOST_OS == "windows" && path.startsWith("${base}\\"))) {
        return true
    }
    let realPath = canonicalPath(path)
    let realBase = canonicalPath(base)
    if (realPath.isEmpty() || realBase.isEmpty()) {
        return false
    }
    return realPath == realBase || realPath.startsWith("${realBase}/") ||
        (HOST_OS == "windows" && realPath.startsWith("${realBase}\\"))
}

func joinSearchPath(entries: Array<String>, existing: String, exclude!: Array<String> = []): String {
    let seen = HashSet<String>()
    let blocked = HashSet<String>()
    for (path in exclude where !path.isEmpty()) {
        let clean = stripTrailingSeparators(path)
        blocked.add(clean)
        let real = canonicalPath(clean)
        if (!real.isEmpty()) {
            blocked.add(real)
        }
    }
    let result = ArrayList<String>()
    let append = {raw: String =>
        let item = stripTrailingSeparators(raw.trimAscii())
        if (item.isEmpty() || blocked.contains(item) || seen.contains(item)) {
            return
        }
        let real = canonicalPath(item)
        if (!real.isEmpty() && blocked.contains(real)) {
            return
        }
        seen.add(item)
        result.add(item)
    }
    for (entry in entries) {
        append(entry)
    }
    for (entry in existing.split(PATH_LIST_SEPARATOR)) {
        append(entry)
    }
    return String.join(result.toArray(), delimiter: PATH_LIST_SEPARATOR)
}

func filesUnder(dir: String, recursive!: Bool = false): ArrayList<String> {
    let files = ArrayList<String>()
    for (info in Directory.readFrom(dir)) {
        let path = "${dir}/${info.name}"
        if (info.isDirectory()) {
            if (recursive) {
                files.add(all: filesUnder(path, recursive: true))
            }
        } else {
            files.add(path)
        }
    }
    sort(files)
    return files
}

func cangjieSources(dir: String): ArrayList<String> {
    let sources = ArrayList<String>()
    for (path in filesUnder(dir) where path.endsWith(".cj")) {
        sources.add(path)
    }
    return sources
}

struct Target {
    Target(
        let platform: String,
        let triple: String,
        let tuple: String,
        let kind: String,
        let arch: String
    ) {}

    prop suffix: String {
        get() {
            match (kind) {
                case "darwin" => ".dylib"
                case "windows" => ".dll"
                case "wasm" => ".a"
                case _ => ".so"
            }
        }
    }

    // The value of the asm_os condition in assembly-only sources.
    prop asmOs: String {
        get() {
            match (kind) {
                case "darwin" => "darwin"
                case "wasm" => platform.replace("wasm32-", "")
                case _ => platform.split("-")[0]
            }
        }
    }
}

let TARGETS = [
    Target("linux-x64", "x86_64-unknown-linux-gnu", "linux_x86_64_cjnative", "elf", "x86_64"),
    Target("linux-aarch64", "aarch64-unknown-linux-gnu", "linux_aarch64_cjnative", "elf", "aarch64"),
    Target("darwin-arm64", "aarch64-apple-darwin", "darwin_arm64_cjnative", "darwin", "aarch64"),
    Target("darwin-x64", "x86_64-apple-darwin", "darwin_x86_64_cjnative", "darwin", "x86_64"),
    Target("windows-x64", "x86_64-w64-mingw32", "windows_x86_64_cjnative", "windows", "x86_64"),
    Target("android-aarch64", "aarch64-linux-android23", "android_aarch64_cjnative", "elf", "aarch64"),
    Target("ohos-aarch64", "aarch64-linux-ohos", "ohos_aarch64_cjnative", "elf", "aarch64"),
    Target("ohos-x86_64", "x86_64-linux-ohos", "ohos_x86_64_cjnative", "elf", "x86_64"),
    Target("ios-aarch64", "arm64-apple-ios11", "ios_arm64_cjnative", "darwin", "aarch64"),
    Target("ios-simulator-aarch64", "arm64-apple-ios11-simulator", "ios_simulator_arm64_cjnative", "darwin", "aarch64"),
    Target("ios-simulator-x86_64", "x86_64-apple-ios11-simulator", "ios_simulator_x86_64_cjnative", "darwin", "x86_64"),
    Target("wasm32-wasi", "wasm32-wasi", "wasm32_wasi_cjnative", "wasm", "wasm32"),
    Target("wasm32-wasip2", "wasm32-wasip2", "wasm32_wasip2_cjnative", "wasm", "wasm32"),
    Target("wasm32-wasip3", "wasm32-wasip3", "wasm32_wasip3_cjnative", "wasm", "wasm32"),
    Target("wasm32-js", "wasm32-js", "wasm32_js_cjnative", "wasm", "wasm32")
]

func selectTarget(): Target {
    let platform = env("CJCJ_TARGET_PLATFORM")
    let wanted = if (!platform.isEmpty()) {
        platform
    } else if (!env("CJCJ_TARGET_TRIPLE").isEmpty()) {
        env("CJCJ_TARGET_TRIPLE")
    } else {
        env("TARGET")
    }
    for (target in TARGETS) {
        if (wanted.isEmpty()) {
            if (target.asmOs == HOST_OS && target.arch == HOST_ARCH) {
                return target
            }
        } else if (wanted == target.platform || wanted == target.triple) {
            let triple = env("CJCJ_TARGET_TRIPLE")
            if (triple.isEmpty() || triple == target.platform) {
                return target
            }
            return Target(target.platform, triple, target.tuple, target.kind, target.arch)
        } else if (platform.isEmpty() && target.platform == "android-aarch64" && wanted.startsWith("aarch64-linux-android")) {
            // The triple carries the API level.
            return Target(target.platform, wanted, target.tuple, target.kind, target.arch)
        }
    }
    fail("unsupported runtime target '${wanted}'")
}

class Tools {
    let sdk: String
    let llvm: String
    let externalEnvironment: ?Map<String, String>

    init() {
        let callerHome = stripTrailingSeparators(env("CANGJIE_HOME"))
        let root = env("CJPM_SDK_ROOT")
        sdk = stripTrailingSeparators(if (root.isEmpty()) { callerHome } else { root })
        if (sdk.isEmpty() || !exists("${sdk}/bin/cjc${EXE}")) {
            fail("no Cangjie SDK with bin/cjc at '${sdk}'; set CANGJIE_HOME")
        }
        llvm = "${sdk}/third_party/llvm"
        // The SDK that runs this script may differ from the SDK that compiles the runtime.
        setVariable("CANGJIE_HOME", sdk)
        if (HOST_OS == "windows") {
            externalEnvironment = None
            return
        }
        let loaderVar = if (HOST_OS == "darwin") { "DYLD_LIBRARY_PATH" } else { "LD_LIBRARY_PATH" }
        let hostArch = if (HOST_OS == "darwin" && HOST_ARCH == "aarch64") { "arm64" } else { HOST_ARCH }
        let tuple = "${HOST_OS}_${hostArch}_cjnative"
        let callerLoader = env(loaderVar)
        let sdkLibDirs = list([
            "${sdk}/runtime/lib/${tuple}",
            "${sdk}/lib/${tuple}",
            "${sdk}/tools/lib",
            "${llvm}/lib"
        ])
        let excludedLlvmDirs = list(["${llvm}/lib"])
        if (!callerHome.isEmpty() && callerHome != sdk) {
            sdkLibDirs.add(all: [
                "${callerHome}/runtime/lib/${tuple}",
                "${callerHome}/lib/${tuple}",
                "${callerHome}/tools/lib",
                "${callerHome}/third_party/llvm/lib"
            ])
            excludedLlvmDirs.add("${callerHome}/third_party/llvm/lib")
        }
        // External cross-toolchains (such as llvm-mingw or host clang) embed
        // their own $ORIGIN RUNPATH and must not inherit SDK loader directories.
        let extEnv = HashMap<String, String>()
        for ((key, value) in getVariables() where !key.isEmpty() && !key.contains("=")) {
            extEnv[key] = value
        }
        let cleanExternalLoader = joinSearchPath([], callerLoader, exclude: sdkLibDirs.toArray())
        if (cleanExternalLoader.isEmpty()) {
            extEnv.remove(loaderVar)
        } else {
            extEnv[loaderVar] = cleanExternalLoader
        }
        externalEnvironment = Some(extEnv)

        // On Linux, SDK cjc and third_party/llvm/bin/* already embed $ORIGIN
        // RUNPATH for third_party/llvm/lib. Keep third_party/llvm/lib out of
        // LD_LIBRARY_PATH so SDK libLLVM.so never overrides external ELF tools.
        let sdkLoader = if (HOST_OS == "darwin") {
            joinSearchPath([
                "${sdk}/runtime/lib/${tuple}",
                "${sdk}/lib/${tuple}",
                "${sdk}/tools/lib",
                "${llvm}/lib"
            ], callerLoader)
        } else {
            joinSearchPath([
                "${sdk}/runtime/lib/${tuple}",
                "${sdk}/lib/${tuple}",
                "${sdk}/tools/lib"
            ], callerLoader, exclude: excludedLlvmDirs.toArray())
        }
        if (sdkLoader.isEmpty()) {
            removeVariable(loaderVar)
        } else {
            setVariable(loaderVar, sdkLoader)
        }
    }

    func isSdkTool(tool: String): Bool {
        isUnderDir(tool, sdk) || isUnderDir(tool, llvm)
    }

    func run(tool: String, args: Collection<String>, cwd!: String = ".", sdkTool!: Bool = false): String {
        let toolEnv: ?Map<String, String> = if (sdkTool || isSdkTool(tool)) { None } else { externalEnvironment }
        return runProcess(tool, args, cwd: cwd, environment: toolEnv)
    }

    func find(names: Array<String>, overrides!: Array<String> = []): String {
        for (name in overrides) {
            if (!env(name).isEmpty()) {
                return env(name)
            }
        }
        for (name in names) {
            if (exists("${llvm}/bin/${name}${EXE}")) {
                return "${llvm}/bin/${name}${EXE}"
            }
        }
        for (name in names) {
            for (dir in env("PATH").split(PATH_LIST_SEPARATOR)) {
                if (!dir.isEmpty() && exists("${dir}/${name}${EXE}")) {
                    return "${dir}/${name}${EXE}"
                }
            }
        }
        fail("cannot find ${names[0]} in ${llvm}/bin or PATH")
    }

    prop clang: String {
        get() {
            // An unrelated host CC (gcc) cannot compile LLVM IR.
            if (env("CJCJ_CLANG").isEmpty() && env("CC").contains("clang")) {
                return env("CC")
            }
            return find(["clang", "clang-23"], overrides: ["CJCJ_CLANG"])
        }
    }

    prop frontend: String {
        get() {
            "${sdk}/bin/cjc-frontend${EXE}"
        }
    }
}

/*
 * The SDK's freestanding frontend accepts globalAsm but drops it during
 * package emission. Lower assembly-only files with the host frontend instead.
 * Cross SDKs need no hosted target std.core. Only LLVM module asm crosses the
 * boundary, never host IR, package initializers, metadata or the host triple.
 */
class GlobalAsm {
    let root: String
    let tools: Tools
    let arch: String
    let os: String
    let triple: String
    var cfg = ""
    var layout = false
    var bindings = ""
    var nativeIr = ""
    var ltoModule = ""
    var flags = ArrayList<String>()

    init(root: String, tools: Tools, arch: String, os: String, triple: String) {
        this.root = root
        this.tools = tools
        this.arch = arch
        this.os = os
        this.triple = triple
    }

    func lower(source: String, output: String, work: String): Unit {
        ensureDir(work)
        let asmDir = "${root}/packages/rt_asm/src/asm"
        let args = list(["--cfg=asm_arch=${arch},asm_os=${os}${cfg}", "--output-type=staticlib"])
        // cjc emits files in lexical order. Register offsets must precede the
        // instructions that use them, in particular AArch64 address operands.
        if (layout) {
            args.add("${asmDir}/00_context.cj")
        }
        // Shared macros; the file emits no code of its own.
        let vocabulary = arch == "x86_64" && "\n${readText(source)}".contains("\npackage rt_asm\n")
        if (vocabulary) {
            args.add("${asmDir}/00_x86_64.cj")
        }
        args.add(all: [source, "-o", "input.bc"])
        removeIfExists("${work}/input.bc")
        tools.run(tools.frontend, args, cwd: work, sdkTool: true)
        let body = rewrite(moduleAsm("${work}/input.bc", source, vocabulary))

        let text = StringBuilder()
        if (!ltoModule.isEmpty()) {
            // llvm-link accepts textual IR. Use the freestanding package's exact target
            // metadata, since clang and cjc spell the AArch64 triple and layout differently.
            text.append(targetHeader(work))
        }
        if (layout) {
            text.append(schedulerOffsets())
        }
        text.append(bindings)
        text.append(body)
        if (!nativeIr.isEmpty()) {
            text.append("\n")
            text.append(nativeIr)
        }
        text.append("\n")
        if (!ltoModule.isEmpty()) {
            writeText(output, text.toString())
            return
        }
        writeText("${work}/asm.ll", text.toString())
        let compile = list(["--target=${triple}"])
        compile.add(all: flags)
        if (!nativeIr.isEmpty()) {
            compile.add("-O2")
            if (arch == "aarch64" || arch == "arm64") {
                // Freestanding builds cannot call compiler-rt's outlined atomics.
                compile.add("-mno-outline-atomics")
            }
        }
        compile.add(all: ["-Wno-override-module", "-fno-addrsig", "-x", "ir", "-c", "${work}/asm.ll", "-o", output])
        tools.run(tools.clang, compile)
    }

    // llvm-dis prints all assembly as one block of quoted lines. Preserve LLVM's
    // own escaping (including macro backslashes, quotes and literal dollar signs).
    func moduleAsm(bitcode: String, source: String, vocabulary: Bool): ArrayList<String> {
        tools.run(tools.find(["llvm-dis"]), list([bitcode, "-o", "${bitcode}.ll"]))
        let ir = readText("${bitcode}.ll")
        let start = ir.indexOf("\nmodule asm\n") ?? fail("no module asm for ${source} (${arch}, ${os})")
        let end = ir.indexOf("\n\n", start) ?? fail("unterminated assembly block in ${source}")
        let lines = ArrayList<String>()
        // Reject output format changes and empty target selections. An offset-only
        // block would otherwise produce a valid object with no runtime entry points.
        var entries = false
        var counting = !vocabulary
        for (raw in ir[start + "\nmodule asm\n".size..end].split("\n")) {
            let line = raw.trimAscii()
            if (!raw.startsWith(" ") || line.size < 2 || !line.startsWith("\"") || !line.endsWith("\"")) {
                fail("unexpected module asm for ${source}: ${raw}")
            }
            counting = counting || line.contains(".equ .Lx86_64_vocabulary")
            entries = entries || (counting && definesCode(line))
            lines.add(line)
        }
        if (!entries) {
            fail("no entry points in module asm for ${source} (${arch}, ${os})")
        }
        return lines
    }

    static func definesCode(line: String): Bool {
        for (directive in [".globl ", ".global ", ".section "]) {
            if (line.contains(directive)) {
                return true
            }
        }
        let code = line[1..].trimAsciiStart()
        for (macro_ in ["Func ", "Leaf ", "LeafOp ", "FnOp ", "Fn ", "Proc "]) {
            if (code.startsWith(macro_)) {
                return true
            }
        }
        return false
    }

    // Older cross-target clangs only accept the per-line `module asm "..."` syntax.
    func rewrite(lines: ArrayList<String>): String {
        let text = StringBuilder()
        for (i in 0..lines.size) {
            if (i > 0) {
                text.append("\n")
            }
            text.append("module asm ")
            text.append(lines[i])
        }
        let body = text.toString()
        if (os != "darwin") {
            return body
        }
        if (arch == "aarch64") {
            // Shared AArch64 sources use ELF assembler temporaries. Mach-O spells them L*.
            return body.replace(".L", "L")
        }
        return machoX86(body)
    }

    // The x86_64 sources use ELF spelling. Mach-O private labels start with L,
    // external C symbols with an underscore, and calls need no PLT suffix. The
    // .LMCC_* names are ELF link-time bindings; Mach-O calls the public symbol.
    static func machoX86(body: String): String {
        let input = body.replace(".LMCC_", "MCC_").toArray()
        let out = ArrayList<Byte>(input.size)
        var i = 0
        while (i < input.size) {
            let next = if (i + 2 < input.size) { input[i + 2] } else { b' ' }
            if (input[i] == b'.' && i + 1 < input.size && input[i + 1] == b'L' && (isIdent(next) || next == b'\\')) {
                i++
                continue
            }
            if (input[i] == b'@' && i + 4 <= input.size && String.fromUtf8(input[i..i + 4]) == "@PLT") {
                var at = out.size
                while (at > 0 && (isIdent(out[at - 1]) || out[at - 1] == b'\\')) {
                    at--
                }
                if (at < out.size) {
                    out.add(b'_', at: at)
                    i += 4
                    continue
                }
            }
            out.add(input[i])
            i++
        }
        return String.fromUtf8(out.toArray())
    }

    // This frontend accepts literal const operands but rejects named UInt64
    // constants. Give the assembler the scheduler's values without duplicating them.
    func schedulerOffsets(): String {
        let text = StringBuilder()
        for (line in readText("${root}/packages/rt_sched/sched_layout.cj").split("\n") where line.contains("// asm: ")) {
            let halves = line.split("u64 // asm: ")
            let value = if (halves.size == 2) { halves[0].split(" ") } else { Array<String>() }
            if (value.size < 2 || !line.contains(": UInt64 = ") || !isNumber(value[value.size - 1]) ||
                cIdentifier(halves[1]) != halves[1]) {
                fail("invalid context offset: ${line}")
            }
            text.append("module asm \".equ L${halves[1]}, ${value[value.size - 1]}\"\n")
        }
        return text.toString()
    }

    static func isNumber(text: String): Bool {
        if (text.startsWith("0x")) {
            return isAlnum(text[2..])
        }
        return Int64.tryParse(text).isSome()
    }

    func targetHeader(work: String): String {
        tools.run(tools.find(["llvm-dis"]), list([ltoModule, "-o", "${work}/package.ll"]))
        let header = StringBuilder()
        var found = 0
        for (line in readText("${work}/package.ll").split("\n") where found < 2) {
            if (line.startsWith("target datalayout = ") || line.startsWith("target triple = ")) {
                header.append(line)
                header.append("\n")
                found++
            }
        }
        if (found != 2) {
            fail("cannot read the target of ${ltoModule}")
        }
        return header.toString()
    }
}

// Select the native ABI from one LLVM source. As in LLVM split-file tests,
// ;--- separates parts that belong to different link products.
func nativeIrParts(root: String, kind: String, asmOs: String): (String, String) {
    let ir = readText("${root}/packages/rt_asm/src/ir/atomics_and_hooks.ll")
    let at = ir.indexOf(";--- bounds") ?? fail("missing native IR partitions in atomics_and_hooks.ll")
    let tlsAt = ir.indexOf(";--- linux_tls") ?? fail("missing linux_tls partition in atomics_and_hooks.ll")
    var native = ir[0..at]
    if (kind == "darwin") {
        // Only Mach-O exports the storage. Pin its original __bss section since
        // LLVM otherwise puts externally visible zero-filled globals in __common.
        let name = "@cj_rt_root_slots_bss = "
        let start = native.indexOf("${name}internal global ") ?? fail("missing root slot storage in atomics_and_hooks.ll")
        let end = native.indexOf("\n", start) ?? native.size
        let storage = native[start + "${name}internal ".size..end]
        native = "${native[0..start]}${name}${storage}, section \"__DATA,__bss\"${native[end..]}"
    }
    if (asmOs == "linux") {
        native = "${native}\n${ir[tlsAt..]}"
    }
    return (native, ir[at..tlsAt])
}

// Packages in dependency order.
let PACKAGES: Array<(String, Array<String>)> = [
    ("rt_asm", []),
    ("rt_sys", ["rt_asm"]),
    ("rt_mem", ["rt_asm", "rt_sys"]),
    ("rt_obj", ["rt_asm", "rt_sys", "rt_mem"]),
    ("rt_loader", ["rt_asm", "rt_sys", "rt_mem"]),
    ("rt_zgc", ["rt_mem"]),
    ("rt_sched", ["rt_asm", "rt_sys", "rt_mem"]),
    ("rt_zgc_cycle", ["rt_asm", "rt_obj", "rt_sys", "rt_mem", "rt_zgc", "rt_sched"]),
    ("rt_sync", ["rt_asm", "rt_sys", "rt_mem", "rt_sched"]),
    ("rt_eh", ["rt_asm", "rt_sys", "rt_mem", "rt_obj", "rt_loader"]),
    ("rt_api", ["rt_asm", "rt_sys", "rt_mem", "rt_obj", "rt_loader", "rt_zgc", "rt_sched", "rt_zgc_cycle", "rt_sync",
        "rt_eh"]),
    ("rt_diag", ["rt_asm", "rt_sys", "rt_mem", "rt_sync"]),
    ("rt_net", ["rt_sched", "rt_sys", "rt_mem", "rt_sync"])
]
let LINK_ORDER = ["rt_api", "rt_eh", "rt_sync", "rt_zgc_cycle", "rt_sched", "rt_zgc", "rt_loader", "rt_obj", "rt_mem",
    "rt_sys", "rt_asm", "rt_diag", "rt_net"]

// Non-generic struct methods ignore the trailing TypeInfo argument. Preserve
// distinct, aligned 96-byte placeholders and the native symbol rewrites.
let TYPE_INFOS = ["rt_obj:FramePrologueView.ti", "rt_obj:GCTibSlotStream.ti", "rt_obj:StackMapTableView.ti",
    "rt_sched:ProcessorRunQueue.ti", "rt_sched:WorkStealDeque.ti", "rt_zgc:ZAllocBuffer.ti", "rt_zgc:ZColorState.ti",
    "rt_zgc:ZForwarding.ti", "rt_zgc:ZGranuleMap.ti", "rt_zgc:ZMarkStackEntry.ti", "rt_zgc:ZPage.ti",
    "rt_zgc_cycle:ZSlotIter.ti"]
// Referenced only on COFF and Mach-O. Windows defines them in rt_mn.cj.
let EXTRA_TYPE_INFOS = ["rt_obj:StackSlotStream.ti", "rt_obj:PrologueRegStream.ti", "rt_zgc_cycle:ZMarkStats.ti",
    "rt_loader:TimBoundList.ti", "rt_loader:CjTableRange.ti"]

func isPublicData(name: String): Bool {
    name.startsWith("g_cj") || name == "CJ_GGetTlsFunc" || name == "CJ_GScheduleManager" || name == "CJ_GPageSize"
}

class RuntimeBuild {
    let root: String
    let tools = Tools()
    let target = selectTarget()
    let stage: String
    let out: String
    let libDir: String
    let sharedDir: String
    let moduleDir: String
    let compileOnly = flag("CJCJ_COMPILE_ONLY", false)
    let lto: Bool
    let threads = flag("CJW_THREADS", false)
    let targetFlags = ArrayList<String>()
    let linkOptions = words(env("CJCJ_LINK_OPTIONS"))
    let bindings = ArrayList<(String, String)>()
    let asmObjects = ArrayList<String>()
    let asmModules = ArrayList<String>()
    let pending = ArrayList<Future<Unit>>()

    init(root: String, stage: String) {
        this.root = root
        this.stage = stage
        out = "${stage}/target"
        libDir = "${stage}/lib/${target.tuple}"
        sharedDir = "${stage}/runtime/lib/${target.tuple}"
        moduleDir = "${stage}/modules/${target.tuple}"
        lto = target.platform.startsWith("linux-") && !compileOnly && flag("CJCJ_RUNTIME_LTO", true)
        if (target.platform.startsWith("darwin-")) {
            targetFlags.add("-mmacosx-version-min=12.0")
        }
        if (!env("CJCJ_SYSROOT").isEmpty()) {
            targetFlags.add("--sysroot=${env("CJCJ_SYSROOT")}")
        } else if (target.kind == "darwin" && !env("SDKROOT").isEmpty()) {
            targetFlags.add(all: ["-isysroot", env("SDKROOT")])
        }
        if (target.platform.startsWith("linux-")) {
            // Bind calls within the Linux DSO locally. Keep exported data (including
            // the compiler-visible GC masks) subject to normal ELF resolution.
            linkOptions.add("-Wl,-Bsymbolic-functions")
        }
        for (line in readText("${root}/src/native_bindings.txt").split("\n") where line.contains("=") && !line.startsWith("#")) {
            let pair = line.split("=")
            bindings.add((pair[0], pair[1]))
        }
    }

    func build(): Unit {
        for (dir in [out, libDir, sharedDir, moduleDir]) {
            ensureDir(dir)
        }
        if (target.kind == "wasm") {
            buildWasm()
        } else {
            buildNative()
        }
    }

    func start(work: () -> Unit): Unit {
        pending.add(spawn {work()})
    }

    func finish(): Unit {
        for (job in pending) {
            job.get()
        }
        pending.clear()
    }

    func archive(package_: String): String {
        if (lto) { "${out}/${package_}.bc" } else { "${out}/lib${package_}.a" }
    }

    func packageSources(name: String): ArrayList<String> {
        let dir = "${root}/packages/${name}"
        let sources = ArrayList<String>()
        match (name) {
            case "rt_obj" => sources.add(all: ["${dir}/object_header.cj", "${dir}/stackmap.cj", "${dir}/eh_lsda.cj"])
            case "rt_sched" | "rt_wasm" => sources.add(all: cangjieSources(dir))
            case "rt_net" =>
                sources.add(all: cangjieSources(dir))
                sources.add(all: cangjieSources("${dir}/src"))
            case _ => sources.add(all: cangjieSources("${dir}/src"))
        }
        if (name == "rt_wasm" || name == "rt_zgc") {
            sources.removeIf {path => path.endsWith("_test.cj")}
        }
        return sources
    }

    func compilePackage(name: String): Unit {
        // The prelink LTO pass needs bitcode, which only the frontend emits.
        let cjc = if (lto) {
            tools.frontend
        } else if (!env("CJPM_CJC").isEmpty()) {
            env("CJPM_CJC")
        } else {
            "${tools.sdk}/bin/cjc${EXE}"
        }
        let args = list(["--freestanding", "--target=${target.triple}", "-O2", "-Woff", "unused"])
        if (!env("CJCJ_CJC_JOBS").isEmpty()) {
            args.add("-j${env("CJCJ_CJC_JOBS")}")
        }
        if (target.kind == "wasm") {
            if (threads) {
                args.add("--wasm-threads")
            }
            args.add("--cfg=cjw_threads=${if (threads) { "on" } else { "off" }}")
        }
        args.add(all: packageSources(name))
        args.add(all: ["--import-path", out, "--output-type=staticlib", "-o", archive(name)])
        tools.run(cjc, args, cwd: out, sdkTool: true)
        copy("${out}/${name}.cjo", to: "${moduleDir}/${name}.cjo", overwrite: true)
    }

    func clang(args: Array<String>): Unit {
        let command = list(["--target=${target.triple}"])
        command.add(all: targetFlags)
        command.add(all: args)
        tools.run(tools.clang, command)
    }

    func globalAsm(source: String, output: String, flags!: Array<String> = [], cfg!: String = "", layout!: Bool = false,
        nativeIr!: String = "", stubBindings!: String = "", ltoModule!: String = ""): Unit {
        let wasm = target.kind == "wasm"
        let unit = GlobalAsm(root, tools, target.arch, target.asmOs, if (wasm) { "wasm32-wasip1" } else { target.triple })
        unit.cfg = cfg
        unit.layout = layout
        unit.nativeIr = nativeIr
        unit.bindings = stubBindings
        unit.ltoModule = ltoModule
        unit.flags.add(all: flags)
        unit.flags.add(all: targetFlags)
        unit.lower(source, output, "${out}/asm/${baseName(output)}")
    }

    func archiveObjects(path: String, objects: Collection<String>): Unit {
        removeIfExists(path)
        let args = list(["rcs", path])
        args.add(all: objects)
        tools.run(archiver, args)
    }

    prop archiver: String {
        get() {
            tools.find(["llvm-ar", "ar"], overrides: ["CJCJ_AR", "CJPM_AR"])
        }
    }

    prop objcopy: String {
        get() {
            tools.find(["llvm-objcopy", "objcopy"], overrides: ["CJCJ_OBJCOPY", "OBJCOPY"])
        }
    }

    func buildNative(): Unit {
        let packages = HashMap<String, Future<Unit>>()
        for ((name, imports) in PACKAGES) {
            let needed = ArrayList<Future<Unit>>()
            for (dependency in imports) {
                needed.add(packages[dependency])
            }
            packages[name] = spawn {
                for (dependency in needed) {
                    dependency.get()
                }
                compilePackage(name)
            }
        }

        var (nativeIr, boundsIr) = nativeIrParts(root, target.kind, target.asmOs)
        nativeIr = nativeIr + lifecycleHooks() + typeInfoPlaceholders()
        let aliases = ArrayList<String>()
        if (target.kind == "elf") {
            elfAssembly(nativeIr, boundsIr, aliases, packages["rt_asm"])
        } else {
            imageAssembly(nativeIr)
        }
        for ((name, _) in PACKAGES) {
            packages[name].get()
        }
        finish()
        if (compileOnly) {
            return
        }

        let runtime = "${libDir}/libcangjie-runtime.a"
        let shared = "${sharedDir}/libcangjie-runtime${target.suffix}"
        let artifacts = list([runtime, shared])
        if (target.kind == "elf") {
            linkElf(runtime, shared, aliases)
        } else {
            linkImage(runtime, shared, artifacts)
        }
        // SDK consumers still pass -lcangjie-thread and -lcangjie-aio. Their code
        // and mutable state live exclusively in the runtime. Give each compatibility
        // archive a distinct version marker so even force-loading both is safe.
        for (part in ["thread", "aio"]) {
            globalAsm("${root}/src/companion.cj", "${out}/${part}.o", cfg: ",archive=${part}")
            let companion = "${libDir}/libcangjie-${part}.a"
            archiveObjects(companion, list(["${out}/${part}.o"]))
            artifacts.add(companion)
        }
        checkSymbols(artifacts)
    }

    // Hosted imports call the lifecycle hooks pruned by --freestanding.
    func lifecycleHooks(): String {
        let text = StringBuilder()
        // rt_obj leads so that the symbol order, and thus the library, stays reproducible.
        let names = list(["rt_obj"])
        for ((name, _) in PACKAGES where name != "rt_obj") {
            names.add(name)
        }
        for (name in names) {
            for (hook in ["ii", "il", "if"]) {
                text.append("define void @_CGP${name.size}${name}${hook}Hv() { ret void }\n")
            }
        }
        return text.toString()
    }

    func typeInfoPlaceholders(): String {
        let text = StringBuilder()
        let symbols = list(TYPE_INFOS)
        if (target.kind == "darwin") {
            symbols.add(all: EXTRA_TYPE_INFOS)
        }
        for (symbol in symbols) {
            // Keep the private extern spelling even in compile-only Mach-O objects.
            let name = if (target.kind == "darwin") { "@cjcj_${cIdentifier(symbol)} = hidden" } else { "@\"${symbol}\" =" }
            text.append("${name} constant [96 x i8] zeroinitializer, align 8\n")
        }
        return text.toString()
    }

    func elfAssembly(nativeIr: String, boundsIr: String, aliases: ArrayList<String>, asmPackage: Future<Unit>): Unit {
        let asmDir = "${root}/packages/rt_asm/src/asm"
        let stubCode = readText("${asmDir}/rt_stubs_${target.arch}.cj")
        // Use assembler temporaries. A plain .set MCC_*, ... creates local
        // legacy symbols when llc also emits the Cangjie bodies during LTO.
        let stubs = StringBuilder("module asm \".equ .Ldirect_throw, 1\"\n")
        for ((name, implementation) in bindings) {
            if (!name.startsWith("MCC_")) {
                aliases.add(all: ["--defsym", "${name}=${implementation}"])
            } else if (name != "MCC_ThrowException" && callsStub(stubCode, name)) {
                stubs.append("module asm \".set .L${name}, ${implementation}\"\n")
            }
        }
        let stubBindings = stubs.toString()
        for (name in [target.arch, "cpu_gate_${target.arch}", "rt_stubs_${target.arch}"]) {
            let output = if (lto) { "${out}/${name}.ll" } else { "${out}/${name}.o" }
            if (lto) { asmModules.add(output) } else { asmObjects.add(output) }
            start {
                if (lto) {
                    asmPackage.get()
                }
                globalAsm("${asmDir}/${name}.cj", output,
                    flags: if (lto) { Array<String>() } else { ["-fPIC"] },
                    layout: !name.startsWith("cpu_gate_"),
                    nativeIr: if (name == target.arch) { nativeIr } else { "" },
                    stubBindings: if (name.startsWith("rt_stubs_")) { stubBindings } else { "" },
                    ltoModule: if (lto) { archive("rt_asm") } else { "" })
            }
        }
        let bridge = "${out}/cjcj_abi_bridge.o"
        asmObjects.add(bridge)
        start {clang(["-c", "${root}/src/cjcj_abi_bridge.S", "-fPIC", "-o", bridge])}
        // The startup objects belong to each final image, never the runtime DSO.
        // IR constants default to SHF_ALLOC. Keep the empty markers non-allocatable.
        writeText("${out}/bounds.ll", boundsIr)
        start {
            clang(["-Wno-override-module", "-fno-addrsig", "-O2", "-x", "ir", "-c", "${out}/bounds.ll", "-o",
                "${out}/bounds.o"])
            tools.run(objcopy, list(["--set-section-flags=.cjnative.start=readonly",
                "--set-section-flags=.cjnative.end=readonly", "${out}/bounds.o", "${libDir}/cjNativeStartAndEnd.o"]))
        }
        for (name in ["cjstart", "cjpgo"]) {
            start {globalAsm("${asmDir}/${name}_${target.arch}.cj", "${libDir}/${name}.o", flags: ["-fPIC"])}
        }
    }

    // Whether the entry stubs reference this managed callee.
    func callsStub(code: String, callee: String): Bool {
        var from = 0
        while (let Some(at) <- code.indexOf(callee, from)) {
            let end = at + callee.size
            from = end
            if (end < code.size && isIdent(code[end])) {
                continue
            }
            let before = code[0..at]
            if (target.arch == "aarch64") {
                // AArch64 stubs name the callee and let the per-format macro add .L.
                let line = before[(before.lastIndexOf("\n") ?? -1) + 1..]
                let macro_ = line.lastIndexOf("C2RStub ")
                if (line.endsWith("A64CallRt ")) {
                    return true
                }
                if (let Some(start) <- macro_ && line.endsWith(", ")) {
                    let entry = line[start + "C2RStub ".size..line.size - 2]
                    if (!entry.isEmpty() && cIdentifier(entry) == entry) {
                        return true
                    }
                }
            } else if (before.endsWith(".L")) {
                return true
            }
        }
        // C2RStubs lists its callees without the MCC_ prefix.
        let short = callee["MCC_".size..]
        for (line in code.split("\n")) {
            let start = line.indexOf("C2RStubs ") ?? continue
            let operands = line[start + "C2RStubs ".size..]
            if (!operands.startsWith("0, ") && !operands.startsWith("1, ")) {
                continue
            }
            for (name in operands[3..].split(", ")) {
                if (name == short || name.startsWith("${short},")) {
                    return true
                }
                if (!isAlnum(name)) {
                    break
                }
            }
        }
        return false
    }

    func linkElf(runtime: String, shared: String, aliases: ArrayList<String>): Unit {
        let merge = list(["-r"])
        merge.add(all: aliases)
        merge.add("--whole-archive")
        if (lto) {
            merge.add(optimize())
        } else {
            for (name in LINK_ORDER) {
                merge.add(archive(name))
            }
        }
        merge.add("--no-whole-archive")
        merge.add(all: asmObjects)
        let raw = "${out}/runtime.unlocalized.o"
        merge.add(all: ["-o", raw])
        tools.run(tools.find(["ld.lld", "ld"], overrides: ["CJCJ_LD"]), merge)

        // lld --defsym does not propagate st_size. Swap the two names
        // after resolution so the public data symbol has its real ABI size.
        let localize = ArrayList<String>()
        for ((name, implementation) in bindings where isPublicData(name)) {
            localize.add(all: ["--redefine-sym=${name}=${implementation}", "--redefine-sym=${implementation}=${name}"])
        }
        let linked = "${out}/runtime.localized.o"
        localize.add(all: ["--wildcard", "--localize-symbol=__atomic_*", "--localize-symbol=*.ti",
            "--localize-symbol=cjcj_wrap_*", raw, linked])
        tools.run(objcopy, localize)

        let link = linkCommand()
        link.add(all: ["-shared", "-Wl,-z,defs", "-Wl,--version-script=${root}/src/local_export.map",
            "-Wl,-soname,libcangjie-runtime.so", linked, "-lc", "-ldl"])
        if (target.platform.startsWith("linux-")) {
            link.add("-lpthread")
        }
        link.add(all: ["-o", shared])
        clang(link.toArray())

        // local_export.map has no effect on a static link. Give the archive the
        // same globals as the shared library; a program could otherwise clash
        // with, or interpose on, every internal name.
        let merged = "${out}/cjcj-runtime-merged.o"
        let abi = StringBuilder()
        for (name in definedSymbols(shared, dynamic: true)) {
            abi.append("${name}\n")
        }
        writeText("${out}/runtime-abi.txt", abi.toString())
        tools.run(objcopy, list(["--keep-global-symbols=${out}/runtime-abi.txt", linked, merged]))
        archiveObjects(runtime, list([merged]))
    }

    prop nm: String {
        get() {
            tools.find(["llvm-nm", "nm"], overrides: ["CJCJ_NM", "NM"])
        }
    }

    // Global definitions, without symbol versions or archive member headers.
    func definedSymbols(artifact: String, dynamic!: Bool = false): HashSet<String> {
        let args = list(["-gj", "--defined-only"])
        if (dynamic) {
            args.add("-D")
        }
        args.add(artifact)
        let defined = HashSet<String>()
        for (line in tools.run(nm, args).split("\n") where !line.trimAscii().isEmpty()) {
            defined.add(line.trimAscii().split("@")[0])
        }
        return defined
    }

    func linkCommand(): ArrayList<String> {
        let link = list(["-fuse-ld=lld", "-nostdlib"])
        link.add(all: linkOptions)
        return link
    }

    // Optimize before resolving the stub/data aliases. Keep external linkage
    // for assembly entry points and share the same PIC object across .a/.so.
    // The larger inlining budget folds zAllocHeapBytesRetry into NewObject.
    // zMutatorPark and the stack walkers require a real frame chain.
    func optimize(): String {
        let plugin = passPlugin()
        let whole = ArrayList<String>()
        for (name in LINK_ORDER) {
            whole.add(archive(name))
        }
        whole.add(all: asmModules)
        whole.add(all: ["-o", "${out}/runtime.bc"])
        tools.run(tools.find(["llvm-link"]), whole)
        // Run the cjc --lto=full prelink pass *after* llvm-link. Otherwise
        // CJFillMetadata treats imported rt_loader calls as read-only and
        // removes loaderSetRuntimeHook before its definition is visible.
        let opt = tools.find(["opt"])
        tools.run(opt, list(["-load-pass-plugin=${plugin}", "-passes=cangjie-lto-prelink", "--cj-disable-lto-reflection",
            "--cangjie-lto", "${out}/runtime.bc", "-o", "${out}/runtime.prelink.bc"]))
        // This freestanding frontend has no @NoInline annotation. Keep the
        // relocation frame out of the leaf even at the runtime's LTO threshold.
        tools.run(opt, list(["-O3", "-inline-threshold=450",
            "-force-attribute=_CN12rt_zgc_cycle20zMccReadRefFieldSlowHmmmm:noinline", "${out}/runtime.prelink.bc", "-o",
            "${out}/runtime.opt.bc"]))
        tools.run(tools.find(["llc"]), list(["-O3", "-frame-pointer=all", "-relocation-model=pic", "-filetype=obj",
            "${out}/runtime.opt.bc", "-o", "${out}/runtime.lto.o"]))
        return "${out}/runtime.lto.o"
    }

    func passPlugin(): String {
        for (suffix in [".so", ".dylib", ".dll"]) {
            let path = "${tools.llvm}/lib/libcjcj-llvm-passes-plugin${suffix}"
            if (exists(path)) {
                return path
            }
        }
        fail("no libcjcj-llvm-passes-plugin in ${tools.llvm}/lib; the Linux runtime needs the cjcj SDK")
    }

    // Mach-O and COFF keep archive members and have no ELF --defsym.
    func imageAssembly(nativeIr: String): Unit {
        let asmDir = "${root}/packages/rt_asm/src/asm"
        let darwin = target.kind == "darwin"
        let platformUnit = if (darwin) { "${target.arch}_darwin" } else { "x86_64_win" }
        let units = match (platformUnit) {
            // Same sources as ELF; GlobalAsm lowers the symbol syntax.
            case "x86_64_darwin" => ["x86_64", "cpu_gate_x86_64", "rt_stubs_x86_64"]
            case "aarch64_darwin" => ["aarch64", "rt_stubs_aarch64"]
            case _ => [platformUnit]
        }
        writeAliases()
        asmObjects.add("${out}/native-aliases.o")
        start {clang(["-c", "${out}/native-aliases.S", "-o", "${out}/native-aliases.o"])}
        for (unit in units) {
            let output = "${out}/${unit}.o"
            asmObjects.add(output)
            let ir = if (unit == target.arch || unit == platformUnit) { nativeIr } else { "" }
            start {globalAsm("${asmDir}/${unit}.cj", output, layout: true, nativeIr: ir)}
        }
        start {globalAsm("${asmDir}/cjstart_${platformUnit}.cj", "${libDir}/cjstart.o")}
        if (!darwin) {
            start {globalAsm("${asmDir}/cjstartdllentry_x86_64_win.cj", "${libDir}/cjstartdllentry.o")}
        }
    }

    // Resolve private calls in place, rename data (never duplicate storage), and
    // give public functions a tail branch so stack arguments and return
    // addresses survive unchanged.
    func writeAliases(): Unit {
        let darwin = target.kind == "darwin"
        let prefix = if (darwin) { "_" } else { "" }
        let branch = if (darwin && target.arch == "aarch64") { "b" } else { "jmp" }
        let overrides = HashMap<String, String>()
        let all = ArrayList<(String, String)>(bindings)
        let typeInfos = list(TYPE_INFOS)
        typeInfos.add(all: EXTRA_TYPE_INFOS)
        if (!darwin) {
            // Win64 uses pointer-sized SOCKET and HANDLE parameters.
            for (name in ["SchdfdRegister", "SchdfdRegisterAndNetpollAdd", "SchdfdDeregister", "SchdfdWait",
                "SchdfdWaitTimeout"]) {
                overrides["CJ_${name}"] = "win${name}"
            }
            all.add(("MRT_CompleteWindowsExceptionReturn", "rtCompleteWindowsExceptionReturn"))
        }
        let wrappers = HashMap<String, String>()
        for (line in readText("${root}/src/cjcj_abi_bridge.S").split("\n") where line.startsWith("PreserveTlsBridge ")) {
            let pair = line["PreserveTlsBridge ".size..].split(", ")
            wrappers[pair[0]] = pair[1].trimAscii()
        }
        let code = StringBuilder(".text\n")
        let renames = StringBuilder()
        for ((name, implementation) in all where name != "CJ_MCC_ThrowException") {
            // Native assembly already owns CJ_MCC_ThrowException.
            let callee = overrides.get(name) ?? wrappers.get(implementation) ?? implementation
            if (name.startsWith("MCC_")) {
                renames.append("${prefix}${name} ${prefix}${callee}\n")
            } else if (isPublicData(name)) {
                renames.append("${prefix}${callee} ${prefix}${name}\n")
            } else {
                code.append(".p2align 2\n.globl ${prefix}${name}\n${prefix}${name}:\n    ${branch} ${prefix}${callee}\n")
            }
        }
        // Keep compiler support symbols private to this runtime's namespace.
        for (operation in ["load_2", "load_4", "load_8", "store_2", "store_4", "store_8", "fetch_or_2", "fetch_and_2"]) {
            renames.append("${prefix}__atomic_${operation} ${prefix}cjcj_atomic_${operation}\n")
        }
        for (symbol in typeInfos) {
            let id = cIdentifier(symbol)
            renames.append("${prefix}${symbol} ${prefix}cjcj_${id}\n")
            if (!darwin) {
                renames.append(".refptr.${symbol} .refptr.cjcj_${id}\n")
            }
        }
        if (darwin) {
            code.append(".subsections_via_symbols\n")
        }
        writeText("${out}/native-symbols.txt", renames.toString())
        writeText("${out}/native-aliases.S", code.toString())
    }

    func linkImage(runtime: String, shared: String, artifacts: ArrayList<String>): Unit {
        // Flatten package archives, then consistently rename references AND
        // definitions, including data referenced from other packages.
        let raw = "${out}/runtime.unbound.a"
        removeIfExists(raw)
        let members = list(["qcL", raw])
        for (name in LINK_ORDER) {
            members.add(archive(name))
        }
        members.add(all: asmObjects)
        tools.run(archiver, members)
        tools.run(objcopy, list(["--redefine-syms=${out}/native-symbols.txt", raw, runtime]))
        tools.run(archiver, list(["s", runtime]))

        let link = linkCommand()
        if (target.kind == "darwin") {
            link.add(all: ["-dynamiclib", "-Wl,-all_load", "-Wl,-undefined,error",
                "-Wl,-install_name,@rpath/libcangjie-runtime.dylib", runtime, "-lSystem", "-o", shared])
        } else {
            let query = list(["--target=${target.triple}"])
            query.add(all: targetFlags)
            query.add("--print-libgcc-file-name")
            let builtins = tools.run(tools.clang, query).trimAscii()
            let importLibrary = "${sharedDir}/libcangjie-runtime.dll.a"
            artifacts.add(importLibrary)
            // No CRT constructors. The runtime is initialized explicitly by InitCJRuntime.
            link.add(all: ["-shared", "-Wl,--entry,cjcj_dll_entry", "-Wl,--out-implib=${importLibrary}",
                "${root}/src/windows_x86_64_exports.def", "-Wl,--whole-archive", runtime, "-Wl,--no-whole-archive",
                "-lkernel32", "-lws2_32", "-lsynchronization", "-lpsapi", "-lucrt", builtins, "-o", shared])
        }
        clang(link.toArray())
    }

    func buildWasm(): Unit {
        start {compilePackage("rt_wasm")}
        let asmDir = "${root}/packages/rt_wasm/asm"
        let flags = if (threads) { ["-matomics", "-mbulk-memory"] } else { Array<String>() }
        let cfg = ",cjw_threads=${if (threads) { "on" } else { "off" }}"
        let objects = ArrayList<String>()
        let assemble = {name: String, cfg: String, extra: Array<String> =>
            let output = "${out}/${name}.o"
            objects.add(output)
            let all = list(flags)
            all.add(all: extra)
            start {globalAsm("${asmDir}/${name}.cj", output, cfg: cfg, flags: all.toArray())}
        }
        assemble("wasm_worker", cfg, [])
        assemble("wasm_start", "", [])
        assemble("wasm_eh_jspi", cfg, ["-mexception-handling", "-mreference-types"])
        // Only wasm32-js replaces wasi-libc's preview1 layer with JavaScript imports.
        if (target.platform == "wasm32-js") {
            assemble("wasm_js_host", cfg, [])
        }
        finish()
        let runtime = "${libDir}/libcangjie-runtime.a"
        copy(archive("rt_wasm"), to: runtime, overwrite: true)
        let args = list(["rcs", runtime])
        args.add(all: objects)
        tools.run(archiver, args)
        copy(runtime, to: "${sharedDir}/libcangjie-runtime.a", overwrite: true)
    }

    // The .def is the common ABI manifest. Two loader helpers are PE-only.
    func checkSymbols(artifacts: ArrayList<String>): Unit {
        let exports = ArrayList<String>()
        for (line in readText("${root}/src/windows_x86_64_exports.def").split("\n") where line.startsWith(" ")) {
            let text = line.trimAscii()
            var end = 0
            while (end < text.size && isIdent(text[end])) {
                end++
            }
            let peOnly = text.startsWith("_CN9rt_loader23peRegisterLoadedModules") ||
                text.startsWith("_CN9rt_loader26peLocateMainMetadataHeader")
            if (end > 0 && (target.kind == "windows" || !peOnly)) {
                exports.add(text[0..end])
            }
        }
        for (artifact in artifacts) {
            for (line in tools.run(nm, list(["-gj", artifact])).split("\n")) {
                let symbol = line.trimAscii()
                let name = if (symbol.startsWith("__imp_")) { symbol["__imp_".size..] } else { symbol }
                let bare = if (name.startsWith("_")) { name[1..] } else { name }
                if (name.startsWith("?") || name.startsWith("_Z") || bare.startsWith("_Z") || name.startsWith("MCC_") ||
                    bare.startsWith("MCC_") || name.startsWith("__atomic_") || bare.startsWith("__atomic_") ||
                    (name.endsWith(".ti") && !name.contains(" "))) {
                    fail("forbidden global in ${artifact}: ${symbol}")
                }
                // A static program resolves a versioned libc reference to its own
                // definition of that name, so the object must not contain one.
                if (target.kind == "elf" && artifact.endsWith(".a") && symbol.contains("@")) {
                    fail("versioned reference in ${artifact}: ${symbol}")
                }
            }
            // PE exports are checked by the SDK's COFF reader. A stripped DLL need
            // not contain an nm symbol table, so verify its import library here.
            var prefix = ""
            if (artifact.endsWith(".dll.a")) {
                prefix = "__imp_"
            } else if (artifact.endsWith(".dylib") || (artifact.endsWith("runtime.a") && target.kind == "darwin")) {
                prefix = "_"
            } else if (!artifact.endsWith(".so") && !artifact.endsWith("runtime.a")) {
                continue
            }
            let defined = definedSymbols(artifact, dynamic: artifact.endsWith(".so"))
            for (name in ["signal", "sigprocmask"] where defined.contains(prefix + name)) {
                fail("libc function defined in ${artifact}: ${prefix}${name}")
            }
            for (name in exports where !defined.contains(prefix + name)) {
                fail("missing ${prefix}${name} in ${artifact}")
            }
        }
    }
}

func ensureDir(path: String): Unit {
    if (!exists(path)) {
        Directory.create(path, recursive: true)
    }
}

func copyTree(from: String, to: String): Unit {
    for (path in filesUnder(from, recursive: true)) {
        let destination = to + path[from.size..]
        ensureDir(Path(destination).parent.toString())
        copy(path, to: destination, overwrite: true)
    }
}

func installHeader(root: String, prefix: String): Unit {
    let dir = "${prefix}/runtime/include"
    ensureDir(dir)
    copy("${root}/include/Cangjie.h", to: "${dir}/Cangjie.h", overwrite: true)
}

func inputFiles(root: String): ArrayList<String> {
    let inputs = list(["${root}/build.cj", "${root}/cjpm.toml"])
    inputs.add(all: filesUnder("${root}/src", recursive: true))
    for ((name, _) in PACKAGES) {
        inputs.add(all: filesUnder("${root}/packages/${name}", recursive: true))
    }
    inputs.add(all: filesUnder("${root}/packages/rt_wasm", recursive: true))
    inputs.removeIf {path =>
        path.contains("/tests/") || !(path.endsWith(".cj") || path.endsWith(".ll") || path.endsWith(".S") ||
            path.endsWith(".def") || path.endsWith(".map") || path.endsWith(".txt") || path.endsWith(".toml"))
    }
    inputs.add("${root}/include/Cangjie.h")
    return inputs
}

func checkHygiene(root: String): Unit {
    for (dir in ["packages", "src"]) {
        for (path in filesUnder("${root}/${dir}", recursive: true)) {
            for (suffix in [".c", ".cc", ".cpp", ".cxx", ".hpp"] where path.endsWith(suffix)) {
                fail("the runtime contains no C or C++, found ${path}")
            }
        }
    }
}

// cjpm releases without CJPM_MANIFEST_DIR run scripts in the package root.
func packageRoot(): String {
    let dir = env("CJPM_MANIFEST_DIR")
    return canonicalize(if (dir.isEmpty()) { "." } else { dir }).toString()
}

func buildRuntime(): Unit {
    let root = packageRoot()
    for (path in inputFiles(root)) {
        println("cjpm::rerun-if-changed=${path}")
    }
    for (name in ENV_INPUTS) {
        println("cjpm::rerun-if-env-changed=${name}")
    }
    checkHygiene(root)
    let requested = if (env("OUT_DIR").isEmpty()) { "${root}/target/cjcj-runtime" } else { env("OUT_DIR") }
    ensureDir(requested)
    let stage = canonicalize(requested).toString()
    let build = RuntimeBuild(root, stage)
    println("cjpm::rerun-if-changed=${build.tools.frontend}")
    build.build()
    installHeader(root, stage)

    var prefix = stage
    if (!env("CJCJ_INSTALL_PREFIX").isEmpty()) {
        ensureDir(env("CJCJ_INSTALL_PREFIX"))
        prefix = canonicalize(env("CJCJ_INSTALL_PREFIX")).toString()
    }
    if (prefix != stage) {
        installHeader(root, prefix)
        for (dir in [build.libDir, build.sharedDir, build.moduleDir]) {
            copyTree(dir, prefix + dir[stage.size..])
        }
    }
    let tuple = build.target.tuple
    if (!build.compileOnly) {
        println("cjpm::link-search=native=${prefix}/runtime/lib/${tuple}")
    }
    println("cjpm::metadata=root=${prefix}")
    println("cjpm::metadata=lib=${prefix}/lib/${tuple}")
    println("cjpm::metadata=runtime=${prefix}/runtime/lib/${tuple}")
    println("cjpm::metadata=modules=${prefix}/modules/${tuple}")
}

func lowerOne(arguments: Array<String>): Unit {
    let options = HashMap<String, String>()
    for (argument in arguments) {
        let at = argument.indexOf("=") ?? fail("expected KEY=VALUE, got '${argument}'")
        options[argument[0..at]] = argument[at + 1..]
    }
    let option = {name: String => options.get(name) ?? ""}
    let root = packageRoot()
    if (!option("CLANG").isEmpty()) {
        setVariable("CJCJ_CLANG", option("CLANG"))
    }
    let arch = option("ARCH")
    let unit = GlobalAsm(root, Tools(), arch, option("OS"), option("TRIPLE"))
    unit.cfg = option("CFG")
    unit.layout = option("LAYOUT") == "ON"
    unit.flags.add(all: words(option("FLAGS")))
    if (!option("BINDINGS").isEmpty()) {
        unit.bindings = readText(option("BINDINGS"))
    }
    if (option("PACKAGE_IR") == "ON") {
        // Hosted package harnesses supply their own lifecycle and TypeInfo symbols.
        unit.nativeIr = nativeIrParts(root, option("OS"), option("OS"))[0]
    }
    let work = "${option("OUTPUT")}.asm"
    ensureDir(work)
    unit.lower(canonicalize(option("SOURCE")).toString(), option("OUTPUT"), canonicalize(work).toString())
}

main(args: Array<String>): Int64 {
    try {
        if (args.isEmpty() || args[0] == "pre-build") {
            buildRuntime()
        } else if (args[0] == "global-asm") {
            lowerOne(args[1..])
        }
        return 0
    } catch (e: Exception) {
        println("cjpm::error=${e.message.replace("\n", " ")}")
        eprintln(e.message)
        return 1
    }
}
