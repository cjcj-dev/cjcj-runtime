---------------------------- MODULE AtomicBufPool ----------------------------
(* One-slot buffer pool over AtomicOptionReference.                         *)
(* take: slot.swap(None), allocate when empty; put: slot.swap(Some(buf)),   *)
(* a displaced buffer is garbage.  Ids are recycled only once unreferenced. *)
EXTENDS Naturals
CONSTANTS Consumers, Producers, Ids,
          AtomicTake,    \* swap(None); FALSE = load() then store(None)
          PutAfterUse    \* buffer returned only after its last use
VARIABLES slot, pc, hold
vars == <<slot, pc, hold>>
Agents == Consumers \cup Producers

Init == slot = 0 /\ pc = [a \in Agents |-> "idle"] /\ hold = [a \in Agents |-> 0]

Live == {slot} \cup {hold[a] : a \in Agents}
Fresh == CHOOSE i \in Ids \ Live : \A j \in Ids \ Live : i <= j

Take(c) ==
  /\ AtomicTake /\ pc[c] = "idle" /\ slot' = 0
  /\ hold' = [hold EXCEPT ![c] = IF slot = 0 THEN Fresh ELSE slot]
  /\ pc' = [pc EXCEPT ![c] = "use"]
Load(c) ==
  /\ ~AtomicTake /\ pc[c] = "idle" /\ slot' = slot
  /\ hold' = [hold EXCEPT ![c] = IF slot = 0 THEN Fresh ELSE slot]
  /\ pc' = [pc EXCEPT ![c] = IF slot = 0 THEN "use" ELSE "loaded"]
Clear(c) ==
  /\ pc[c] = "loaded" /\ slot' = 0 /\ hold' = hold /\ pc' = [pc EXCEPT ![c] = "use"]
Put(c) ==
  /\ PutAfterUse /\ pc[c] = "use" /\ slot' = hold[c]
  /\ hold' = [hold EXCEPT ![c] = 0] /\ pc' = [pc EXCEPT ![c] = "idle"]
EarlyPut(c) ==
  /\ ~PutAfterUse /\ pc[c] = "use" /\ slot' = hold[c] /\ hold' = hold
  /\ pc' = [pc EXCEPT ![c] = "tail"]
EndUse(c) ==
  /\ pc[c] = "tail" /\ slot' = slot
  /\ hold' = [hold EXCEPT ![c] = 0] /\ pc' = [pc EXCEPT ![c] = "idle"]
Produce(p) ==
  /\ pc[p] = "idle" /\ slot' = slot
  /\ hold' = [hold EXCEPT ![p] = Fresh] /\ pc' = [pc EXCEPT ![p] = "fill"]
Donate(p) ==
  /\ pc[p] = "fill" /\ slot' = hold[p]
  /\ hold' = [hold EXCEPT ![p] = 0] /\ pc' = [pc EXCEPT ![p] = "idle"]

Next == \/ \E c \in Consumers : \/ Take(c) \/ Load(c) \/ Clear(c)
                                \/ Put(c) \/ EarlyPut(c) \/ EndUse(c)
        \/ \E p \in Producers : Produce(p) \/ Donate(p)
Spec == Init /\ [][Next]_vars

Active(a) == pc[a] \in {"use", "tail"}
ExclusiveOwnership ==
  \A a, b \in Consumers : a # b /\ Active(a) /\ Active(b) => hold[a] # hold[b]
PooledNotActive == \A c \in Consumers : Active(c) => hold[c] # slot
=============================================================================
