------------------------------- MODULE Fresh -------------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Wait, Legacy
VARIABLES lane, generation, gate, age, first, selected, done
vars == <<lane, generation, gate, age, first, selected, done>>
Jobs == {1, 2}

Init ==
    /\ lane \in {"same", "repo", "label", "heal"}
    /\ generation \in {"current", "old-unit", "old-id", "absent", "unknown", "busy"}
    /\ gate \in {"open", "attempted", "fresh-backoff", "retry-backoff", "fresh-unknown", "both-backoff"}
    /\ age \in [Jobs -> {Wait - 1, Wait, Wait + 1}]
    /\ first \in Jobs /\ selected = {} /\ done = FALSE

Uncertain == (IF gate = "fresh-unknown" THEN {1} ELSE {})
             \cup (IF generation = "unknown" THEN {2} ELSE {})
Delayed == (IF gate \in {"fresh-backoff", "both-backoff"} THEN {1} ELSE {})
           \cup (IF gate \in {"retry-backoff", "both-backoff"} THEN {2} ELSE {})
Young == {job \in Jobs : age[job] < Wait}
Ahead == IF age[1] = age[2] \/ Young = Jobs THEN first ELSE IF age[1] > age[2] THEN 1 ELSE 2
Waiting == generation \in {"current", "old-unit", "old-id"}
Covered == IF ~Waiting THEN {}
           ELSE IF lane \in {"repo", "label"} \/ 1 \in Uncertain THEN {2} ELSE {Ahead}
Base == Jobs \ (Uncertain \cup Covered \cup Delayed)
Spare == 1 \in Covered /\ 1 \in Young /\ gate \notin {"attempted", "fresh-backoff", "both-backoff"}
LiveRetry == 2 \in Base /\ 2 \in Young /\ generation = "current"
Select ==
    /\ selected' = IF ~Legacy /\ Spare /\ LiveRetry /\ lane = "same" THEN {1} ELSE Base
    /\ done' = TRUE
    /\ UNCHANGED <<lane, generation, gate, age, first>>
Spec == Init /\ [][Select]_vars

CountKept == done => Cardinality(selected) = Cardinality(Base)
Eligible == selected \subseteq Jobs \ (Uncertain \cup Delayed)
PreserveOrder == (done /\ selected # Base) =>
    /\ lane = "same" /\ generation = "current" /\ gate = "open"
    /\ age[1] < Wait /\ age[2] < Wait /\ first = 1 /\ Base = {2}
NoRedundantRetry == (done /\ lane = "same" /\ generation = "current" /\ gate = "open"
                     /\ age[1] < Wait /\ age[2] < Wait) => selected = {1}
=============================================================================
