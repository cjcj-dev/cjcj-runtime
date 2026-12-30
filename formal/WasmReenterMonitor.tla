------------------------- MODULE WasmReenterMonitor -------------------------
(* reenterMonitor racing monitorNotifyImpl                                  *)
(* (packages/rt_wasm/wasm_threads.cj).                                      *)
(* TargetedWrite=FALSE is the old whole-CjwMonitorScope write-back, which   *)
(* copies a signaled value sampled before the mutex was reacquired.         *)
EXTENDS Naturals, Sequences
CONSTANTS Waiters, MaxNotify, TargetedWrite
VARIABLES mutex, list, signaled, popped, reentered, snap, pc, npc, target, left
vars == <<mutex, list, signaled, popped, reentered, snap, pc, npc, target, left>>
Notifier == 99

Init == /\ mutex = 0 /\ list = <<>>
        /\ signaled = [w \in Waiters |-> 0] /\ popped = [w \in Waiters |-> 0]
        /\ reentered = [w \in Waiters |-> 0] /\ snap = [w \in Waiters |-> 0]
        /\ pc = [w \in Waiters |-> "start"]
        /\ npc = "idle" /\ target = 0 /\ left = MaxNotify

Enqueue(w) ==    \* lock, link selfWaiter, unlock
  /\ pc[w] = "start" /\ mutex = 0
  /\ list' = <<w>> \o list /\ pc' = [pc EXCEPT ![w] = "wait"]
  /\ UNCHANGED <<mutex, signaled, popped, reentered, snap, npc, target, left>>
Awake(w) ==      \* signal observed, or timeout with signaled = 0
  /\ pc[w] = "wait" /\ pc' = [pc EXCEPT ![w] = "sample"]
  /\ UNCHANGED <<mutex, list, signaled, popped, reentered, snap, npc, target, left>>
Sample(w) ==     \* scope read before CJ_MCC_MutexLock
  /\ pc[w] = "sample" /\ snap' = [snap EXCEPT ![w] = signaled[w]]
  /\ pc' = [pc EXCEPT ![w] = "lock"]
  /\ UNCHANGED <<mutex, list, signaled, popped, reentered, npc, target, left>>
Lock(w) ==
  /\ pc[w] = "lock" /\ mutex = 0 /\ mutex' = w /\ pc' = [pc EXCEPT ![w] = "write"]
  /\ UNCHANGED <<list, signaled, popped, reentered, snap, npc, target, left>>
WriteBack(w) ==
  /\ pc[w] = "write" /\ reentered' = [reentered EXCEPT ![w] = 1]
  /\ signaled' = IF TargetedWrite THEN signaled ELSE [signaled EXCEPT ![w] = snap[w]]
  /\ pc' = [pc EXCEPT ![w] = "test"]
  /\ UNCHANGED <<mutex, list, popped, snap, npc, target, left>>
Test(w) ==       \* signaled => return; otherwise unlink self; then unlock
  /\ pc[w] = "test"
  /\ list' = IF signaled[w] = 1 THEN list ELSE SelectSeq(list, LAMBDA x : x # w)
  /\ pc' = [pc EXCEPT ![w] = IF signaled[w] = 1 THEN "signaled" ELSE "timeout"]
  /\ mutex' = 0
  /\ UNCHANGED <<signaled, popped, reentered, snap, npc, target, left>>

NLock ==
  /\ npc = "idle" /\ left > 0 /\ mutex = 0
  /\ mutex' = Notifier /\ npc' = "pop" /\ left' = left - 1
  /\ UNCHANGED <<list, signaled, popped, reentered, snap, pc, target>>
NPop ==
  /\ npc = "pop"
  /\ IF list = <<>> THEN npc' = "unlock" /\ UNCHANGED <<list, popped, target>>
     ELSE /\ target' = Head(list) /\ popped' = [popped EXCEPT ![Head(list)] = 1]
          /\ list' = Tail(list) /\ npc' = "store"
  /\ UNCHANGED <<mutex, signaled, reentered, snap, pc, left>>
NStore ==
  /\ npc = "store" /\ signaled' = [signaled EXCEPT ![target] = 1]
  /\ npc' = "unlock" /\ target' = 0
  /\ UNCHANGED <<mutex, list, popped, reentered, snap, pc, left>>
NUnlock ==
  /\ npc = "unlock" /\ mutex' = 0 /\ npc' = "idle"
  /\ UNCHANGED <<list, signaled, popped, reentered, snap, pc, target, left>>

Next == \/ \E w \in Waiters : \/ Enqueue(w) \/ Awake(w) \/ Sample(w)
                              \/ Lock(w) \/ WriteBack(w) \/ Test(w)
        \/ NLock \/ NPop \/ NStore \/ NUnlock
Spec == Init /\ [][Next]_vars

(* Once notify has consumed a waiter's queue entry, its signal persists. *)
SignalNeverLost ==
  \A w \in Waiters : popped[w] = 1 /\ target # w => signaled[w] = 1 /\ pc[w] # "timeout"
(* A returned waiter's stack scope is no longer linked. *)
NoDanglingWaiter ==
  \A w \in Waiters : pc[w] \in {"signaled", "timeout"} =>
     reentered[w] = 1 /\ \A i \in 1..Len(list) : list[i] # w
=============================================================================
