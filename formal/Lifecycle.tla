---------------------------- MODULE Lifecycle ----------------------------
EXTENDS Naturals

CONSTANT Legacy
ASSUME Legacy \in {"none", "parent", "intent", "clock", "name", "probe", "stop", "retry", "pickup"}

VARIABLES phase, queue, job, unit, runner, orphan, notDue, stable
vars == <<phase, queue, job, unit, runner, orphan, notDue, stable>>

Binding == [repo |-> "repo", label |-> "cli", name |-> "same-name", id |-> 7]
Foreign == {[Binding EXCEPT !.repo = "other"], [Binding EXCEPT !.id = 8],
            [Binding EXCEPT !.id = 0]}
Matches(event) == event.name = Binding.name /\ (Legacy = "name" \/ event = Binding)

Current == [status |-> "open", attempt |-> 1]
Completed == [Current EXCEPT !.status = "completed"]
Superseded == [Current EXCEPT !.attempt = 2]
Unknown == [Current EXCEPT !.attempt = 0]
Fresh == [status |-> "unchecked-first-under-120s", attempt |-> 1]
Snapshots == {Current, Completed, Superseded, Unknown, Fresh}
NoGrant == [status |-> "none", attempt |-> 0]
Admissible(parent) == parent.status # "completed" /\ parent.attempt = 1

EmptyUnit == [state |-> "absent", picked |-> "none", age |-> 0, verified |-> FALSE]
EmptyRunner == [record |-> "none", grant |-> NoGrant, busy |-> FALSE,
                lead |-> 0, recent |-> 0]
Min(left, right) == IF left < right THEN left ELSE right
Delay(count) == IF count <= 2 THEN 0 ELSE Min(1800, 60 * (2 ^ (count - 3)))
Charge(previous) ==
    LET count == Min(8, previous.count + 1)
    IN [previous EXCEPT !.attempted = TRUE, !.count = count, !.retry = Delay(count), !.saved = Delay(count)]

Init ==
    /\ phase = "ready"
    /\ queue = [pending |-> TRUE, attempted |-> FALSE, count |-> 0, retry |-> 0, saved |-> 0]
    /\ job = "queued"
    /\ unit = EmptyUnit
    /\ runner = EmptyRunner
    /\ orphan = FALSE /\ notDue = FALSE /\ stable = FALSE

Reserve ==
    /\ phase = "ready" /\ queue.pending /\ queue.retry = 0
    /\ phase' = "reserved"
    /\ UNCHANGED <<queue, job, unit, runner, orphan, notDue, stable>>

Jit(parent) ==
    /\ phase = "reserved" /\ job = "queued"
    /\ parent # Fresh \/ ~queue.attempted
    /\ IF Admissible(parent) \/ Legacy = "parent"
       THEN /\ phase' = "granted"
            /\ runner' = [runner EXCEPT !.grant = parent]
            /\ UNCHANGED <<queue, job, notDue>>
       ELSE IF parent = Unknown
            THEN /\ phase' = "ready"
                 /\ queue' = [queue EXCEPT !.attempted = TRUE, !.retry = 10, !.saved = 10]
                 /\ notDue' = TRUE /\ UNCHANGED <<job, runner>>
            ELSE /\ phase' = "ready" /\ job' = "obsolete"
                 /\ queue' = [queue EXCEPT !.pending = FALSE]
                 /\ UNCHANGED <<runner, notDue>>
    /\ UNCHANGED <<unit, orphan, stable>>

NotQueued ==
    /\ phase = "reserved"
    /\ phase' = "ready" /\ job' = IF job = "picked" THEN job ELSE "obsolete"
    /\ queue' = [queue EXCEPT !.pending = FALSE]
    /\ UNCHANGED <<unit, runner, orphan, notDue, stable>>

GraceRetry ==
    /\ phase = "reserved" /\ job = "queued"
    /\ phase' = "ready" /\ notDue' = TRUE
    /\ queue' = [queue EXCEPT !.attempted = TRUE, !.retry = 10, !.saved = IF Legacy = "retry" THEN 0 ELSE 10]
    /\ UNCHANGED <<job, unit, runner, orphan, stable>>

DeadlinePassed ==
    /\ notDue /\ notDue' = FALSE
    /\ queue' = [queue EXCEPT !.retry = 0, !.saved = 0]
    /\ UNCHANGED <<phase, job, unit, runner, orphan, stable>>

WriteIntent ==
    /\ phase = "granted" /\ phase' = "armed"
    /\ runner' = [runner EXCEPT !.record = IF Legacy = "intent" THEN "none" ELSE "intent"]
    /\ queue' = IF Legacy = "intent" THEN queue ELSE Charge(queue)
    /\ notDue' = (queue'.retry > 0)
    /\ UNCHANGED <<job, unit, orphan, stable>>

