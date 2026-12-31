-------------------------- MODULE TimDescGrowPurge --------------------------
(* timGenericMiss / timGrowDescsLocked racing loaderPurgeImageMetadata      *)
(* See type_info_generic.cj, type_info_manager.cj and type_info_registry.cj *)
(* in packages/rt_loader/src.                                              *)
(* The manager lock is dropped between Enter and Finish, so nested Enters,  *)
(* other threads and purges interleave there.                               *)
EXTENDS Naturals, Sequences
CONSTANTS Threads, MaxDepth, MaxTag, MaxPurge,
          ReReadDescs,      \* reload TIM_OFF_DESCS after reacquiring the lock
          PurgeWaitsOwner   \* purge blocks while TIM_OFF_BUILD_OWNER # 0
VARIABLES owner, buf, cap, descs, frames, purges, tag, bad
vars == <<owner, buf, cap, descs, frames, purges, tag, bad>>

(* A descriptor is <<tag, status>>: 0 failed, 1 initializing, 2 complete.   *)
(* buf identifies the live mapping; every lower id has been unmapped.       *)
Init == /\ owner = 0 /\ buf = 1 /\ cap = 1 /\ descs = <<<<1, 2>>>>
        /\ frames = [t \in Threads |-> <<>>]
        /\ purges = 0 /\ tag = 1 /\ bad = "none"

Enter(t) ==
  /\ owner \in {0, t} /\ tag < MaxTag /\ Len(frames[t]) < MaxDepth
  /\ LET full == Len(descs) >= cap
         nb == IF full THEN buf + 1 ELSE buf
     IN /\ buf' = nb
        /\ cap' = IF full THEN cap * 2 ELSE cap
        /\ descs' = Append(descs, <<tag + 1, 1>>)
        /\ frames' = [frames EXCEPT ![t] =
             Append(@, [idx |-> Len(descs) + 1, cached |-> nb, tag |-> tag + 1])]
  /\ tag' = tag + 1 /\ owner' = t
  /\ UNCHANGED <<purges, bad>>

Finish(t, st) ==
  /\ frames[t] # <<>>
  /\ LET f == frames[t][Len(frames[t])]
         w == IF ReReadDescs THEN buf ELSE f.cached
     IN IF w # buf THEN bad' = "stale" /\ descs' = descs
        ELSE IF f.idx > Len(descs) THEN bad' = "slot" /\ descs' = descs
        ELSE IF descs[f.idx][1] # f.tag THEN bad' = "slot" /\ descs' = descs
        ELSE bad' = bad /\ descs' = [descs EXCEPT ![f.idx] = <<f.tag, st>>]
  /\ frames' = [frames EXCEPT ![t] = SubSeq(@, 1, Len(@) - 1)]
  /\ owner' = IF Len(frames[t]) = 1 THEN 0 ELSE owner
  /\ UNCHANGED <<buf, cap, purges, tag>>

(* timRetireGenerics: drop the victim and everything not complete, compact. *)
Purge(victim) ==
  /\ purges < MaxPurge
  /\ PurgeWaitsOwner => owner = 0
  /\ descs' = SelectSeq(descs, LAMBDA d : d[2] = 2 /\ d[1] # victim)
  /\ bad' = IF owner # 0 THEN "compact" ELSE bad
  /\ purges' = purges + 1
  /\ UNCHANGED <<owner, buf, cap, frames, tag>>

Next == \/ \E t \in Threads : Enter(t) \/ \E st \in {0, 2} : Finish(t, st)
        \/ \E v \in {0} \cup {descs[i][1] : i \in {j \in 1..Len(descs) : descs[j][2] = 2}} : Purge(v)
Spec == Init /\ [][Next]_vars

NoStaleWrite == bad # "stale"
WriteHitsOwnDescriptor == bad # "slot"
NoCompactionDuringBuild == bad # "compact"
CountWithinCap == Len(descs) <= cap
=============================================================================
