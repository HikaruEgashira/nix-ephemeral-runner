----------------------------- MODULE Adaptive -----------------------------
EXTENDS Integers, FiniteSets

CONSTANT Mutation
VARIABLES lane, state
vars == <<lane, state>>
Min(left, right) == IF left <= right THEN left ELSE right
Max(left, right) == IF left >= right THEN left ELSE right
Floor == 12
High == 40
Budget == 44
ActiveCache == 16
Wait == 2
Rescue == 8
Parallel == 4
Period == 300
Base == 32
Step == 8
Quiet == 10
Cooldown == 30
Gap == 30
Scale == 8
Batch == 10
Reserve(cap) == Scale - ((cap - Base) \div Step)

HeadInit ==
    /\ lane = "head"
    /\ state = [age |-> 0, usage |-> -1, busy |-> FALSE, decision |-> "new", guarded |-> TRUE]
HeadStep ==
    IF state.decision = "agent" THEN UNCHANGED state ELSE
    LET future == IF state.usage < 0 THEN 6 * Scale ELSE Max(Scale \div 2, 2 * Scale - state.usage)
        charge == IF Mutation = "fixed" THEN 6 * Scale ELSE future
        pending == IF state.busy THEN Scale ELSE 0
        growth == IF Mutation = "zero" /\ state.usage < 0 THEN 0 ELSE 30 * Scale + charge + pending
        fits(cost) == /\ (50 - cost) * Scale - growth >= Floor * Scale
                      /\ (2 + cost) * Scale + growth <= High * Scale
        bypass == Mutation # "break" /\ (state.age < 2 \/ Mutation = "refill")
        pick == IF fits(6) THEN "agent" ELSE IF bypass /\ fits(1) THEN "2c" ELSE "drain"
        required == 30 * Scale + future + pending + (IF pick = "agent" THEN 6 ELSE 1) * Scale
    IN \E reading \in (IF state.usage < 0 THEN {4, 8} ELSE {state.usage}) :
         state' = [age |-> IF pick = "agent" THEN state.age ELSE Min(4, state.age + 1),
                   usage |-> reading, busy |-> pick = "2c", decision |-> pick,
                   guarded |-> (pick = "drain" \/ (50 * Scale - required >= Floor * Scale /\ 2 * Scale + required <= High * Scale))]
Backfill == lane = "head" => (state.age = 1 /\ state.decision # "agent" => state.busy)
MissingGuard == lane = "head" => state.guarded
Drain == lane = "head" => state.age <= 3
HeadProgress == (lane = "head") ~> (lane = "head" /\ state.decision = "agent")

GrowthInit ==
    /\ lane = "growth"
    /\ \E age \in {19, 20, 179, 180}, used \in {-1, 0, 4, 8, 12, 48},
          before \in {-1, 4, 8}, elapsed \in {1, 10, 31} :
        LET limit == 6 * Scale
            remaining == limit - used
            observed == used > 0 /\ before > 0 /\ elapsed <= Cooldown
            ramp == Scale \div 2 + (Max(0, used - before) * Quiet) \div elapsed
            base == Max(Scale \div 2, 2 * Scale - used)
            estimate == IF Mutation = "flat" THEN base ELSE Max(ramp, base)
            charge == IF age >= 180 THEN 0 ELSE IF used <= 0 THEN limit
                      ELSE IF age < 20 \/ ~observed THEN remaining ELSE Min(remaining, estimate)
        IN state = [safe |-> /\ charge \in 0..limit
                              /\ (age >= 180 => charge = 0)
                              /\ (age < 180 /\ used <= 0 => charge = limit)
                              /\ (age < 180 /\ used > 0 => charge <= remaining)
                              /\ (age < 180 /\ used > 0 /\ (~observed \/ age < 20) => charge = remaining)
                              /\ (age \in 20..179 /\ observed => charge >= Min(remaining, Max(base, ramp)))]
GrowthGuard == lane = "growth" => state.safe

ExclusiveInit ==
    /\ lane = "exclusive"
    /\ \E age \in {10, 179, 180}, used \in {-1, 0, 4, 8, 9, 33}, flight, complete \in BOOLEAN :
        LET limit == 32
            raw == 8
            credit == IF complete /\ (~flight \/ Mutation = "unarmed") /\ used \in 0..Min(raw, limit)
                          /\ Mutation # "double" THEN used ELSE 0
            charge == IF flight \/ age < 180 THEN limit - credit ELSE 0
            admit == 50 - charge - 1 >= Floor /\ raw + charge + 1 <= High
        IN state = [age |-> age, used |-> used, flight |-> flight, complete |-> complete,
                    charge |-> charge, admit |-> admit]
ExclusiveGuard == lane = "exclusive" =>
    /\ (state.flight => state.charge = 32)
    /\ (~state.flight /\ state.age >= 180 => state.charge = 0)
    /\ (state.age < 180 => state.charge >= 32 - (IF state.complete /\ state.used \in 0..8 THEN state.used ELSE 0))
ExclusiveProgress == lane = "exclusive" =>
    (~state.flight /\ state.age < 180 /\ state.complete /\ state.used \in {4, 8} =>
     state.admit /\ state.charge = 32 - state.used)

CreditInit ==
    /\ lane = "credit"
    /\ \E raw \in {1, 6, 8, 36}, agent \in {1, 6} :
        state = [raw |-> raw, agent |-> agent, left |-> raw, count |-> 0, warm |-> 0, total |-> 0]
CreditStep ==
    IF state.count = 7 THEN UNCHANGED state ELSE
    LET limit == IF state.count < 6 THEN 6 ELSE 8
        used == IF state.count < 6 THEN state.agent ELSE 8
        credit == IF used <= state.left \/ (Mutation = "skew" /\ state.count < 6) THEN used ELSE 0
    IN state' = [state EXCEPT !.left = @ - credit, !.count = @ + 1,
                  !.warm = @ + limit - credit, !.total = @ + limit]
