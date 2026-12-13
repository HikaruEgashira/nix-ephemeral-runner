-------------------------- MODULE Observations --------------------------
EXTENDS Integers, FiniteSets, Sequences

CONSTANT Legacy
VARIABLES lane, state

Period == 300000
Grace == 30000
Day == 288 * Period
Stale == 36 * Period
First == Period
Boundary == First + Period
Cut == Boundary + Grace
Missing == -1
Max(left, right) == IF left > right THEN left ELSE right
InWindow(start, instant) == start <= instant /\ instant < start + Period

Fields == {"time", "queued", "oldestMs", "starting", "running", "peak", "started",
           "waitCount", "waitP50Ms", "waitP95Ms", "startupCount", "startupP95Ms",
           "dispatchCount", "dispatchP50Ms", "dispatchP95Ms"}
Public(row) == DOMAIN row = Fields /\ row.time \in Nat /\ row.time % Period = 0
               /\ \A field \in Fields : row[field] \in Nat \cup {Missing}

Launch(repo, requested, boot) == [repo |-> repo, requested |-> requested, boot |-> boot]
Known == [alpha |-> Launch("red", 91, Boundary - 2200),
          beta  |-> Launch("blue", 93, Boundary - 500),
          gamma |-> Launch("red", 94, Boundary)]
Event(action, repo, job, unit, started, created) ==
    [action |-> action, repo |-> repo, job |-> job, unit |-> unit,
     started |-> started, created |-> created, label |-> "2c"]
Pickup == Event("in_progress", "red", 92, "alpha", Boundary - 1000, Boundary - 20000)
Receipt(key) == CASE key = <<"red", 92>> -> Boundary - 4000
                  [] key = <<"blue", 92>> -> Boundary - 501
                  [] OTHER -> Missing
Events == [idle     |-> [Pickup EXCEPT !.action = "none"],
           queue    |-> [Pickup EXCEPT !.action = "queued"],
           progress |-> Pickup,
           complete |-> [Pickup EXCEPT !.action = "completed", !.created = Missing],
           foreign  |-> [Pickup EXCEPT !.repo = "blue", !.job = 95],
           label    |-> [Pickup EXCEPT !.label = "agent"],
           orphan   |-> [Pickup EXCEPT !.unit = "unknown"],
           second   |-> Event("in_progress", "blue", 92, "beta", Boundary - 1500, Boundary - 1500),
           edge     |-> Event("in_progress", "red", 96, "gamma", Boundary, Missing)]

EmptyMap == [key \in {} |-> Missing]
Insert(values, key, duration) ==
    [entry \in (DOMAIN values) \cup {key} |-> IF entry = key THEN duration ELSE values[entry]]
Percentile(values, percent) ==
    LET keys == DOMAIN values
        rank == (percent * Cardinality(keys) + 99) \div 100
    IN IF keys = {} THEN Missing ELSE
       CHOOSE value \in {values[key] : key \in keys} :
         /\ Cardinality({key \in keys : values[key] < value}) < rank
         /\ Cardinality({key \in keys : values[key] <= value}) >= rank

NewWindow(start) ==
    [observed |-> start = First, seen |-> {}, waits |-> EmptyMap, startups |-> EmptyMap, dispatch |-> EmptyMap,
     marked |-> {}, done |-> {}, queued |-> 0, oldestMs |-> Missing, starting |-> 2, running |-> 0, peak |-> 0]

CollectorInit ==
    /\ lane = "collector"
    /\ \E start \in {First, Boundary} :
         state = [start |-> start, now |-> Boundary - 1, cold |-> FALSE, facts |-> {}, existed |-> start = First,
                  disk |-> NewWindow(start), cache |-> NewWindow(start), published |-> {}]

Matches(event) ==
    /\ event.label = "2c" /\ event.action \in {"in_progress", "completed"}
    /\ event.unit \in DOMAIN Known /\ Known[event.unit].repo = event.repo