Submit ==
    /\ phase = "armed" /\ phase' = "submitted"
    /\ unit' = [unit EXCEPT !.state = "inflight"]
    /\ UNCHANGED <<queue, job, runner, orphan, notDue, stable>>

UnitStarted ==
    /\ unit.state = "inflight"
    /\ phase' = IF phase = "recover" THEN "recover" ELSE "unsaved"
    /\ unit' = [unit EXCEPT !.state = "live"]
    /\ runner' = [runner EXCEPT !.lead = IF Legacy = "clock" THEN 1 ELSE 0]
    /\ UNCHANGED <<queue, job, orphan, notDue, stable>>

StartRejected ==
    /\ phase = "granted" \/ unit.state = "inflight"
    /\ phase' = "verify" /\ unit' = EmptyUnit
    /\ UNCHANGED <<queue, job, runner, orphan, notDue, stable>>

Persist ==
    /\ phase = "unsaved" /\ phase' = "watch"
    /\ runner' = [runner EXCEPT !.record = "runner", !.recent = unit.age]
    /\ queue' = IF Legacy = "intent" THEN Charge(queue) ELSE queue
    /\ notDue' = (queue'.retry > 0)
    /\ UNCHANGED <<job, unit, orphan, stable>>

Restart ==
    /\ phase # "recover"
    /\ phase' = IF phase = "ready" THEN "ready" ELSE "recover"
    /\ queue' = [queue EXCEPT !.retry = queue.saved]
    /\ runner' = IF runner.record = "none" THEN EmptyRunner
                 ELSE [runner EXCEPT !.busy = FALSE, !.recent = 0]
    /\ UNCHANGED <<job, unit, orphan, notDue, stable>>

Adopt ==
    /\ phase = "recover" /\ unit.state \in {"live", "draining"}
    /\ runner.record \in {"intent", "runner"}
    /\ phase' = IF unit.state = "draining" THEN "verify" ELSE "watch"
    /\ runner' = [runner EXCEPT !.record = "runner", !.recent = Min(2, unit.age + runner.lead)]
    /\ UNCHANGED <<queue, job, unit, orphan, notDue, stable>>

AdoptWithoutBinding ==
    /\ phase = "recover" /\ unit.state = "live" /\ runner.record = "none"
    /\ phase' = "ready" /\ orphan' = TRUE
    /\ unit' = EmptyUnit /\ runner' = EmptyRunner
    /\ UNCHANGED <<queue, job, notDue, stable>>

Pickup(which) ==
    /\ unit.state = "live" /\ unit.picked = "none"
    /\ unit' = [unit EXCEPT !.picked = which]
    /\ job' = IF which = "A" THEN "picked" ELSE job
    /\ UNCHANGED <<phase, queue, runner, orphan, notDue, stable>>

ObserveBusy ==
    /\ phase = "watch" /\ unit.state = "live" /\ ~runner.busy /\ unit.picked # "none"
    /\ runner' = [runner EXCEPT !.busy = TRUE]
    /\ UNCHANGED <<phase, queue, job, unit, orphan, notDue, stable>>

ObserveOther ==
    /\ phase = "watch" /\ unit.state = "live" /\ unit.picked = "B" /\ ~unit.verified /\ queue.pending
    /\ unit' = [unit EXCEPT !.verified = TRUE]
    /\ runner' = [runner EXCEPT !.busy = TRUE]
    /\ queue' = IF Legacy = "pickup" THEN queue ELSE [queue EXCEPT !.count = 0, !.retry = 0, !.saved = 0]
    /\ notDue' = (queue'.retry > 0)
    /\ UNCHANGED <<phase, job, orphan, stable>>

ObservePickup ==
    /\ phase \in {"watch", "ready"} /\ job = "picked" /\ queue.pending
    /\ queue' = [queue EXCEPT !.pending = FALSE]
    /\ UNCHANGED <<phase, job, unit, runner, orphan, notDue, stable>>

SameNameEvent ==
    /\ phase = "watch" /\ unit.state = "live"
    /\ \E event \in Foreign : runner' = [runner EXCEPT !.busy = @ \/ Matches(event)]
    /\ UNCHANGED <<phase, queue, job, unit, orphan, notDue, stable>>

Age ==
    /\ unit.state = "live" /\ unit.age < 2
    /\ unit' = [unit EXCEPT !.age = @ + 1]
    /\ runner' = [runner EXCEPT !.recent = Min(2, @ + 1)]
    /\ UNCHANGED <<phase, queue, job, orphan, notDue, stable>>

IdleTimeout ==
    /\ phase = "watch" /\ unit.state = "live" /\ unit.picked = "none" /\ ~runner.busy
    /\ unit.age + runner.lead >= 2
    /\ phase' = "stop"
    /\ UNCHANGED <<queue, job, unit, runner, orphan, notDue, stable>>

