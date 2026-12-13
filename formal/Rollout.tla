------------------------------ MODULE Rollout ------------------------------
EXTENDS Naturals

CONSTANT Transactional
VARIABLES source, host, run
vars == <<source, host, run>>

Latest == 2
Triggers == {"timer", "notice", "force"}
Inputs(rev) == IF rev = 0 THEN 0 ELSE 1
DispatcherInputs(rev) == IF rev = 2 THEN 1 ELSE 0
Image(rev, base) == [conf |-> rev, files |-> rev, dispatcher |-> DispatcherInputs(rev), cli |-> base, lower |-> base]
Idle == [phase |-> "idle", by |-> "", target |-> 0, previous |-> 0, base |-> 0, tests |-> {}]
Init ==
    /\ source = [main |-> 0, checked |-> 0, s3 |-> 0, notice |-> 0, weekly |-> TRUE, healthy |-> FALSE]
    /\ host = [holders |-> {}, applied |-> 0, failed |-> 0, journal |-> FALSE,
               saved |-> Image(0, 0), live |-> Image(0, 0)]
    /\ run = Idle

External(nextSource) == /\ source' = nextSource /\ UNCHANGED <<host, run>>
Push == /\ source.main < Latest /\ External([source EXCEPT !.main = @ + 1])
CheckMain ==
    /\ source.checked = 0 /\ source.s3 < source.main
    /\ External([source EXCEPT !.checked = source.main])
Upload ==
    /\ source.checked # 0
    /\ \E wanted \in {source.notice, source.checked} :
        External([source EXCEPT !.s3 = source.checked, !.checked = 0, !.notice = wanted])
Heal == /\ ~source.healthy /\ External([source EXCEPT !.healthy = TRUE])
Expire == /\ host.failed # 0 /\ host' = [host EXCEPT !.failed = 0] /\ UNCHANGED <<run, source>>

Acquire(by) ==
    /\ host.holders = {}
    /\ CASE by = "timer" -> TRUE
         [] by = "notice" -> source.notice # 0
         [] by = "force" -> source.weekly /\ source.s3 # 0
    /\ host' = [host EXCEPT !.holders = @ \cup {by}]
    /\ run' = [Idle EXCEPT !.by = by, !.phase = IF host.journal THEN "recover" ELSE "fetch"]
    /\ source' = [source EXCEPT !.notice = IF by = "notice" THEN 0 ELSE @,
                                 !.weekly = IF by = "force" THEN FALSE ELSE @]
BusyTimer == /\ host.holders # {} /\ UNCHANGED vars
Start == \E by \in Triggers : Acquire(by)
Advance(nextRun, nextHost) == /\ run' = nextRun /\ host' = nextHost /\ UNCHANGED source
Finish(updated) == Advance(Idle, [updated EXCEPT !.holders = {}])
Recover ==
    /\ run.phase = "recover"
    /\ Advance([run EXCEPT !.phase = "fetch"], [host EXCEPT !.live = host.saved, !.journal = FALSE])
Fetch ==
    LET rev == source.s3
        current == host.live.cli
        candidate == IF run.by = "force" THEN Latest + rev
                     ELSE IF Inputs(current) = Inputs(rev) THEN current ELSE rev
    IN /\ run.phase = "fetch"
       /\ IF run.by # "force" /\ rev \in {host.applied, host.failed}
          THEN Finish(host)
          ELSE Advance([run EXCEPT !.phase = "pre", !.target = rev, !.base = candidate, !.previous = current], host)
Pre ==
    /\ run.phase = "pre"
    /\ Advance([run EXCEPT !.phase = "placeConf", !.tests = {<<"pre", run.target, run.base>>}],
               [host EXCEPT !.journal = Transactional])
PlaceConf ==
    /\ run.phase = "placeConf"
    /\ Advance([run EXCEPT !.phase = "placeFiles"], [host EXCEPT !.live.conf = run.target])
PlaceFiles ==
    /\ run.phase = "placeFiles"
    /\ Advance([run EXCEPT !.phase = "restart"], [host EXCEPT !.live.files = run.target])
RestartIfChanged ==
    /\ run.phase = "restart"
    /\ Advance([run EXCEPT !.phase = "promote"],
               [host EXCEPT !.live.dispatcher = IF DispatcherInputs(host.saved.files) # DispatcherInputs(host.live.files)
                                                THEN DispatcherInputs(host.live.files) ELSE @])
