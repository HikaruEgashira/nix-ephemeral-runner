------------------------------ MODULE Demand ------------------------------
EXTENDS Naturals, Sequences

CONSTANTS Slots, Batch, Receive, Startup, Service, Base, Burst, Period, Repeat, Wait
VARIABLES phase, inbox, pending, boot, running, cleanup, recent
vars == <<phase, inbox, pending, boot, running, cleanup, recent>>

Min(left, right) == IF left < right THEN left ELSE right
Zeros(size) == [index \in 1..size |-> 0]
Shift(pipe, count) == Append(Tail(pipe), count)
RECURSIVE Sum(_)
Sum(pipe) == IF pipe = <<>> THEN 0 ELSE Head(pipe) + Sum(Tail(pipe))

Init == /\ phase = 0 /\ inbox = 0 /\ pending = 0 /\ cleanup = 0
        /\ boot = Zeros(Startup) /\ running = Zeros(Service)
        /\ recent = Zeros(Wait + Service + 1)

Arrivals == IF phase = Period THEN {0}
            ELSE IF phase = 0 THEN Base..(Base + Burst) ELSE {Base}
Accepted == Min(Receive, inbox)
Eligible == pending - Sum(boot)
Occupied == Sum(boot) + Sum(running) + cleanup
Launch == Min(Batch, Min(Eligible + Accepted, Slots - Occupied + cleanup))
Waiting == inbox + pending
Unfinished == Waiting + Sum(running)
Unreleased == Unfinished + cleanup

Tick == /\ phase' = IF phase + 1 < Period THEN phase + 1 ELSE IF Repeat THEN 0 ELSE Period
        /\ \E offered \in Arrivals :
              /\ recent' = Shift(recent, offered)
              /\ inbox' = inbox - Accepted + offered
        /\ pending' = pending + Accepted - Head(boot)
        /\ boot' = Shift(boot, Launch)
        /\ running' = Shift(running, Head(boot))
        /\ cleanup' = Head(running)

Spec == Init /\ [][Tick]_vars /\ WF_vars(Tick)

Safety == /\ phase \in 0..Period /\ inbox \in Nat /\ pending \in Nat
          /\ boot \in [1..Startup -> 0..Batch]
          /\ running \in [1..Service -> 0..Slots] /\ cleanup \in 0..Slots
          /\ Eligible >= 0 /\ Occupied <= Slots
          /\ Accepted \in 0..Receive /\ Launch \in 0..Batch

Balance == LET offered == recent'[Len(recent)] IN
           /\ offered \in Arrivals
           /\ Waiting' + Head(boot) = Waiting + offered
           /\ Unfinished' + Head(running) = Unfinished + offered
           /\ Unreleased' + cleanup = Unreleased + offered
           /\ Occupied' + cleanup = Occupied + Launch
Conservation == [][Balance]_vars

Last(count) == Sum(SubSeq(recent, Len(recent) - count + 1, Len(recent)))
WaitBound == Waiting <= Last(Wait)
EndToEnd == /\ Unfinished <= Last(Wait + Service)
            /\ Unreleased <= Last(Wait + Service + 1)
Recovered == phase = 0 => (inbox <= Base /\ Eligible = 0)
KeepsReleasing == []<>(cleanup > 0)
Saturated == phase = Period - 1 => (Occupied = Slots /\ Eligible > 0)
Drains == <>[](phase = Period /\ Unreleased = 0 /\ Occupied = 0)
=============================================================================