StopAccepted ==
    /\ phase = "stop" /\ unit.state = "live"
    /\ phase' = "verify" /\ unit' = [unit EXCEPT !.state = "draining"]
    /\ UNCHANGED <<queue, job, runner, orphan, notDue, stable>>

StopFailed ==
    /\ phase = "stop" /\ unit.state = "live"
    /\ phase' = IF Legacy = "stop" THEN "ready" ELSE "watch"
    /\ UNCHANGED <<queue, job, unit, runner, orphan, notDue, stable>>

UnitProbeFailed ==
    /\ phase \in {"watch", "verify"} /\ unit.state # "absent"
    /\ phase' = IF Legacy = "probe" THEN "ready" ELSE phase
    /\ UNCHANGED <<queue, job, unit, runner, orphan, notDue, stable>>

BrokerQueryFailed ==
    /\ phase = "watch" /\ ~runner.busy
    /\ UNCHANGED vars

UnitExited ==
    /\ unit.state \in {"live", "draining"}
    /\ unit' = [unit EXCEPT !.state = "absent"]
    /\ UNCHANGED <<phase, queue, job, runner, orphan, notDue, stable>>

ConfirmInactive ==
    /\ phase \in {"verify", "watch", "stop", "recover"} /\ unit.state = "absent"
    /\ phase' = "confirmed"
    /\ UNCHANGED <<queue, job, unit, runner, orphan, notDue, stable>>

Release ==
    /\ phase = "confirmed" /\ phase' = "ready"
    /\ unit' = EmptyUnit /\ runner' = EmptyRunner
    /\ UNCHANGED <<queue, job, orphan, notDue, stable>>

Stabilize ==
    /\ ~stable /\ stable' = TRUE
    /\ UNCHANGED <<phase, queue, job, unit, runner, orphan, notDue>>

Forward ==
    \/ Reserve \/ Jit(Current) \/ Jit(Fresh) \/ Jit(Completed) \/ Jit(Superseded) \/ NotQueued
    \/ DeadlinePassed \/ WriteIntent \/ Submit \/ UnitStarted \/ Persist \/ Adopt
    \/ ObserveBusy \/ ObserveOther \/ ObservePickup \/ Age \/ IdleTimeout \/ StopAccepted
    \/ ((unit.state = "draining" \/ runner.busy) /\ UnitExited)
    \/ ConfirmInactive \/ Release

Fault ==
    \/ Restart \/ GraceRetry \/ Jit(Unknown) \/ StartRejected \/ StopFailed
    \/ UnitProbeFailed \/ BrokerQueryFailed

Next ==
    \/ Forward \/ Stabilize \/ (~stable /\ Fault)
    \/ Pickup("A") \/ Pickup("B") \/ SameNameEvent \/ UnitExited \/ AdoptWithoutBinding
    \/ (phase = "ready" /\ ~queue.pending /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars /\ WF_vars(Stabilize) /\ WF_vars(Forward)

TypeOK ==
    /\ phase \in {"ready", "reserved", "granted", "armed", "submitted", "unsaved",
                 "recover", "watch", "stop", "verify", "confirmed"}
    /\ queue \in [pending : BOOLEAN, attempted : BOOLEAN, count : 0..8, retry : {0,10,60,120,240,480,960,1800},
                 saved : {0,10,60,120,240,480,960,1800}]
    /\ job \in {"queued", "picked", "obsolete"}
    /\ unit \in [state : {"absent", "inflight", "live", "draining"}, picked : {"none", "A", "B"}, age : 0..2, verified : BOOLEAN]
    /\ runner \in [record : {"none", "intent", "runner"}, grant : Snapshots \cup {NoGrant},
                  busy : BOOLEAN, lead : 0..1, recent : 0..2]
    /\ orphan \in BOOLEAN /\ notDue \in BOOLEAN /\ stable \in BOOLEAN

EligibleGrant == runner.grant \in {NoGrant, Current, Fresh}
Held == phase # "ready"
LeaseSafety == unit.state # "absent" => Held /\ phase # "confirmed"
IntentBeforeStart == unit.state # "absent" => runner.record # "none"
NoDuplicate == orphan => unit.state # "live"
NoEarlyRestore == phase = "watch" => runner.recent <= unit.age
NoEarlyTimeout == phase = "stop" => unit.age = 2
BusyHasPickup == runner.busy => unit.picked # "none"
KeepPending == job = "queued" => queue.pending
RespectBackoff == phase = "reserved" => ~notDue
RetrySaved == queue.retry = queue.saved /\ (notDue = (queue.retry > 0))
NoFalsePenalty == unit.verified => queue.count = 0 /\ queue.retry = 0 /\ queue.attempted

ReleaseProgress == Held ~> ~Held
RetryProgress == (queue.pending /\ ~Held) ~> (Held \/ ~queue.pending)
PickupProgress == (job = "picked") ~> ~queue.pending
LaunchProgress == (job = "queued") ~> (unit.state = "live" \/ job # "queued")
=============================================================================
