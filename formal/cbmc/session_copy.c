/* Session copy: one size query, one bounded copy, no retry loop.
 * -DBUGGY grows and retries until the size is stable, which a concurrent
 * renewal can postpone forever. Abstract model; not extracted from source. */
#include <stddef.h>
#define MAXLEN 4

size_t nondet_size(void);

static size_t session_size(void) {
    size_t n = nondet_size();
    __CPROVER_assume(n <= MAXLEN);
    return n;
}

int main(void) {
    unsigned char src[MAXLEN], dst[MAXLEN];
    size_t cap = session_size();
    size_t need = session_size();
    size_t copied = 0;
    unsigned rounds = 0;
#ifdef BUGGY
    while (rounds < 3) {
        rounds++;
        if (need <= cap) {
            copied = need;
            break;
        }
        cap = need;
        need = session_size();
    }
#else
    rounds++;
    if (need <= cap) {
        copied = need;
    }
#endif
    for (size_t i = 0; i < copied; i++) {
        dst[i] = src[i];
    }
    __CPROVER_assert(copied <= cap, "copy stays inside the caller buffer");
    __CPROVER_assert(rounds <= 1, "copy terminates after one round");
    return 0;
}
