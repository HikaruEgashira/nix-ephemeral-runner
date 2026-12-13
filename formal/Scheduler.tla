----------------------------- MODULE Scheduler -----------------------------
EXTENDS Naturals

CONSTANTS Scenarios, Legacy, Batch, Wait, Drain
VARIABLES scenario, age, turn, occupied, cooldown, blocked, heads, granted, attempts, stage
vars == <<scenario, age, turn, occupied, cooldown, blocked, heads, granted, attempts, stage>>
Min(left, right) == IF left < right THEN left ELSE right
Builds == {"batch", "repo", "miss", "gui", "heal", "agent"}
Refill == {"repo", "miss", "gui", "heal", "agent"}
Init ==
    /\ scenario \in Scenarios /\ age = 0 /\ turn = "priority"
    /\ occupied \in 0..3 /\ cooldown = FALSE /\ blocked = 0
    /\ heads \in {1, 3, 10, 30} /\ granted = FALSE /\ attempts = 0 /\ stage = "select"

Aged == age >= Wait /\ ~(Legacy /\ scenario \in Builds)
Protected == scenario \in Refill /\ Aged /\ occupied > 0
Relief == blocked = Drain \/ (~Legacy /\ occupied = 0 /\ scenario = "heads")
First == Aged \/ (scenario = "shared" /\ turn = "other" /\ ~Legacy)
Competitors(offers) == IF scenario = "failure" /\ cooldown THEN 0 ELSE offers
Free(offers) ==
    CASE scenario = "heads" -> Relief /\ (~Legacy \/ heads = 1)
      [] scenario = "shared" -> First \/ offers = 0
      [] scenario \in Refill -> occupied = 0 /\ (First \/ offers = 0)
      [] OTHER -> First \/ Competitors(offers) < Batch
Prior(offers) == IF First \/ Protected \/ scenario = "heads" THEN 0
                 ELSE Min(Competitors(offers), IF scenario = "shared" THEN 1 ELSE Batch)
Select(offers, lifetime) ==
    /\ stage = "select"
    /\ LET win == Free(offers)
           refill == scenario \in Refill /\ offers > 0 /\ ~Protected /\ ~win
       IN /\ granted' = win
          /\ attempts' = Prior(offers) + (IF win THEN 1 ELSE 0)
          /\ age' = IF win THEN 0 ELSE Min(Drain + 2, age + 1)
          /\ cooldown' = (scenario = "failure" /\ ~Legacy /\ Prior(offers) > 0)
          /\ occupied' = IF refill THEN lifetime ELSE IF occupied = 0 \/ scenario = "heads" THEN occupied ELSE occupied - 1
          /\ turn' = IF win THEN "priority" ELSE IF offers > 0 THEN "other" ELSE turn
          /\ blocked' = IF scenario # "heads" \/ win \/ (Relief /\ Legacy) THEN 0 ELSE Min(Drain, blocked + 1)
          /\ heads' = IF scenario = "heads" /\ Relief /\ Legacy /\ heads > 1 THEN heads - 1 ELSE heads
    /\ stage' = "pickup" /\ UNCHANGED scenario
PickupAndRelease ==
    /\ stage = "pickup" /\ stage' = "select"
    /\ turn' = IF Legacy THEN "priority" ELSE turn
    /\ UNCHANGED <<scenario, age, occupied, cooldown, blocked, heads, granted, attempts>>
Round == (\E offers \in 0..Batch, lifetime \in 1..3 : Select(offers, lifetime)) \/ PickupAndRelease
Spec == Init /\ [][Round]_vars /\ WF_vars(Round)

BatchLimit == attempts <= Batch
WaitBound == age <= Drain + 1
SharedTurn == (scenario = "shared" /\ stage = "select") => age <= 1
RetryTurn == scenario = "failure" => age <= 1
BuildTurn == scenario \in Builds => age <= Wait + 3
GlobalRescue == scenario = "heads" => age <= Drain
Opportunities == []<>(granted /\ stage = "pickup")
=============================================================================
