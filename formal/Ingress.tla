----------------------------- MODULE Ingress -----------------------------
EXTENDS Naturals

CONSTANT Legacy

Bursts == {{"queuedA"},
           {"queuedA", "queuedB", "invalid"},
           {"queuedA", "queuedB", "completedB", "invalid"},
           {"queuedA", "copyA", "invalid"},
           {"queuedA", "copyA", "sweepA"},
           {"queuedB", "inProgressB", "completedB"},
           {"queuedB", "completedB", "sweepB"},
           {"queuedA", "source", "invalid"},
           {"sweepA"}}

QueuedA == {"queuedA", "copyA", "sweepA"}
QueuedB == {"queuedB", "sweepB"}
Terminal == {"inProgressB", "completedB"}
Notices == QueuedA \cup QueuedB \cup Terminal \cup {"source"}
Ready == {"idle", "restored"}
Empty == [pending |-> {}, finished |-> {}, syncWanted |-> FALSE, waitingA |-> FALSE]

VARIABLES burst, unsent, sqs, hidden, batch, todo, phase, live, saved, starts, stable
vars == <<burst, unsent, sqs, hidden, batch, todo, phase, live, saved, starts, stable>>
Delivered == burst \ unsent
Acknowledged == Delivered \ sqs

Init ==
    /\ burst \in Bursts
    /\ unsent = burst
    /\ sqs = {} /\ hidden = {} /\ batch = {} /\ todo = {}
    /\ phase = "idle" /\ live = Empty /\ saved = Empty
    /\ starts = 0 /\ stable = FALSE

Enqueue(messages) ==
    /\ \E message \in unsent \cap messages :
          /\ unsent' = unsent \ {message}
          /\ sqs' = sqs \cup {message}
    /\ UNCHANGED <<burst, hidden, batch, todo, phase, live, saved, starts, stable>>

EventBridge == Enqueue({"queuedA", "copyA", "queuedB", "invalid"} \cup Terminal)
Sweep == Enqueue({"sweepA", "sweepB"})
PublishSource == Enqueue({"source"})

Receive ==
    /\ phase \in Ready
    /\ batch' \in (SUBSET (sqs \ hidden)) \ {{}}
    /\ phase' = "parse"
    /\ UNCHANGED <<burst, unsent, sqs, hidden, todo, live, saved, starts, stable>>

Parse ==
    /\ phase = "parse"
    /\ todo' = batch \cap Notices
    /\ phase' = IF Legacy \/ todo' = {} THEN "ack" ELSE "handle"
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, live, saved, starts, stable>>

Apply(state, event) ==
    CASE event = "source" -> [state EXCEPT !.syncWanted = TRUE]
      [] event \in Terminal -> [state EXCEPT !.pending = @ \ {"B"},
                                            !.finished = @ \cup {"B"}]
      [] OTHER -> LET key == IF event \in QueuedA THEN "A" ELSE "B"
                  IN IF key \in state.pending \cup state.finished THEN state
                     ELSE [state EXCEPT !.pending = @ \cup {key}]

HandleOne ==
    /\ phase = "handle"
    /\ \E event \in todo :
          /\ live' = Apply(live, event)
          /\ todo' = todo \ {event}
    /\ phase' = IF todo' = {} THEN "save" ELSE "handle"
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, saved, starts, stable>>

AtomicReplace ==
    /\ phase = "save"
    /\ saved' = live
    /\ phase' = IF Legacy THEN "idle" ELSE "ack"
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, todo, live, starts, stable>>

DeleteMessageBatch(succeeded) ==
    /\ phase = "ack"
    /\ sqs' = sqs \ succeeded
    /\ hidden' = hidden \cup (batch \ succeeded)
    /\ batch' = {}
    /\ phase' = IF todo = {} THEN "idle" ELSE "handle"
    /\ UNCHANGED <<burst, unsent, todo, live, saved, starts, stable>>

AckFailure == ~stable /\ DeleteMessageBatch({})
PartialAck ==
    /\ ~stable
    /\ \E succeeded \in (SUBSET batch) \ {{}, batch} : DeleteMessageBatch(succeeded)