SliceCredit == lane = "credit" =>
    /\ state.warm + state.raw >= state.total
    /\ (state.count = 6 /\ state.raw = 1 /\ state.agent = 6 => state.warm + state.raw + 32 > High)

PrefetchInit ==
    /\ lane = "prefetch"
    /\ \E available \in {0, 9, 10, 12, 20, 21} :
        state = [phase |-> "receive", available |-> available, calls |-> 0, batch |-> 0,
                 saved |-> 0, acked |-> 0, returned |-> 0]
PrefetchStep ==
    CASE state.phase = "receive" ->
        \/ state' = [state EXCEPT !.phase = "save", !.calls = @ + 1,
                      !.batch = Min(Batch, state.available - state.saved)]
        \/ state' = [state EXCEPT !.phase = "timeout", !.calls = @ + 1,
                      !.returned = IF Mutation = "lost" THEN 0 ELSE state.saved]
      [] state.phase = "save" ->
        \/ state' = [state EXCEPT !.phase = "ack", !.saved = @ + state.batch]
        \/ state' = [state EXCEPT !.phase = "abort"]
      [] state.phase = "ack" ->
        LET more == state.batch = Batch /\ Mutation # "single" /\ (state.calls < 2 \/ Mutation = "greedy")
        IN state' = [state EXCEPT !.phase = IF more THEN "receive" ELSE "done",
                      !.acked = @ + state.batch, !.returned = state.saved]
      [] OTHER -> UNCHANGED state
PrefetchBound == lane = "prefetch" => state.calls <= 2 /\ state.acked <= state.saved
PrefetchProgress == lane = "prefetch" =>
    /\ (state.phase = "done" => state.returned = Min(2 * Batch, state.available))
    /\ (state.phase = "timeout" => state.returned = state.saved)

Signals == {"low", "neutral", "cpuSome", "memFull", "ioFull", "missing", "gap", "event",
            "high", "warm", "watch", "thin", "floor"}
PoolInit ==
    /\ lane = "pool"
    /\ state = [limit |-> Base, live |-> Base, stable |-> FALSE, cooldown |-> 0, safe |-> TRUE, reached |-> TRUE]
