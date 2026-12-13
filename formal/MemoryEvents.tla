----------------------------- MODULE MemoryEvents -----------------------------
EXTENDS Integers

CONSTANT Mutation
VARIABLES seen, ready, hard, child, safe, isolated, progress
vars == <<seen, ready, hard, child, safe, isolated, progress>>
Max(left, right) == IF left > right THEN left ELSE right
Cooldown == 30
Interval == 10
High == 40
Margin == 8
Events == {"same", "high", "max", "oom", "kill", "parent", "localOnly", "race", "rollback"}
Modes == {"good", "clock", "gap", "hot", "ioTail", "thin", "near", "full", "partial", "noLocal",
          "inconsistent", "noTree", "restart", "legacy", "damaged"}

Init == /\ seen = FALSE /\ ready = FALSE /\ hard = 0 /\ child = 0
        /\ safe = TRUE /\ isolated = TRUE /\ progress = TRUE

Sample(event, mode) ==
    LET elapsed == CASE mode = "clock" -> 0 [] mode = "gap" -> 2 * Interval [] OTHER -> Interval
        restore == mode \in {"restart", "legacy", "damaged"}
        fallback == mode \in {"legacy", "damaged"}
        remaining == Max(0, hard - elapsed)
        guarded == Max(0, child - elapsed)
        saved == IF fallback /\ Mutation # "forget" THEN Max(remaining, guarded) ELSE remaining
        raw == CASE mode = "full" -> High [] mode = "near" -> High - 4 [] OTHER -> High - 5
        free == IF mode = "thin" THEN Margin - 1 ELSE Margin
        tree == mode # "noTree"
        parent == event \in {"parent", "race"} \/ (event = "localOnly" /\ Mutation # "missParent")
        changed == parent \/ event \notin {"same", "localOnly"}
        complete == tree /\ mode \notin {"noLocal", "partial", "inconsistent"} /\ event # "race"
        headroom == raw < High - 4 /\ free >= Margin /\ mode \notin {"hot", "ioTail"}
        measured == complete /\ headroom
        adjacent == ready /\ measured /\ ~restore /\ elapsed = Interval
        limits == event \in {"high", "max"} \/ (Mutation = "ignoreOOM" /\ event \in {"oom", "kill"})
        exempt == limits /\ ~parent /\ (adjacent \/ Mutation = "skipProof") /\ Mutation # "stopAll"
        stop == IF raw >= High \/ (changed /\ ~exempt) THEN Cooldown
                ELSE IF exempt /\ Mutation = "shorten" THEN 0 ELSE saved
        restrict == IF exempt THEN Cooldown ELSE IF fallback THEN 0 ELSE guarded
        lost == seen /\ ~tree /\ Mutation # "allowGap"
        block == stop > 0 \/ lost \/ (restrict > 0 /\ ~adjacent)
        start == ~block /\ mode \notin {"hot", "ioTail"}
        extra == ~block /\ (restrict = 0 \/ Mutation = "stack")
        proven == event \in {"high", "max"} /\ mode = "good" /\ ready
        debt == IF fallback THEN Max(remaining, guarded) ELSE remaining
    IN /\ (~seen \/ ~tree => event = "same")
       /\ seen' = (seen \/ tree) /\ ready' = measured
       /\ hard' = stop /\ child' = restrict
       /\ safe' = (/\ stop >= debt /\ ((event # "same" /\ ~proven) \/ raw >= High => stop = Cooldown)
                   /\ (seen /\ ~tree => ~start))
       /\ isolated' = ((proven \/ guarded > 0) => ~extra /\ (start => adjacent))
       /\ progress' = (proven /\ remaining = 0 => start)

Next == \E event \in Events, mode \in Modes : Sample(event, mode)
Spec == Init /\ [][Next]_vars
HardStop == safe
NoStack == isolated
Opportunity == progress
================================================================================