Abandon(nextPhase) ==
    /\ ~stable
    /\ hidden' = hidden \cup batch
    /\ batch' = {} /\ todo' = {}
    /\ phase' = nextPhase
    /\ live' = IF nextPhase = "down" THEN Empty ELSE live
    /\ UNCHANGED <<burst, unsent, sqs, saved, starts, stable>>

HandleFailure == phase = "handle" /\ Abandon("idle")
SaveFailure == phase = "save" /\ Abandon("idle")
Crash == phase # "down" /\ Abandon("down")

RestartLoad ==
    /\ phase = "down"
    /\ live' = saved /\ phase' = "restored"
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, todo, saved, starts, stable>>

VisibilityTimeout ==
    /\ hidden # {}
    /\ hidden' = {}
    /\ UNCHANGED <<burst, unsent, sqs, batch, todo, phase, live, saved, starts, stable>>

NeedsRunner == "A" \in live.pending /\ ~live.waitingA
ScheduleAndCheckpoint ==
    /\ phase \in Ready /\ live = saved /\ NeedsRunner
    /\ starts' = starts + 1
    /\ live' = [live EXCEPT !.waitingA = TRUE]
    /\ saved' = live'
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, todo, phase, stable>>

Stabilize ==
    /\ ~stable /\ stable' = TRUE
    /\ UNCHANGED <<burst, unsent, sqs, hidden, batch, todo, phase, live, saved, starts>>

Drained == unsent = {} /\ sqs = {} /\ phase \in Ready
Progress == EventBridge \/ Sweep \/ PublishSource \/ Receive \/ Parse \/ HandleOne
            \/ AtomicReplace \/ DeleteMessageBatch(batch) \/ VisibilityTimeout
            \/ RestartLoad \/ ScheduleAndCheckpoint
Next == Progress \/ Stabilize \/ Crash \/ HandleFailure \/ SaveFailure \/ AckFailure \/ PartialAck
        \/ (Drained /\ ~NeedsRunner /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Stabilize) /\ WF_vars(Progress)

Queued(messages) == (IF messages \cap QueuedA # {} THEN {"A"} ELSE {})
                    \cup (IF messages \cap QueuedB # {} THEN {"B"} ELSE {})
Finished(messages) == IF messages \cap Terminal # {} THEN {"B"} ELSE {}
Consistent(state) ==
    /\ state.pending \subseteq Queued(Delivered)
    /\ state.finished \subseteq Finished(Delivered)
    /\ state.pending \cap state.finished = {}
    /\ state.syncWanted => "source" \in Delivered
    /\ state.waitingA => "A" \in state.pending

WellFormed ==
    /\ phase \in Ready \cup {"parse", "handle", "save", "ack", "down"}
    /\ unsent \subseteq burst /\ sqs \subseteq Delivered
    /\ hidden \subseteq sqs /\ batch \subseteq sqs \ hidden
    /\ todo \subseteq Delivered \cap Notices
    /\ (Legacy \/ todo \subseteq batch)
    /\ Consistent(live) /\ Consistent(saved)

AckAfterSave ==
    (phase = "ack" /\ batch \cap Notices # {}) =>
        (todo = {} /\ live = saved /\ \A event \in batch \cap Notices : Apply(saved, event) = saved)

ReplayIsIdempotent ==
    /\ \A event \in Acknowledged \cap Notices : Apply(saved, event) = saved
    /\ starts <= 1 /\ saved.waitingA = (starts = 1)

RestartRecovers ==
    phase = "restored" =>
        /\ live = saved
        /\ Queued(Delivered) \subseteq live.pending \cup live.finished \cup Queued(sqs)
        /\ Finished(Delivered) \subseteq live.finished \cup Finished(sqs)
        /\ "source" \in Delivered => (live.syncWanted \/ "source" \in sqs)

Converges == <>[](Drained /\ live = saved
                   /\ saved.pending = Queued(burst) \ Finished(burst)
                   /\ saved.finished = Finished(burst)
                   /\ saved.syncWanted = ("source" \in burst)
                   /\ starts = (IF "A" \in Queued(burst) THEN 1 ELSE 0))
=============================================================================