PoolStep(signal, finished) ==
    LET host == CASE signal = "thin" -> 19 [] signal = "floor" -> 12 [] OTHER -> 50
        current == CASE signal = "high" -> High [] signal = "warm" -> High - 4
                     [] signal = "watch" -> High - 11 [] OTHER -> High - 12
        cooldown == IF signal \in {"event", "high"} THEN Cooldown ELSE Max(0, state.cooldown - Quiet)
        pressure == cooldown > 0 \/ signal \in {"cpuSome", "memFull", "ioFull"}
        reset == cooldown > 0 \/ signal \in {"memFull", "ioFull", "gap", "missing"} \/ host - Floor < Step
        survivors == state.live - finished
        quiet == signal = "low" /\ cooldown = 0 /\ survivors >= state.limit - 4
        cap == CASE reset -> Base
                 [] ~reset /\ (pressure \/ current >= High - 4) -> Max(Base, state.limit - Step)
                 [] ~reset /\ ~pressure /\ current < High - 4 /\ survivors < Base - 4 -> Base
                 [] quiet /\ state.stable -> Min(Base + 2 * Step, state.limit + Step)
                 [] OTHER -> state.limit
        reserve == IF Mutation = "heavy" THEN Scale ELSE Reserve(cap)
        start == /\ survivors < cap /\ ~pressure
                 /\ (survivors + 1) * reserve <= Scale * Budget
                 /\ host * Scale - reserve >= Scale * Floor /\ current * Scale + reserve <= Scale * High
        nextLive == IF Mutation = "evict" THEN Min(cap, survivors + (IF start THEN 1 ELSE 0))
                    ELSE survivors + (IF start THEN 1 ELSE 0)
        ideal == signal = "low" /\ cooldown = 0 /\ survivors < cap
    IN state' = [limit |-> cap, live |-> nextLive, stable |-> quiet /\ ~state.stable, cooldown |-> cooldown,
                 safe |-> /\ nextLive >= survivors /\ nextLive <= 48
                          /\ cap \in {32, 40, 48} /\ (reset => cap = Base)
                          /\ (cap > state.limit => quiet /\ state.stable /\ cap = state.limit + Step)
                          /\ (quiet /\ state.stable /\ state.limit < 48 => cap > state.limit)
                          /\ (pressure /\ state.limit > Base => cap < state.limit)
                          /\ (pressure \/ survivors >= cap => nextLive = survivors)
                          /\ (nextLive > survivors => /\ host * Scale >= Scale * Floor + reserve
                                                      /\ current * Scale + reserve <= Scale * High
                                                      /\ nextLive * reserve <= Scale * Budget),
                 reached |-> (ideal => nextLive = survivors + 1)]
NoEviction == lane = "pool" => state.safe
LightCapacity == lane = "pool" => state.reached
BelowTarget == lane = "pool" => state.live < 48

CacheInit ==
    /\ lane = "cache"
    /\ \E raw \in {8, 16, 40}, inactive \in {0, 8, 32}, dirty \in 0..1, idle, quiet, known \in BOOLEAN :
         /\ inactive <= raw
         /\ LET credit == IF known /\ idle /\ quiet THEN Max(0, inactive - dirty) ELSE 0
                measured == CASE Mutation = "stuck" -> raw [] Mutation = "dirty" -> raw - inactive
                              [] OTHER -> raw - credit
                allowed == measured + 32 <= High
            IN state = [safe |-> (allowed => raw - credit + 32 <= High),
                        progress |-> (raw - credit + 32 <= High => allowed)]
CacheSafety == lane = "cache" => state.safe
CacheProgress == lane = "cache" => state.progress

