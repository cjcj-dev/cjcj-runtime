/* Socket buffer refcount: two IO threads race one closer. Each loop turn runs
 * one atomic step of a nondeterministically chosen thread, so every
 * sequentially consistent interleaving of up to STEPS steps is covered.
 * -DBUGGY acquires with an unconditional increment instead of a CAS that
 * refuses zero. Abstract model; not extracted from source. */
#define IO 2
#define STEPS 24

enum { LOAD, CAS, USE, RELEASE, DONE };

unsigned nondet_uint(void);

static unsigned ref = 1, freed;

static void drop(void) {
    __CPROVER_assert(ref > 0, "refcount never underflows");
    ref--;
    if (ref == 0) {
        freed++;
    }
}

int main(void) {
    int pc[IO] = {LOAD, LOAD};
    unsigned seen[IO] = {0, 0};
    int closed = 0;

    for (int step = 0; step < STEPS; step++) {
        unsigned t = nondet_uint();
        __CPROVER_assume(t <= IO);
        if (t == IO) {
            if (!closed) {
                closed = 1;
                drop();
            }
            continue;
        }
        switch (pc[t]) {
        case LOAD:
#ifdef BUGGY
            ref++;
            pc[t] = USE;
#else
            seen[t] = ref;
            pc[t] = seen[t] == 0 ? DONE : CAS;
#endif
            break;
        case CAS:
            if (ref == seen[t]) {
                __CPROVER_assert(ref != 0, "CAS never revives a dead buffer");
                ref++;
                pc[t] = USE;
            } else {
                pc[t] = LOAD;
            }
            break;
        case USE:
            __CPROVER_assert(freed == 0, "no use after free");
            pc[t] = RELEASE;
            break;
        case RELEASE:
            drop();
            pc[t] = DONE;
            break;
        default:
            break;
        }
        __CPROVER_assert(freed <= 1, "buffer freed at most once");
    }
    if (closed && pc[0] == DONE && pc[1] == DONE) {
        __CPROVER_assert(freed == 1, "no leak once closed and drained");
    }
    return 0;
}
