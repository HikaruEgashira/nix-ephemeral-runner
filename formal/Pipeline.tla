----------------------------- MODULE Pipeline -----------------------------
EXTENDS Naturals, FiniteSets, Sequences

CONSTANT Legacy
Jobs == {"A", "B"}
Empty == <<0, "-">>
Host(stage, lease) == [stage |-> stage, lease |-> lease]
Idle == Host("idle", Empty)
Watching == {"watch", "restored"}

VARIABLES intake, disk, host, slot, actual, notices, stable
vars == <<intake, disk, host, slot, actual, notices, stable>>
Taken == {pair[2] : pair \in actual}
Used == {pair[1] : pair \in actual}
Submitted == notices.acked \cup notices.failed
Ready == intake = "acked" /\ notices.saved = Empty

Init ==
    /\ intake = "sqs" /\ disk = [pending |-> {}, binding |-> Empty, intent |-> FALSE, picked |-> "-"]
    /\ host = Idle /\ slot = 0 /\ actual = {} /\ stable = FALSE
    /\ notices = [saved |-> Empty, acked |-> {}, failed |-> {}, writer |-> <<>>, samples |-> {}]

SaveBatch ==
    /\ intake \in {"sqs", "replay"} /\ intake' = "saved" /\ disk' = [disk EXCEPT !.pending = Jobs]
    /\ UNCHANGED <<host, slot, actual, notices, stable>>
AckBatch ==
    /\ intake = "saved" /\ intake' = "acked"
    /\ UNCHANGED <<disk, host, slot, actual, notices, stable>>

Reserve ==
    /\ Ready /\ host = Idle
    /\ \E job \in disk.pending : host' = Host("held", <<Cardinality(actual) + 1, job>>)
    /\ UNCHANGED <<intake, disk, slot, actual, notices, stable>>
Jit ==
    /\ host.stage = "held"
    /\ IF host.lease[2] \in Taken
       THEN /\ host' = Idle /\ disk' = [disk EXCEPT !.pending = @ \ {host.lease[2]}]
       ELSE /\ host' = Host("armed", host.lease)
            /\ disk' = [disk EXCEPT !.binding = host.lease, !.intent = TRUE, !.picked = "-"]
    /\ UNCHANGED <<intake, slot, actual, notices, stable>>
ClaimSlot ==
    /\ host.stage = "armed" /\ slot = 0
    /\ slot' = host.lease[1] /\ host' = Host("unsaved", host.lease)
    /\ UNCHANGED <<intake, disk, actual, notices, stable>>
SaveRunner ==
    /\ host.stage = "unsaved" /\ host' = Host("watch", host.lease)
    /\ disk' = [disk EXCEPT !.intent = FALSE]
    /\ UNCHANGED <<intake, slot, actual, notices, stable>>
Pickup ==
    /\ slot # 0 /\ slot \notin Used
    /\ \E job \in Jobs \ Taken : actual' = actual \cup {<<slot, job>>}
    /\ UNCHANGED <<intake, disk, host, slot, notices, stable>>

SaveEvent ==
    /\ Ready /\ host.stage \in Watching \cup {"idle"}
    /\ \E event \in actual \ notices.acked :
        LET matches == event[1] = host.lease[1]
            key == IF Legacy /\ matches /\ host.stage = "restored" THEN host.lease[2] ELSE event[2]
        IN /\ disk' = [disk EXCEPT !.pending = @ \ {key}, !.intent = FALSE,
                                   !.picked = IF matches THEN event[2] ELSE @]
           /\ notices' = [notices EXCEPT !.saved = event]
    /\ UNCHANGED <<intake, host, slot, actual, stable>>
AckAndSubmit(success) ==
    /\ notices.saved # Empty
    /\ notices' = [notices EXCEPT !.acked = IF success THEN @ \cup {notices.saved} ELSE @,
                                  !.failed = IF success THEN @ ELSE {notices.saved},
                                  !.saved = Empty, !.writer = Append(@, notices.saved)]
    /\ UNCHANGED <<intake, disk, host, slot, actual, stable>>
Observe ==
    /\ notices.writer # <<>>
    /\ \E accepted \in BOOLEAN :
        notices' = [notices EXCEPT !.writer = Tail(@),
                     !.samples = IF accepted THEN @ \cup {Head(notices.writer)} ELSE @]
    /\ UNCHANGED <<intake, disk, host, slot, actual, stable>>

Cleanup ==
    /\ slot \in Used /\ slot' = 0
    /\ UNCHANGED <<intake, disk, host, actual, notices, stable>>
Release ==
    /\ Ready /\ host.stage \in Watching /\ slot = 0 /\ host' = Idle
    /\ UNCHANGED <<intake, disk, slot, actual, notices, stable>>
Restart ==
    /\ ~stable /\ intake' = IF intake = "saved" THEN "replay" ELSE intake
    /\ host' = IF slot = 0 THEN Idle ELSE Host(IF disk.intent THEN "restored" ELSE "watch", disk.binding)
    /\ notices' = [notices EXCEPT !.saved = Empty, !.writer = <<>>]
    /\ UNCHANGED <<disk, slot, actual, stable>>
Stabilize ==
    /\ ~stable /\ stable' = TRUE
    /\ UNCHANGED <<intake, disk, host, slot, actual, notices>>

Drained == Ready /\ disk.pending = {} /\ host = Idle /\ slot = 0
           /\ notices.acked = actual /\ notices.writer = <<>>
Forward == SaveBatch \/ AckBatch \/ Reserve \/ Jit \/ ClaimSlot \/ SaveRunner \/ Pickup
           \/ SaveEvent \/ AckAndSubmit(TRUE) \/ Observe \/ Cleanup \/ Release
Next == Forward \/ Restart \/ Stabilize \/ (~stable /\ notices.failed = {} /\ AckAndSubmit(FALSE))
        \/ (Drained /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Stabilize) /\ WF_vars(Forward)

PendingUntilPickup == intake # "sqs" => Jobs \ Taken \subseteq disk.pending
AckAfterSave ==
    /\ intake \in {"saved", "replay"} => disk.pending = Jobs
    /\ \A event \in Submitted : event[2] \notin disk.pending
LeaseSafety ==
    /\ slot # 0 => host.stage \in Watching \cup {"unsaved"} /\ slot = host.lease[1]
    /\ host.stage # "held" /\ host # Idle => host.lease = disk.binding
    /\ host.stage \in {"armed", "unsaved"} => disk.intent
    /\ host.stage \in Watching /\ slot = 0 => host.lease[1] \in Used
ExecutionSafety ==
    /\ actual \subseteq (1..2) \X Jobs /\ Cardinality(actual) = Cardinality(Taken)
    /\ Cardinality(actual) = Cardinality(Used)
    /\ disk.picked # "-" => <<disk.binding[1], disk.picked>> \in actual
ObservationSafety ==
    /\ notices.samples \subseteq Submitted /\ Submitted \subseteq actual
    /\ \A index \in DOMAIN notices.writer : notices.writer[index] \in Submitted
Converges == <>[](Drained /\ Taken = Jobs)
=============================================================================