ActiveInit ==
    /\ lane = "active"
    /\ \E raw \in {12, 16, 24, 25, 39, 40}, clean \in {8, 12, 16, 24, 25}, live \in {1, 2, 4}, host \in {43, 44, 50},
          mode \in {"aged", "young", "missing", "flight", "changed", "pressure", "gap", "shared", "saturated"} :
        /\ clean <= raw
        /\ LET cost == IF mode \in {"shared", "saturated"} THEN 1 ELSE 32
               warm == CASE mode = "shared" -> 1 [] mode = "saturated" -> Parallel
                         [] live = 4 -> 8 - live [] OTHER -> 0
               eligible == raw < High /\ (mode = "aged" \/ (cost = 1 /\ warm < Parallel))
               bound == IF eligible THEN Min(ActiveCache, Max(0, clean - live)) ELSE 0
               credit == CASE Mutation = "flood" /\ mode = "saturated" -> Max(0, clean - live)
                           [] ~eligible \/ Mutation = "idleOnly" \/ (Mutation = "warmOnly" /\ cost = 1) -> 0
                           [] Mutation = "overlap" /\ live = 4 -> Min(clean, raw - live)
                           [] Mutation = "uncapped" -> Max(0, clean - live)
                           [] OTHER -> bound
               admit == raw < High /\ host - warm - cost >= Floor /\ raw - credit + warm + cost <= High
           IN state = [raw |-> raw, clean |-> clean, live |-> live, mode |-> mode, host |-> host,
                       credit |-> credit, bound |-> bound, warm |-> warm, cost |-> cost, admit |-> admit]
ActiveSafety == lane = "active" =>
    /\ state.credit + state.live <= state.raw
    /\ (state.admit => /\ state.credit <= state.bound
                       /\ state.host - state.warm - state.cost >= Floor
                       /\ state.raw - state.bound + state.warm + state.cost <= High)
ActiveProgress == lane = "active" =>
    /\ (state.raw = 16 /\ state.clean = 12 /\ state.live = 1 /\ state.mode = "aged" /\ state.host = 50 => state.admit)
    /\ (state.raw = 39 /\ state.clean = 12 /\ state.live = 2 /\ state.mode = "shared" => state.admit)

BuildInit ==
    /\ lane = "build"
    /\ \E duration \in {1, 8, 9}, agent \in BOOLEAN :
        state = [tick |-> Wait, clock |-> IF agent THEN 0 ELSE Wait, agent |-> agent, duration |-> duration, relief |-> 0, spent |-> 0,
                 backfill |-> TRUE, rescued |-> TRUE, launched |-> FALSE]
BuildStep ==
    IF state.launched THEN UNCHANGED state ELSE
    \E arrivals \in 1..Parallel :
        LET occupied == state.tick < 12 \/ state.relief > 0
            host == IF state.agent THEN (IF occupied THEN 17 ELSE 18) ELSE (IF occupied THEN 40 ELSE 44)
            raw == IF occupied THEN 10 ELSE 8
            cost == IF state.agent THEN 6 ELSE 32
            start == host - cost >= Floor /\ raw + cost <= High
            early == state.tick < 2 * Wait /\ ~start
            budget == IF Mutation = "refillBatch" THEN Parallel ELSE Parallel - state.spent
            added == IF early /\ Mutation # "blockBuild" THEN Min(arrivals, budget) ELSE 0
            due == ~start /\ state.clock >= Rescue
            yield == due /\ Mutation # "noRescue" /\ ~(state.agent /\ Mutation = "noAgent")
                     /\ (state.relief = 0 \/ Mutation = "chain")
        IN state' = [state EXCEPT !.tick = Min(22, @ + 1), !.clock = IF yield THEN 1 ELSE Min(Rescue, @ + 1),
                      !.relief = IF yield THEN state.duration - 1 ELSE Max(0, @ - 1),
                      !.spent = @ + added, !.launched = start,
                      !.backfill = (~early \/ added = Min(arrivals, Parallel - state.spent)),
                      !.rescued = (due /\ state.relief = 0 => yield)]
BuildBackfill == lane = "build" => state.backfill /\ state.spent <= Parallel
BuildRescue == lane = "build" => state.rescued
BuildDrain == lane = "build" => state.tick <= (IF state.agent THEN 20 ELSE 18)
BuildProgress == (lane = "build") ~> (lane = "build" /\ state.launched)

Jobs == 1..5
JitInit ==
    /\ lane = "jit"
    /\ state = [flying |-> {}, live |-> {}, failed |-> {}, held |-> {}, disk |-> {}, phase |-> "fill"]
