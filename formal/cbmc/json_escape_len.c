/* Worst-case JSON escape length: 6 bytes per input byte plus two quotes.
 * Checked for every 64-bit input length. -DBUGGY computes in 32 bits.
 * Abstract model; not extracted from source. */
#include <stdint.h>

uint64_t nondet_u64(void);

int main(void) {
    uint64_t n = nondet_u64();
#ifdef BUGGY
    __CPROVER_assume(n <= UINT32_MAX);
    uint32_t total = (uint32_t)n * 6u + 2u;
#else
    if (n > (UINT64_MAX - 2) / 6) {
        return 0;
    }
    uint64_t total = n * 6 + 2;
#endif
    __CPROVER_assert(total >= 2 && total - 2 >= n, "escaped length covers the input");
    __CPROVER_assert((total - 2) / 6 == n, "escaped length does not wrap");
    return 0;
}
