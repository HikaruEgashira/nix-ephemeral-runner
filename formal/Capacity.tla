---------------------------- MODULE Capacity ----------------------------
EXTENDS Integers, FiniteSets, Sequences

CONSTANTS CPUs, Budget, Floor, SharedMax, AgentMax, GuiMax, HealMax, Batch,
          SharedWarm, Warm, SharePercent, Legacy
\* HealMax: vCPUs a branch group (heal) may hold, over all sizes, while a job outside it waits.
VARIABLES pool, request, expected, live, launched
vars == <<pool, request, expected, live, launched>>

Job(kind, cores, priority, heal) ==
  [kind |-> kind, cores |-> cores, priority |-> priority, heal |-> heal]
Shared == Job("shared", 2, FALSE, FALSE)
Agent == Job("agent", 4, TRUE, FALSE)
Gui == Job("gui", 4, TRUE, FALSE)
Heal == Job("shared", 2, TRUE, TRUE)
HealAgent == Job("agent", 4, TRUE, TRUE)
HealBuild == Job("cli", 4, FALSE, TRUE)
HealBig == Job("cli", 16, TRUE, TRUE)
Build == Job("cli", 4, TRUE, FALSE)
Big == Job("cli", 16, FALSE, FALSE)
Exclusive(job) == job.kind \in {"cli", "gui"}
Cpu(job) == IF Exclusive(job) THEN job.cores ELSE 0
Reserve(job) == CASE job.kind = "shared" -> 1 [] job.kind = "agent" -> 2 [] OTHER -> job.cores
Charge(job) == CASE job.kind = "shared" -> 1 [] job.kind = "agent" -> 6 [] OTHER -> job.cores * 2
Window(job) == IF job.kind = "shared" THEN SharedWarm ELSE Warm
Fresh(job, age) == IF age < Window(job) THEN Charge(job) ELSE 0

Admit(state, job) ==
    /\ state.batch < Batch /\ state.psi < 100 /\ state.measured
    /\ state.used + Cpu(job) <= CPUs
    /\ state.reserved + Reserve(job) + state.hold <= Budget
    /\ state.available - state.warm - Charge(job) - (IF Legacy THEN 0 ELSE state.guard) >= Floor
    /\ job.kind = "shared" => state.shared < SharedMax /\ CPUs >= 2
    /\ job.kind = "agent" => state.agent < AgentMax
    /\ job.kind = "gui" => state.gui < GuiMax
    /\ job.heal /\ state.outside /\ state.heal > 0 => state.heal + job.cores <= HealMax
    /\ Exclusive(job) /\ state.other /\ ~job.priority =>
           100 * (state.owned + Cpu(job)) <= CPUs * SharePercent

Empty == [used |-> 0, reserved |-> 0, available |-> 54, measured |-> TRUE,
          warm |-> 0, psi |-> 0, shared |-> 0, agent |-> 0, gui |-> 0, heal |-> 0,
          batch |-> 0, owned |-> 0, other |-> TRUE, outside |-> TRUE, hold |-> 0, guard |-> 0]
Edge(job, field, value, ok) == <<[Empty EXCEPT ![field] = value], job, ok>>
Boundaries ==
    {Edge(Shared, "shared", 31, TRUE), Edge(Shared, "shared", 32, FALSE),
     Edge(Shared, "used", 32, TRUE), Edge(Agent, "used", 32, TRUE),
     Edge(Build, "used", 28, TRUE), Edge(Build, "used", 29, FALSE),
     Edge(Shared, "reserved", 43, TRUE), Edge(Shared, "reserved", 44, FALSE),
     Edge(Shared, "measured", FALSE, FALSE), Edge(Shared, "psi", 99, TRUE), Edge(Shared, "psi", 100, FALSE),
     Edge(Agent, "agent", 19, TRUE), Edge(Agent, "agent", 20, FALSE),
     Edge(Heal, "heal", HealMax - 2, TRUE), Edge(Heal, "heal", HealMax - 1, FALSE),
     Edge(HealAgent, "heal", HealMax - 4, TRUE), Edge(HealAgent, "heal", HealMax - 3, FALSE),
     Edge(HealBuild, "heal", HealMax - 4, TRUE), Edge(HealBuild, "heal", HealMax - 3, FALSE),
     Edge(HealBig, "heal", 0, TRUE), Edge(HealBig, "heal", 2, FALSE),
     Edge(Shared, "heal", HealMax, TRUE), Edge(Agent, "heal", HealMax, TRUE),
     <<[Empty EXCEPT !.heal = HealMax, !.outside = FALSE], Heal, TRUE>>,
     <<[Empty EXCEPT !.heal = HealMax, !.outside = FALSE], HealAgent, TRUE>>,
     Edge(Gui, "gui", 0, TRUE), Edge(Gui, "gui", 1, FALSE),
     Edge(Big, "owned", 0, TRUE), Edge(Big, "owned", 4, FALSE), Edge(Build, "owned", 16, TRUE),
     <<[Empty EXCEPT !.owned = 4, !.other = FALSE], Big, TRUE>>,
     Edge(Build, "batch", 3, TRUE), Edge(Build, "batch", 4, FALSE),
     Edge(Big, "available", 44, TRUE), Edge(Big, "available", 43, FALSE),
     Edge(Agent, "available", 18, TRUE), Edge(Agent, "available", 17, FALSE)}
    \cup {<<[Empty EXCEPT !.hold = 8, !.guard = 16, !.reserved = used, !.available = free],
             Shared, used < 36 /\ free >= 29>> : used \in 35..36, free \in 27..30}
    \cup {<<[Empty EXCEPT !.warm = Fresh(Shared, age), !.available = 13], Shared, age >= 20>> : age \in 19..21}
    \cup {<<[Empty EXCEPT !.warm = Fresh(Build, age), !.available = 13], Shared, age >= 180>> : age \in 179..181}