Collect(window, event, instant) ==
    LET start == state.start
        here == InWindow(start, instant)
        accept == /\ window.observed \/ here
                  /\ Matches(event) /\ InWindow(start, event.started)
                  /\ Legacy \/ instant <= start + Period + Grace
        key == <<event.repo, event.job>>
        enrich == accept /\ (~Legacy \/ key \notin window.seen)
        seen == IF accept THEN window.seen \cup {key} ELSE window.seen
        units == IF start = First THEN {"alpha", "beta"} ELSE {"gamma"}
        mark == /\ here /\ event.unit \in units /\ event.action \in {"in_progress", "completed"}
                /\ Legacy \/ Matches(event)
        marked == IF mark THEN window.marked \cup {event.unit} ELSE window.marked
        done == IF accept /\ event.action = "completed" THEN window.done \cup {event.unit} ELSE window.done
        waits == IF enrich /\ 0 < event.created /\ event.created <= event.started
                 THEN Insert(window.waits, key, event.started - event.created) ELSE window.waits
        startups == IF enrich /\ Known[event.unit].boot <= event.started + 999
                    THEN Insert(window.startups, key, Max(0, event.started - Known[event.unit].boot))
                    ELSE window.startups
        dispatch == IF enrich /\ 0 < Receipt(key) /\ Receipt(key) <= event.started + 999
                    THEN Insert(window.dispatch, key, Max(0, event.started - Receipt(key)))
                    ELSE window.dispatch
        queued == IF start = First /\ <<"red", 92>> \notin seen
                      /\ (window.queued = 1 \/ event.action = "queued") THEN 1 ELSE 0
        running == Cardinality(marked \ done)
        activity == IF here THEN running ELSE 0
        peak == Max(window.peak, Max(activity, IF accept THEN 1 ELSE 0))
    IN [observed |-> window.observed \/ here, seen |-> seen, marked |-> marked, done |-> done,
        waits |-> waits, startups |-> startups, dispatch |-> dispatch, peak |-> peak,
        queued |-> IF here THEN queued ELSE window.queued,
        oldestMs |-> IF ~here THEN window.oldestMs ELSE IF queued = 0 THEN Missing ELSE instant - Pickup.created,
        running |-> IF here THEN running ELSE window.running,
        starting |-> IF here THEN Cardinality(units \ marked) ELSE window.starting]

Summary(start, window) ==
    [time |-> start, queued |-> window.queued, oldestMs |-> window.oldestMs,
     starting |-> window.starting, running |-> window.running, peak |-> window.peak,
     started |-> Cardinality(window.seen), waitCount |-> Cardinality(DOMAIN window.waits),
     waitP50Ms |-> Percentile(window.waits, 50), waitP95Ms |-> Percentile(window.waits, 95),
     dispatchCount |-> IF window.seen # {} /\ DOMAIN window.dispatch = {} THEN Missing ELSE Cardinality(DOMAIN window.dispatch),
     dispatchP50Ms |-> Percentile(window.dispatch, 50), dispatchP95Ms |-> Percentile(window.dispatch, 95),
     startupCount |-> Cardinality(DOMAIN window.startups), startupP95Ms |-> Percentile(window.startups, 95)]

Deadline == state.start + Period + Grace
Ticks == {Boundary - 1, Boundary, Cut - 1, Cut, Cut + 1, Cut + Period, Cut + 2 * Period}
Evidence(tag, instant) ==
    /\ instant <= Deadline
    /\ IF state.start = First THEN tag \in {"progress", "complete", "second"}
       ELSE tag = "edge" /\ (state.existed \/ instant < Boundary + Period)

Observe(tag, instant) ==
    /\ state.now < Deadline /\ state.now <= instant
    /\ Events[tag].started <= instant
    /\ LET previous == IF state.cold THEN state.disk ELSE state.cache
           window == Collect(previous, Events[tag], instant)
           sealed == instant >= Deadline /\ window.observed
       IN state' = [state EXCEPT !.now = instant, !.cold = FALSE, !.disk = window, !.cache = window,
                       !.existed = @ \/ (Boundary <= instant /\ instant < Boundary + Period),
                       !.facts = IF Evidence(tag, instant) THEN @ \cup {tag} ELSE @,
                       !.published = IF sealed THEN {Summary(state.start, window)} ELSE {}]

Restart == /\ ~state.cold /\ state.now < Deadline
           /\ state' = [state EXCEPT !.cold = TRUE, !.cache = NewWindow(state.start)]

CollectorNext == /\ UNCHANGED lane
                 /\ \/ \E instant \in Ticks, tag \in DOMAIN Events : Observe(tag, instant)
                    \/ Restart
                    \/ state.now >= Deadline /\ UNCHANGED state

Bit(condition) == IF condition THEN 1 ELSE 0
Actual == Summary(state.start, state.disk)
PickupExact ==
    LET red == state.facts \cap {"progress", "complete"} # {}
        blue == "second" \in state.facts
        edge == "edge" \in state.facts
    IN /\ state.disk.seen = (IF red THEN {<<"red", 92>>} ELSE {})
                            \cup (IF blue THEN {<<"blue", 92>>} ELSE {})
                            \cup (IF edge THEN {<<"red", 96>>} ELSE {})
       /\ Actual.started = Bit(red) + Bit(blue) + Bit(edge)
       /\ Actual.startupCount = Bit(red) + Bit(edge)
       /\ Actual.startupP95Ms = (IF red THEN 1200 ELSE IF edge THEN 0 ELSE Missing)
       /\ Actual.dispatchCount = (IF edge THEN Missing ELSE Bit(red) + Bit(blue))
       /\ Actual.dispatchP50Ms = (IF blue THEN 0 ELSE IF red THEN 3000 ELSE Missing)
       /\ Actual.dispatchP95Ms = (IF red THEN 3000 ELSE IF blue THEN 0 ELSE Missing)
       /\ Actual.peak >= Actual.running
       /\ Actual.started > 0 => Actual.peak > 0

