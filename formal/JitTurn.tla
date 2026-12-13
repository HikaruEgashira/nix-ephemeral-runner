--------------------------- MODULE JitTurn ---------------------------
EXTENDS Naturals, FiniteSets

CONSTANTS Mode, Loads, Parallel, Limit, Refill, Retry
VARIABLES load, phase, elapsed, tried, flying, cooldown, repeated, late, reason
vars == <<load, phase, elapsed, tried, flying, cooldown, repeated, late, reason>>
Min(left, right) == IF left < right THEN left ELSE right
Jobs == IF load = "502" THEN 1..16 ELSE 1..20
First(pool, slots) == {key \in pool : Cardinality({other \in pool : other < key}) < slots}

Init ==
    /\ load \in Loads /\ phase = "select" /\ elapsed = 0
    /\ tried = {} /\ flying = {} /\ cooldown = [key \in Jobs |-> 0]
    /\ repeated = FALSE /\ late = FALSE /\ reason = "none"

Assigned == IF Mode \in {"legacy", "pop"} /\ load # "healthy" THEN flying ELSE tried
Ready == {key \in Jobs \ Assigned : cooldown[key] = 0}
Slots == CASE Mode = "legacy" -> Parallel - Cardinality(flying)
           [] elapsed >= Refill \/ (Mode = "batch" /\ flying # {}) -> 0
           [] OTHER -> Min(Parallel - Cardinality(flying), Limit - Cardinality(Assigned))
Select ==
    /\ phase = "select"
    /\ LET batch == First(Ready, Slots)
           active == flying \cup batch
       IN /\ flying' = active /\ tried' = tried \cup batch
          /\ repeated' = (batch \intersect tried # {})
          /\ late' = (batch # {} /\ elapsed >= Refill)
          /\ reason' = IF Ready = batch THEN "none"
                        ELSE IF Cardinality(active) = Parallel THEN "jit" ELSE "round"
          /\ phase' = IF active = {} THEN "receive" ELSE "wait"
    /\ UNCHANGED <<load, elapsed, cooldown>>

Complete ==
    /\ phase = "wait" /\ phase' = "select"
    /\ \E count \in (IF load = "healthy" THEN 1..Cardinality(flying) ELSE {Cardinality(flying)}),
          seconds \in (CASE load = "502" -> {6} [] load = "jump" -> {1} [] OTHER -> {0, 1, 6, 10}) :
         LET done == First(flying, count)
             wall == IF load = "jump" THEN Retry ELSE seconds
         IN /\ flying' = flying \ done
            /\ elapsed' = Min(Refill, elapsed + seconds)
            /\ cooldown' = [key \in Jobs |-> IF load # "healthy" /\ key \in done THEN Retry
                                             ELSE cooldown[key] - Min(cooldown[key], wall)]
    /\ UNCHANGED <<load, tried, repeated, late, reason>>

Next == Select \/ Complete \/ (phase = "receive" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Select) /\ WF_vars(Complete)

NoRepeat == ~repeated
Bounded == ~late /\ Cardinality(tried) <= Limit /\ Cardinality(flying) <= Parallel
Immediate == (phase # "select" /\ Ready # {} /\ elapsed < Refill /\ Cardinality(tried) < Limit)
             => Cardinality(flying) = Parallel
Accounting == phase # "select" =>
    /\ (phase = "receive") = (flying = {})
    /\ (reason = "none") = (Ready = {})
    /\ (reason = "jit") = (Ready # {} /\ Cardinality(flying) = Parallel)
    /\ (reason = "round") = (Ready # {} /\ Cardinality(flying) < Parallel
                              /\ (elapsed >= Refill \/ Cardinality(tried) = Limit))
Returns == <>(phase = "receive")
======================================================================