Promote ==
    /\ run.phase = "promote"
    /\ Advance([run EXCEPT !.phase = "post"], [host EXCEPT !.live.cli = run.base])
Post ==
    /\ run.phase = "post"
    /\ Advance([run EXCEPT !.phase = IF host.live.lower = host.live.cli THEN "gui" ELSE "buildGui",
                           !.tests = @ \cup {<<"post", host.live.files, host.live.cli>>}], host)
BuildGui ==
    /\ run.phase = "buildGui"
    /\ Advance([run EXCEPT !.phase = "gui"], [host EXCEPT !.live.lower = host.live.cli])
Gui ==
    /\ run.phase = "gui"
    /\ Advance([run EXCEPT !.phase = "commit", !.tests = @ \cup {<<"gui", host.live.files, host.live.lower>>}], host)
Commit ==
    /\ run.phase = "commit"
    /\ Finish([host EXCEPT !.applied = run.target, !.saved = host.live, !.failed = 0, !.journal = FALSE])

RejectPre == /\ run.phase = "pre" /\ Finish([host EXCEPT !.failed = run.target])
TestFailed ==
    /\ run.phase \in {"post", "gui"}
    /\ Advance([run EXCEPT !.phase = "rollback"], host)
Rollback ==
    /\ run.phase = "rollback"
    /\ Advance([run EXCEPT !.phase = "restored"],
               [host EXCEPT !.live = [host.saved EXCEPT !.cli = run.previous,
                         !.lower = IF Transactional THEN host.saved.lower ELSE host.live.lower]])
Reject ==
    /\ run.phase = "restored"
    /\ Finish([host EXCEPT !.failed = run.target, !.journal = FALSE])
Interrupted ==
    /\ run.phase \in {"fetch", "placeConf", "placeFiles", "restart", "promote", "post", "buildGui", "gui", "commit", "recover"}
    /\ Finish(host)
RollbackFailed ==
    /\ run.phase = "rollback"
    /\ Finish([host EXCEPT !.failed = run.target, !.live.conf = host.saved.conf])
Progress == Recover \/ Fetch \/ Pre \/ PlaceConf \/ PlaceFiles \/ RestartIfChanged \/ Promote
            \/ Post \/ BuildGui \/ Gui \/ Commit \/ Rollback \/ Reject
Fault == ~source.healthy /\ (RejectPre \/ TestFailed \/ Interrupted \/ RollbackFailed)
Next == Push \/ CheckMain \/ Upload \/ Heal \/ Expire \/ Start \/ BusyTimer \/ Progress \/ Fault
Spec == Init /\ [][Next]_vars
        /\ WF_vars(Push) /\ WF_vars(CheckMain) /\ WF_vars(Upload)
        /\ WF_vars(Heal) /\ WF_vars(Expire) /\ WF_vars(Start) /\ WF_vars(Progress)

SingleWriter == IF run.phase = "idle" THEN host.holders = {} ELSE host.holders = {run.by}
Generation ==
    /\ host.applied <= source.s3 /\ source.s3 <= source.main
    /\ source.checked # 0 => source.s3 < source.checked /\ source.checked <= source.main
    /\ run.target # 0 => host.applied <= run.target /\ run.target <= source.s3
    /\ host.saved = Image(host.applied, host.saved.cli) /\ Inputs(host.saved.cli) = Inputs(host.applied)
BaseChoice ==
    run.target # 0 =>
        /\ Inputs(run.base) = Inputs(run.target)
        /\ (run.base = run.previous) = (run.by # "force" /\ Inputs(run.target) = Inputs(run.previous))
Accepted ==
    run.phase = "commit" =>
        /\ run.tests = {<<phase, run.target, run.base>> : phase \in {"pre", "post", "gui"}}
        /\ host.live = Image(run.target, run.base)
RollbackIntact == run.phase = "restored" => host.live = host.saved
SafeToServe == ~host.journal => host.live = host.saved
IdleClean == (run.phase = "idle" /\ ~host.journal) => host.live = host.saved
Convergence == <>[](source.main = Latest /\ source.s3 = Latest /\ host.applied = Latest
                    /\ ~host.journal /\ host.live = host.saved)
=============================================================================