WaitExact ==
    LET long == "progress" \in state.facts
        zero == "second" \in state.facts
    IN /\ Actual.waitCount = Bit(long) + Bit(zero)
       /\ Actual.waitP50Ms = (IF zero THEN 0 ELSE IF long THEN 19000 ELSE Missing)
       /\ Actual.waitP95Ms = (IF long THEN 19000 ELSE IF zero THEN 0 ELSE Missing)

GaugeExact ==
    LET red == "progress" \in state.facts /\ "complete" \notin state.facts
        blue == "second" \in state.facts
    IN state.now < Boundary =>
       /\ Actual.running = Bit(red) + Bit(blue)
       /\ Actual.starting = 2 - Actual.started
       /\ "complete" \in state.facts => Actual.queued = 0

SealedOnly ==
    /\ state.cold \/ state.cache = state.disk
    /\ state.disk.observed = state.existed
    /\ state.published = (IF state.now >= Deadline /\ state.existed THEN {Actual} ELSE {})
    /\ \A row \in state.published : Public(row) /\ row.time + Period + Grace <= state.now
    /\ (Actual.queued = 0) = (Actual.oldestMs = Missing)

Zero == Summary(Boundary, [NewWindow(Boundary) EXCEPT !.starting = 0])
Measured == [Zero EXCEPT !.time = First, !.peak = 1, !.started = 1,
               !.waitCount = 1, !.waitP50Ms = 0, !.waitP95Ms = 0]
Unknown == [field \in Fields |-> IF field = "time" THEN Boundary + Period ELSE Missing]
Raw(row) == [field \in Fields \cup {"token", "repo", "job"} |->
              IF field \in Fields THEN row[field] ELSE "private"]
Packet(at, kind, rows) == [at |-> at, kind |-> kind, rows |-> rows]
Expired == Boundary + Day + 1
Sources ==
    [first     |-> Packet(Cut, "ok", <<Raw(Measured)>>),
     second    |-> Packet(Cut + Period, "ok", <<Raw([Zero EXCEPT !.oldestMs = 0, !.waitP95Ms = 0])>>),
     reverse   |-> Packet(Cut + Period, "ok", <<Raw(Zero), Raw(Measured)>>),
     unknown   |-> Packet(Cut + 2 * Period, "ok", <<Raw([Unknown EXCEPT !.startupP95Ms = 0])>>),
     missing   |-> Packet(Cut + 1, "missing", <<>>),
     empty     |-> Packet(Cut + 2 * Period + 1, "empty", <<>>),
     broken    |-> Packet(Cut + 2 * Period + 2, "invalid", <<>>),
     duplicate |-> Packet(Cut + 2, "ok", <<Raw(Measured), Raw(Measured)>>),
     future    |-> Packet(Cut + 3, "ok", <<Raw(Measured), Raw(Zero)>>),
     early     |-> Packet(Boundary, "ok", <<Raw(Measured)>>),
     conflict  |-> Packet(Cut, "ok", <<Raw([Zero EXCEPT !.time = First])>>),
     corrupt   |-> Packet(Cut + 4, "ok", <<Raw([Measured EXCEPT !.started = 0])>>),
     vacuum    |-> Packet(Expired, "empty", <<>>),
     replay    |-> Packet(Expired + 1, "ok", <<Raw(Measured)>>)]

Clean(raw) == [field \in Fields |->
    IF \/ field \in {"waitP50Ms", "waitP95Ms"} /\ raw.waitCount <= 0
       \/ field = "startupP95Ms" /\ raw.startupCount <= 0
       \/ field \in {"dispatchP50Ms", "dispatchP95Ms"} /\ raw.dispatchCount <= 0
       \/ field = "oldestMs" /\ raw.queued <= 0
    THEN Missing ELSE raw[field]]
Times(rows) == {row.time : row \in rows}
Latest(rows) == IF rows = {} THEN Missing ELSE CHOOSE last \in Times(rows) : \A stamp \in Times(rows) : last >= stamp
Keep(rows, now) == {row \in rows : row.time >= now - Day}
Valid(row, at) ==
    /\ Public(row) /\ row.time + Period + (IF Legacy THEN 0 ELSE Grace) <= at
    /\ Legacy \/ /\ row.started = Missing \/ Max(row.dispatchCount, Max(row.waitCount, row.startupCount)) <= row.started
                 /\ row.waitP95Ms = Missing \/ row.waitP50Ms <= row.waitP95Ms
                 /\ row.dispatchP95Ms = Missing \/ row.dispatchP50Ms <= row.dispatchP95Ms
                 /\ row.peak = Missing \/ row.running <= row.peak

