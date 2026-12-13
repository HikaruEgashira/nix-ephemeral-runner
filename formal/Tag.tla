------------------------------ MODULE Tag ------------------------------
EXTENDS Demand
VARIABLE age
allVars == <<vars, age>>
TaggedInit == Init /\ age = 0
TaggedTick == /\ Tick
              /\ age' = IF pending' > 0 THEN age + 1 ELSE 0
TaggedSpec == TaggedInit /\ [][TaggedTick]_allVars /\ WF_allVars(TaggedTick)
PerJob == age <= Wait
========================================================================