BoundaryInit ==
    /\ \E edge \in Boundaries : pool = edge[1] /\ request = edge[2] /\ expected = edge[3]
    /\ live = <<>> /\ launched = 0
BoundaryNext == UNCHANGED vars
AdmissionExact == Admit(pool, request) = expected

RECURSIVE Total(_, _)
Total(entries, field) == IF entries = <<>> THEN 0 ELSE Head(entries)[field] + Total(Tail(entries), field)
Count(kind) == Cardinality({index \in DOMAIN live : live[index].job.kind = kind})
Used == UNION {live[index].cpus : index \in DOMAIN live}
State == [Empty EXCEPT !.used = Cardinality(Used), !.reserved = Total(live, "reserve"),
          !.available = 28, !.warm = Total(live, "warm"), !.batch = launched,
          !.agent = Count("agent"), !.gui = Count("gui"), !.shared = Count("shared"),
          !.heal = Total(live, "heal"),
          !.owned = Total(live, "owned")]
SmallInit == /\ pool = Empty /\ request = Shared /\ expected = TRUE /\ live = <<>> /\ launched = 0
Grant ==
    /\ Len(live) < 3
    /\ \E job \in {Shared, Agent, Gui, Heal, HealAgent, Build, Job("cli", 4, FALSE, FALSE)}, outside \in BOOLEAN :
        /\ Admit([State EXCEPT !.outside = outside], job)
        /\ LET group == IF ~Exclusive(job) THEN {} ELSE IF 1 \in Used THEN 5..8 ELSE 1..4
               entry == [job |-> job, cpus |-> group, reserve |-> Reserve(job), warm |-> Charge(job),
                         owned |-> IF job.priority THEN 0 ELSE Cpu(job),
                         heal |-> IF job.heal THEN job.cores ELSE 0, outside |-> outside]
           IN live' = Append(live, entry)
    /\ launched' = launched + 1
Release ==
    /\ \E index \in DOMAIN live : live' = SubSeq(live, 1, index - 1) \o SubSeq(live, index + 1, Len(live))
    /\ UNCHANGED launched
Expire == /\ \E index \in DOMAIN live : live' = [live EXCEPT ![index].warm = 0]
          /\ UNCHANGED launched
SmallNext == /\ Grant \/ Release \/ Expire \/ (launched' = 0 /\ UNCHANGED live)
             /\ UNCHANGED <<pool, request, expected>>
WithinLimits ==
    /\ State.used <= CPUs /\ State.reserved <= Budget /\ State.available - State.warm >= Floor
    /\ State.agent <= AgentMax /\ State.shared <= SharedMax /\ State.gui <= GuiMax
    \* A group job granted while others waited found the group (what is left of it) within its share, or empty.
    /\ \A index \in DOMAIN live : live[index].job.heal /\ live[index].outside =>
           LET before == Total(SubSeq(live, 1, index - 1), "heal")
           IN before = 0 \/ before + live[index].heal <= HealMax
    /\ launched <= Batch /\ State.owned <= CPUs \div 2
    /\ \A index \in DOMAIN live : Cardinality(live[index].cpus) = Cpu(live[index].job)
    /\ \A left, right \in DOMAIN live : left # right => live[left].cpus \cap live[right].cpus = {}
=============================================================================