Merge(item, input) ==
    IF item.checked > input.at THEN item ELSE
    LET rows == {Clean(input.rows[index]) : index \in DOMAIN input.rows}
        valid == /\ Cardinality(Times(rows)) = Len(input.rows)
                 /\ \A row \in rows : Valid(row, input.at)
                 /\ Legacy \/ \A row \in rows : row.time \notin Times(item.rows) \/ row \in item.rows
        fresh == IF valid THEN rows ELSE {}
        combined == {row \in item.rows : row.time \notin Times(fresh)} \cup fresh
        last == IF Legacy /\ combined # {} THEN Latest(combined) ELSE Max(item.last, Latest(combined))
    IN [checked |-> input.at, status |-> IF valid THEN input.kind ELSE "invalid",
        last |-> last, rows |-> Keep(combined, input.at)]

Blank == [checked |-> Missing, status |-> "pending", last |-> Missing, rows |-> {}]
StoreInit ==
    /\ lane = "store"
    /\ state = [now |-> Boundary, db |-> Blank, truth |-> {}, checked |-> Missing, status |-> "pending"]

Expected(tag) == CASE tag \in {"first", "replay"} -> {Measured}
                   [] tag = "second" -> {Zero}
                   [] tag = "reverse" -> {Measured, Zero}
                   [] tag = "unknown" -> {Unknown}
                   [] OTHER -> {}
Rejected == {"duplicate", "future", "early", "conflict", "corrupt"}
Write(tag) ==
    LET input == Sources[tag]
        old == state.checked > input.at
    IN /\ tag # "conflict" \/ Measured \in state.db.rows
       /\ state' = [state EXCEPT !.now = Max(@, input.at), !.db = Merge(@, input),
                      !.truth = IF old THEN @ ELSE @ \cup Expected(tag),
                      !.checked = Max(@, input.at),
                      !.status = IF old THEN @ ELSE IF tag \in Rejected THEN "invalid" ELSE input.kind]

ReadTicks == {Boundary + Stale - 1, Boundary + Stale, Boundary + Period + Stale,
              First + Day, First + Day + 1, Boundary + Day, Expired, Expired + Period}
StoreNext == /\ UNCHANGED lane
             /\ \/ \E tag \in DOMAIN Sources : Write(tag)
                \/ \E instant \in ReadTicks : instant > state.now /\ state' = [state EXCEPT !.now = instant]

View(item, now, read) ==
    IF read # "ok" THEN [status |-> read, rows |-> {}, stale |-> FALSE]
    ELSE [status |-> item.status, rows |-> Keep(item.rows, now),
          stale |-> item.last # Missing /\ now - item.last - Period >= Stale]

Watermark == state.db.last = Latest(state.truth)
StoreExact ==
    /\ state.db.checked = state.checked /\ state.db.status = state.status
    /\ state.db.rows = {row \in state.truth : row.time + Day >= state.checked}
    /\ Cardinality(Times(state.db.rows)) = Cardinality(state.db.rows)
    /\ \A row \in state.db.rows : Public(row) /\ row.time + Period + Grace <= state.db.checked
    /\ \A read \in {"ok", "unavailable", "invalid"} :
         LET view == View(state.db, state.now, read)
         IN /\ view.rows = (IF read = "ok" THEN {row \in state.truth : row.time + Day >= state.now} ELSE {})
            /\ view.status = (IF read = "ok" THEN state.status ELSE read)
            /\ view.stale = (read = "ok" /\ state.truth # {} /\
                            (\A row \in state.truth : row.time + Period + Stale <= state.now))

Init == CollectorInit \/ StoreInit
Next == IF lane = "collector" THEN CollectorNext ELSE StoreNext
Safety == IF lane = "collector" THEN PickupExact /\ WaitExact /\ GaugeExact /\ SealedOnly ELSE Watermark /\ StoreExact
BeforeSeal == state.now > Deadline \/ WaitExact
FirstWindowInit == CollectorInit /\ state.start = First
ForeignNext == UNCHANGED lane /\ Observe("foreign", Boundary - 1)
ReplayNext == UNCHANGED lane /\ \E tag \in {"second", "vacuum", "replay"} : Write(tag)
ConflictNext == UNCHANGED lane /\ \E tag \in {"first", "conflict"} : Write(tag)
BadRowNext == UNCHANGED lane /\ Write("corrupt")
=========================================================================