Ready == Jobs \ (state.flying \cup state.live \cup state.failed)
Fill ==
    /\ state.phase = "fill"
    /\ IF Ready = {} \/ Cardinality(state.flying) = Parallel \/ (Mutation = "batch"
              /\ state.flying # {} /\ state.live \cup state.failed # {})
       THEN state' = [state EXCEPT !.phase = "wait"]
       ELSE LET job == CHOOSE candidate \in Ready : \A other \in Ready : candidate <= other
            IN state' = [state EXCEPT !.held = @ \cup {job}, !.disk = @ \cup {job}, !.flying = @ \cup {job}]
Finish(done, success) ==
    /\ state.phase = "wait" /\ done # {} /\ done \subseteq state.flying
    /\ state' = [state EXCEPT !.flying = @ \ done, !.phase = "fill",
                  !.live = IF success THEN @ \cup done ELSE @,
                  !.failed = IF success THEN @ ELSE @ \cup done,
                  !.disk = IF success THEN @ ELSE @ \ done,
                  !.held = IF success THEN @ ELSE IF Mutation = "failure" THEN {} ELSE @ \ done]
Restart ==
    /\ state.phase # "recover"
    /\ \E confirmed \in SUBSET state.flying :
        LET kept == state.live \cup confirmed
        IN state' = [state EXCEPT !.phase = "recover", !.held = IF Mutation = "forget" THEN state.live ELSE kept,
                      !.live = kept, !.flying = {}, !.disk = kept]
JitStep == Fill \/ (\E slow \in state.flying : Finish(state.flying \ {slow}, TRUE))
           \/ (\E job \in state.flying, success \in BOOLEAN : Finish({job}, success)) \/ Restart
           \/ (state.phase = "recover" /\ state' = [state EXCEPT !.phase = "fill"])
Leases == lane = "jit" =>
    /\ state.held = state.flying \cup state.live /\ state.disk = state.held
    /\ state.failed \intersect state.held = {} /\ Cardinality(state.flying) <= Parallel
WorkConserving == lane = "jit" => (state.phase = "wait" /\ Ready # {} => Cardinality(state.flying) = Parallel)

Reasons == {"cpu", "memory"}
WindowInit ==
    /\ lane = "window"
    /\ state = [last |-> 0, observed |-> 0, blocked |-> [reason \in Reasons |-> 0],
                 sealed |-> FALSE, stored |-> {}, seen |-> {}]
Sample(now, reasons, valid) ==
    /\ ~state.sealed /\ now > state.last
    /\ LET elapsed == IF valid /\ now - state.last <= Gap THEN Min(Period, now) - state.last ELSE 0
           weight == IF Mutation = "multiply" THEN 2 ELSE 1
       IN state' = [state EXCEPT !.last = now, !.sealed = now >= Period,
                     !.observed = @ + elapsed,
                     !.blocked = [reason \in Reasons |-> state.blocked[reason] +
                         (IF reason \in reasons THEN elapsed * weight ELSE 0)]]
Replay(fields) ==
    /\ state.sealed
    /\ state' = [state EXCEPT !.seen = @ \cup fields, !.stored = IF Mutation = "erase" THEN fields ELSE @ \cup fields]
WindowStep == (\E now \in {1, 150, 299, 300, 301}, reasons \in SUBSET Reasons, valid \in BOOLEAN : Sample(now, reasons, valid))
              \/ (\E fields \in SUBSET {<<"observed", state.observed>>, <<"cpu", state.blocked["cpu"]>>} : Replay(fields))
Coverage == lane = "window" => /\ state.observed \in 0..Period
                                /\ \A reason \in Reasons : state.blocked[reason] \in 0..state.observed
Preserve == lane = "window" => state.seen = state.stored

Init == HeadInit \/ PoolInit \/ JitInit \/ WindowInit \/ CacheInit \/ GrowthInit \/ ExclusiveInit \/ CreditInit \/ PrefetchInit
        \/ ActiveInit \/ BuildInit
Next == /\ UNCHANGED lane
        /\ CASE lane = "head" -> HeadStep
             [] lane = "pool" -> \E signal \in Signals, finished \in 0..Min(1, state.live) : PoolStep(signal, finished)
             [] lane \in {"cache", "growth", "exclusive", "active"} -> UNCHANGED state
             [] lane = "build" -> BuildStep
             [] lane = "credit" -> CreditStep
             [] lane = "prefetch" -> PrefetchStep
             [] lane = "jit" -> JitStep
             [] lane = "window" -> WindowStep
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
=============================================================================
