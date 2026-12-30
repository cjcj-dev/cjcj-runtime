-------------------------- MODULE PackageInitPurge --------------------------
(* loaderPackageInitBegin racing loaderPackageInitPurgeImage                *)
(* (packages/rt_loader/src/package_init.cj).                                *)
(* Bodies run entirely under the coordinator lock are single actions; the   *)
(* unlocked status re-check, futex compare-and-sleep and relock are         *)
(* separate actions.  Purge skips INITIALIZING slots, zeroes the others.    *)
EXTENDS Naturals
CONSTANTS Procs, Slots, MaxPurge,
          Revalidate,       \* re-check package/unit/phase key after relock
          PurgeBumpsFutex   \* remedy: keep futex word monotonic + wake on purge
VARIABLES slots, pc, at, seq, fgen, purges, gen, bad
vars == <<slots, pc, at, seq, fgen, purges, gen, bad>>

KeyOf(p) == IF p = 3 THEN 2 ELSE 1        \* process 3 uses another package
Zero(fx) == [key |-> 0, st |-> "UNINIT", own |-> 0, fx |-> fx, gen |-> 0]

Init == /\ slots = [i \in Slots |-> Zero(0)]
        /\ pc = [p \in Procs |-> "idle"]
        /\ at = [p \in Procs |-> 1]
        /\ seq = [p \in Procs |-> 0]
        /\ fgen = [p \in Procs |-> 0]
        /\ purges = 0 /\ gen = 0 /\ bad = "none"

(* Loop head and tail of Begin, evaluated under the lock on slot i of S. *)
Decide(S, p, i, g) ==
  LET sl == S[i] IN
  IF sl.st = "INIT" /\ sl.own # p
  THEN /\ slots' = S /\ pc' = [pc EXCEPT ![p] = "check"]
       /\ seq' = [seq EXCEPT ![p] = sl.fx] /\ bad' = bad
  ELSE IF sl.st # "UNINIT"
  THEN /\ slots' = S /\ pc' = [pc EXCEPT ![p] = "done"] /\ seq' = seq
       /\ bad' = IF sl.key # KeyOf(p) THEN "result" ELSE bad
  ELSE /\ slots' = [S EXCEPT ![i].st = "INIT", ![i].own = p]
       /\ pc' = [pc EXCEPT ![p] = "own"] /\ seq' = seq
       /\ bad' = IF sl.key # KeyOf(p) \/ sl.gen # g THEN "bind" ELSE bad

Begin(p) ==
  /\ pc[p] = "idle"
  /\ LET hit  == {i \in Slots : slots[i].key = KeyOf(p)}
         free == {i \in Slots : slots[i].key = 0}
         Min(T) == CHOOSE i \in T : \A j \in T : i <= j
     IN IF hit # {}
        THEN LET i == Min(hit) IN
             /\ at' = [at EXCEPT ![p] = i]
             /\ fgen' = [fgen EXCEPT ![p] = slots[i].gen]
             /\ gen' = gen /\ Decide(slots, p, i, slots[i].gen)
        ELSE IF free # {}
        THEN LET i == Min(free)
                 S == [slots EXCEPT ![i] =
                        [key |-> KeyOf(p), st |-> "UNINIT", own |-> 0,
                         fx |-> IF PurgeBumpsFutex THEN slots[i].fx ELSE 0,
                         gen |-> gen + 1]]
             IN /\ at' = [at EXCEPT ![p] = i]
                /\ fgen' = [fgen EXCEPT ![p] = gen + 1]
                /\ gen' = gen + 1 /\ Decide(S, p, i, gen + 1)
        ELSE /\ pc' = [pc EXCEPT ![p] = "done"]
             /\ UNCHANGED <<slots, at, seq, fgen, gen, bad>>
  /\ UNCHANGED purges

Check(p) ==      \* unlocked status re-read before sleeping
  /\ pc[p] = "check"
  /\ pc' = [pc EXCEPT ![p] = IF slots[at[p]].st = "INIT" THEN "wait" ELSE "relock"]
  /\ UNCHANGED <<slots, at, seq, fgen, purges, gen, bad>>

FutexWait(p) ==  \* kernel compares and sleeps atomically
  /\ pc[p] = "wait"
  /\ pc' = [pc EXCEPT ![p] = IF slots[at[p]].fx = seq[p] THEN "sleep" ELSE "relock"]
  /\ UNCHANGED <<slots, at, seq, fgen, purges, gen, bad>>

SpuriousWake(p) ==
  /\ pc[p] = "sleep" /\ pc' = [pc EXCEPT ![p] = "relock"]
  /\ UNCHANGED <<slots, at, seq, fgen, purges, gen, bad>>

Relock(p) ==
  /\ pc[p] = "relock"
  /\ IF Revalidate /\ slots[at[p]].key # KeyOf(p)
     THEN pc' = [pc EXCEPT ![p] = "done"] /\ UNCHANGED <<slots, seq, bad>>
     ELSE Decide(slots, p, at[p], fgen[p])
  /\ UNCHANGED <<at, fgen, purges, gen>>

Publish(p, st) ==
  /\ pc[p] = "own"
  /\ slots' = [slots EXCEPT ![at[p]].st = st, ![at[p]].own = 0, ![at[p]].fx = @ + 1]
  /\ pc' = [q \in Procs |-> IF q = p THEN "done"
                            ELSE IF pc[q] = "sleep" /\ at[q] = at[p] THEN "relock"
                            ELSE pc[q]]
  /\ UNCHANGED <<at, seq, fgen, purges, gen, bad>>

Purge(k) ==
  LET hit == {i \in Slots : slots[i].key = k /\ slots[i].st # "INIT"} IN
  /\ purges < MaxPurge /\ hit # {}
  /\ slots' = [i \in Slots |-> IF i \notin hit THEN slots[i]
                 ELSE Zero(IF PurgeBumpsFutex THEN slots[i].fx + 1 ELSE 0)]
  /\ pc' = [q \in Procs |-> IF PurgeBumpsFutex /\ pc[q] = "sleep" /\ at[q] \in hit
                            THEN "relock" ELSE pc[q]]
  /\ purges' = purges + 1
  /\ UNCHANGED <<at, seq, fgen, gen, bad>>

Next == \/ \E p \in Procs : \/ Begin(p) \/ Check(p) \/ FutexWait(p)
                            \/ SpuriousWake(p) \/ Relock(p)
                            \/ \E st \in {"READY", "FAILED"} : Publish(p, st)
        \/ \E k \in {1, 2} : Purge(k)
Spec == Init /\ [][Next]_vars

(* A waiter never binds an owner token to a purged or reused slot. *)
NoStaleBind == bad # "bind"
(* A waiter never reports READY/FAILED read from another key's slot. *)
NoForeignResult == bad # "result"
(* Only an INITIALIZING slot has a publisher left to wake its sleepers.
   Violated unless PurgeBumpsFutex: see README, "Finding". *)
NoStrandedSleeper == \A p \in Procs : pc[p] = "sleep" => slots[at[p]].st = "INIT"
=============================================================================
