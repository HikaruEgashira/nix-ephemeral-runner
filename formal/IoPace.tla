----------------------------- MODULE IoPace -----------------------------
EXTENDS Integers

CONSTANT Mutation
VARIABLES seen, stable, debt, cooldown, safe, bounded, progress
vars == <<seen, stable, debt, cooldown, safe, bounded, progress>>
Min(left, right) == IF left < right THEN left ELSE right
Max(left, right) == IF left > right THEN left ELSE right
Low == 100
Hot == 500
Stop == 1000
Interval == 4
Cooldown == 30
Samples == {"tail", "refill", "hard", "rise", "stall", "backwards", "gap", "clock", "cpu", "memory",
            "thin", "event", "partial", "missing", "normal", "restartTail", "restartLost", "restartClear"}
Requests == {"shared", "aged", "youngOnly", "probe", "failed", "rescue"}

Init == /\ seen = FALSE /\ stable = -1 /\ debt = 0 /\ cooldown = 0
        /\ safe = TRUE /\ bounded = TRUE /\ progress = TRUE

Sample(input, request) ==
    LET restart == input \in {"restartTail", "restartLost", "restartClear"}
        elapsed == CASE input = "refill" -> 0 [] input = "clock" -> -1 [] input = "gap" -> 3 [] OTHER -> 1
        missing == input \in {"missing", "restartLost"}
        known == seen /\ ~(restart /\ Mutation = "forget")
        legacy == missing /\ ~known
        average == CASE missing \/ input = "partial" -> -1 [] input = "hard" -> Stop
                     [] input \in {"normal", "restartClear"} -> Hot - 1 [] input = "rise" -> Hot + 1 [] OTHER -> Hot
        delta == CASE input = "backwards" -> -1 [] input = "stall" -> Low * 100 + 1 [] OTHER -> Low * 100 * elapsed
        stableRate == 0 <= delta /\ delta <= elapsed * Low * 100
        continuous == /\ ~restart /\ stable >= 0 /\ 0 <= elapsed /\ elapsed <= Interval \div 2
                      /\ input # "rise" /\ (stableRate \/ Mutation = "ignoreRate")
        remaining == Max(0, debt - Max(0, elapsed))
        memoryWait == IF input = "event" THEN Cooldown ELSE Max(0, cooldown - Max(0, elapsed))
        cool == IF restart /\ Mutation = "dropEvent" THEN 0 ELSE memoryWait
        isolated == input \notin {"cpu", "memory", "thin"} /\ cool = 0
        recovery == isolated /\ Hot <= average /\ (average < Stop \/ Mutation = "over")
        streak == IF ~recovery THEN -1 ELSE IF continuous THEN Min(Interval, stable + elapsed) ELSE 0
        paced == streak = Interval /\ Mutation # "stopAll"
        available == remaining = 0 \/ (Mutation = "refill" /\ input = "refill")
        allow == available /\ cool = 0 /\ (legacy \/ (0 <= average /\ average < Hot) \/ (paced /\ request # "youngOnly"))
        start == allow /\ request # "probe"
        charge == paced /\ (start \/ (Mutation = "probe" /\ allow))
        pick == IF ~start THEN "none" ELSE IF request = "aged" /\ Mutation # "starve" THEN "head" ELSE "2c"
        ready == /\ input \in {"tail", "refill"} /\ stable + elapsed >= Interval
                 /\ memoryWait = 0 /\ remaining = 0 /\ request \notin {"probe", "youngOnly"}
    IN /\ seen' = (known \/ ~missing)
       /\ stable' = streak /\ cooldown' = cool
       /\ debt' = IF charge THEN Interval ELSE remaining
       /\ safe' = (start => \/ input \in {"normal", "restartClear"}
                            \/ (missing /\ ~seen)
                            \/ (input \in {"tail", "refill"} /\ stable + elapsed >= Interval /\ request # "youngOnly"))
       /\ bounded' = (/\ (start => remaining = 0 /\ memoryWait = 0)
                      /\ (request = "probe" => debt' = remaining)
                      /\ (start /\ average >= Hot => debt' = Interval))
       /\ progress' = (ready => pick = IF request = "aged" THEN "head" ELSE "2c")

Next == \E input \in Samples, request \in Requests : Sample(input, request)
Spec == Init /\ [][Next]_vars
NoOverload == safe
PaceBound == bounded
Opportunity == progress
=============================================================================
