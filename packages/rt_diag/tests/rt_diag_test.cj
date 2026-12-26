package rt_diag_test

import rt_diag.*

main(): Int64 {
    if (diagIsCpuProfiling()) { return 1 }
    if (!diagStartCpuProfiling()) { return 2 }
    if (!diagIsCpuProfiling()) { return 3 }
    if (diagStartCpuProfiling()) { return 4 }
    if (diagStopCpuProfiling(-1i32)) { return 5 }
    if (diagIsCpuProfiling()) { return 6 }
    return 0
}
