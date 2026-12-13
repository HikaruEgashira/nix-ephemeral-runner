------------------------------- MODULE Slots -------------------------------
EXTENDS Naturals

CONSTANTS RequireAck, RetainOnLinkError
VARIABLES ids, jobs, slot, host
vars == <<ids, jobs, slot, host>>

Units == 1..2
Cli2 == 1
Ids == {62, 65598}
Buckets == 63..64
Address(index, offset) == <<10, 201, index \div 64, 4 * (index % 64) + offset>>
Addresses(index) == {Address(index, 1), Address(index, 2)}
Loopback(ns) == <<ns, "127.0.0.1", 38171>>
Endpoints == {Loopback(id) : id \in Ids}
Request(owner, event, allowed) == [owner |-> owner, event |-> event, allowed |-> allowed]
Profiles == {
    <<Request("alpha", "forkPR", "fork"), Request("alpha", "defaultPush", "main")>>,
    <<Request("alpha", "tagPush", "event"), Request("beta", "otherEvent", "event")>>,
    <<Request("alpha", "dispatch", "pr"), Request("alpha", "sameRepoPR", "pr")>>}
Class(event) == CASE event = "defaultPush" -> "main"
                  [] event \in {"sameRepoPR", "dispatch"} -> "pr"
                  [] event = "forkPR" -> "fork"
                  [] OTHER -> "event"
Partition(unit, class) == <<jobs[unit].owner, class>>
Empty == <<"", "">>
Vacant == [claim |-> [id \in Ids |-> 0], work |-> [id \in Ids |-> 0],
           nested |-> {}, lease |-> [index \in Buckets |-> 0], link |-> [id \in Ids |-> 0],
           port |-> [endpoint \in Endpoints |-> 0], secret |-> [unit \in Units |-> 0],
           upper |-> [unit \in Units |-> 0]]
Fresh(phase) == [phase |-> phase, index |-> 0, ns |-> 0, env |-> 0, daemonEnv |-> 0,
                 docker |-> "off", connected |-> FALSE, listening |-> FALSE,
                 request |-> "", selected |-> "", data |-> Empty, home |-> Empty,
                 rewritten |-> FALSE]
Init == /\ ids \in {<<62, 62>>, <<62, 65598>>}
        /\ jobs \in Profiles
        /\ slot = [unit \in Units |-> Fresh("new")]
        /\ host = [Vacant EXCEPT !.secret = [unit \in Units |-> unit]]

Set(unit, local, shared) == /\ slot' = [slot EXCEPT ![unit] = local]
                            /\ host' = shared
                            /\ UNCHANGED <<ids, jobs>>
Phase(unit, phase) == Set(unit, [slot[unit] EXCEPT !.phase = phase], host)
Owns(unit) == host.claim[ids[unit]] = unit

Claim(unit) ==
    LET id == ids[unit] IN
    /\ slot[unit].phase = "new"
    /\ IF host.work[id] = 0 /\ host.claim[id] = 0
       THEN Set(unit, Fresh("claimed"), [host EXCEPT !.claim[id] = unit])
       ELSE Phase(unit, "stop")
CreateSubvolume(unit) ==
    /\ slot[unit].phase = "claimed" /\ host.work[ids[unit]] = 0
    /\ Set(unit, Fresh("btrfs"), [host EXCEPT !.work[ids[unit]] = unit])
InstallSecret(unit) ==
    /\ slot[unit].phase = "btrfs"
    /\ Set(unit, Fresh("overlay"), [host EXCEPT !.upper[unit] = host.secret[unit], !.secret[unit] = 0])
Allocate(unit) ==
    LET id == ids[unit]
        first == 1 + ((id % 65536) % 4000)
        index == IF host.lease[first] = 0 THEN first ELSE first + 1
    IN /\ slot[unit].phase = "overlay" /\ host.lease[index] = 0
       /\ Set(unit, [Fresh("reserved") EXCEPT !.index = index], [host EXCEPT !.lease[index] = id])
CreateVeth(unit) ==
    /\ slot[unit].phase = "reserved" /\ host.link[ids[unit]] = 0
    /\ Set(unit, [slot[unit] EXCEPT !.phase = "veth"], [host EXCEPT !.link[ids[unit]] = slot[unit].index])
Boot(unit) ==
    /\ slot[unit].phase = "veth"
    /\ Set(unit, [slot[unit] EXCEPT !.phase = "boot", !.ns = ids[unit],
                     !.daemonEnv = slot[unit].env, !.docker = IF unit = Cli2 THEN "socket" ELSE "up"], host)
Launch(unit) ==
    /\ slot[unit].phase = "boot"
    /\ Set(unit, [slot[unit] EXCEPT !.phase = "hook", !.env = host.upper[unit]],
                 [host EXCEPT !.upper[unit] = 0])
Hook(unit) ==
    /\ slot[unit].phase = "hook"
    /\ Set(unit, [slot[unit] EXCEPT !.phase = "wait", !.request = Class(jobs[unit].event)], host)
WriteFailed(unit) == /\ slot[unit].phase = "hook" /\ Phase(unit, "wait")
ReadRequest(unit) ==
    LET current == slot[unit] IN
    /\ current.phase \in {"wait", "run"} /\ current.selected = "" /\ current.request # ""
    /\ Set(unit, [current EXCEPT !.selected = current.request], host)
MountData(unit) ==
    LET current == slot[unit] IN
    /\ current.selected # "" /\ current.data = Empty
    /\ Set(unit, [current EXCEPT !.data = Partition(unit, current.selected)], host)
MountHomeAndAck(unit) ==
    LET current == slot[unit] IN
    /\ current.data # Empty /\ current.home = Empty
    /\ Set(unit, [current EXCEPT !.home = Partition(unit, current.selected), !.phase = "run"], host)
ReRequest(unit) ==
    /\ slot[unit].phase = "run" /\ ~slot[unit].rewritten
    /\ Set(unit, [slot[unit] EXCEPT !.request = "main", !.rewritten = TRUE], host)
FirstConnection(unit) ==
    /\ slot[unit].phase = "run" /\ slot[unit].docker = "socket"
    /\ Set(unit, [slot[unit] EXCEPT !.connected = TRUE, !.docker = "up"], host)
Listen(unit) ==
    LET current == slot[unit] IN
    /\ current.phase = "run" /\ ~current.listening
    /\ Set(unit, [current EXCEPT !.listening = TRUE], [host EXCEPT !.port[Loopback(current.ns)] = unit])
MakeNested(unit) ==
    /\ slot[unit].phase = "run" /\ ids[unit] \notin host.nested
    /\ Set(unit, slot[unit], [host EXCEPT !.nested = @ \cup {ids[unit]}])

Active == {"claimed", "btrfs", "overlay", "reserved", "veth", "boot", "hook", "wait", "run"}
Stop(unit, phase) ==
    LET current == slot[unit] IN
    /\ current.phase \in Active
    /\ Set(unit, Fresh(phase), IF current.listening THEN [host EXCEPT !.port[Loopback(current.ns)] = 0] ELSE host)
Unacknowledged(unit) ==
    /\ slot[unit].phase = "wait"
    /\ IF RequireAck THEN Stop(unit, "stop") ELSE Phase(unit, "run")
Reap(unit) ==
    /\ slot[unit].phase \in {"inactive", "retry"}
    /\ Phase(unit, IF slot[unit].phase = "retry" THEN "retryStop" ELSE "stop")
UnclaimNet(id) == [index \in Buckets |-> IF host.lease[index] = id THEN 0 ELSE host.lease[index]]
Cleanup(unit) ==
    LET id == ids[unit]
        phase == slot[unit].phase
        scrubbed == [host EXCEPT !.secret[unit] = 0]
    IN /\ phase \in {"stop", "retryStop", "done"}
       /\ IF Owns(unit)
          THEN Set(unit, Fresh("destroy"), [scrubbed EXCEPT !.link[id] = 0, !.lease = UnclaimNet(id), !.upper[unit] = 0])
          ELSE Set(unit, Fresh(IF phase = "done" THEN "retired" ELSE "done"), scrubbed)
LinkDeleteError(unit) ==
    LET id == ids[unit] IN
    /\ slot[unit].phase = "stop" /\ Owns(unit) /\ host.link[id] # 0
    /\ IF RetainOnLinkError THEN Phase(unit, "retry")
       ELSE Set(unit, Fresh("destroy"), [host EXCEPT !.lease = UnclaimNet(id), !.upper[unit] = 0])
Destroy(unit) ==
    LET id == ids[unit] IN
    /\ slot[unit].phase = "destroy"
    /\ IF id \in host.nested
       THEN Set(unit, slot[unit], [host EXCEPT !.nested = @ \ {id}])
       ELSE Set(unit, Fresh("unlink"), [host EXCEPT !.work[id] = 0])
Release(unit) ==
    /\ slot[unit].phase = "unlink"
    /\ Set(unit, Fresh("done"), [host EXCEPT !.claim[ids[unit]] = 0])

Step(unit) == Claim(unit) \/ CreateSubvolume(unit) \/ InstallSecret(unit) \/ Allocate(unit)
              \/ CreateVeth(unit) \/ Boot(unit) \/ Launch(unit) \/ Hook(unit) \/ WriteFailed(unit) \/ Unacknowledged(unit)
              \/ ReadRequest(unit) \/ MountData(unit) \/ MountHomeAndAck(unit) \/ ReRequest(unit)
              \/ FirstConnection(unit) \/ Listen(unit) \/ MakeNested(unit)
              \/ Stop(unit, "stop") \/ Stop(unit, "inactive") \/ Reap(unit) \/ Cleanup(unit)
              \/ LinkDeleteError(unit) \/ Destroy(unit) \/ Release(unit)
Finished == \A unit \in Units : slot[unit].phase = "retired"
Next == (\E unit \in Units : Step(unit)) \/ (Finished /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

Ownership ==
    /\ \A id \in Ids :
        /\ host.claim[id] # 0 => ids[host.claim[id]] = id
        /\ host.work[id] # 0 => host.claim[id] = host.work[id]
        /\ id \in host.nested => host.work[id] # 0
    /\ \A unit \in Units : LET phase == slot[unit].phase IN
        /\ phase \in Active \cup {"inactive", "retry", "retryStop", "destroy", "unlink"} => Owns(unit)
        /\ phase \in Active \ {"claimed"} => host.work[ids[unit]] = unit
        /\ phase \in {"done", "retired"} => ~Owns(unit) /\ host.secret[unit] = 0 /\ host.upper[unit] = 0
Network ==
    /\ \A index \in Buckets : host.lease[index] # 0 => host.claim[host.lease[index]] # 0
    /\ \A id \in Ids : host.link[id] # 0 => host.lease[host.link[id]] = id
    /\ \A unit \in Units : LET current == slot[unit] IN
        /\ current.phase \in {"reserved", "veth", "boot", "hook", "wait", "run"} => host.lease[current.index] = ids[unit]
        /\ current.phase \in {"veth", "boot", "hook", "wait", "run"} => host.link[ids[unit]] = current.index
        /\ current.listening => host.port[Loopback(current.ns)] = unit /\ current.ns # 0
    /\ (slot[1].listening /\ slot[2].listening) => slot[1].ns # slot[2].ns
    /\ (slot[1].index # 0 /\ slot[2].index # 0) => Addresses(slot[1].index) \cap Addresses(slot[2].index) = {}
SecretAndDocker ==
    \A unit \in Units : LET current == slot[unit] IN
    /\ host.secret[unit] \in {0, unit} /\ host.upper[unit] \in {0, unit}
    /\ current.daemonEnv = 0
    /\ current.phase \in {"hook", "wait", "run"} => current.env = unit /\ host.secret[unit] = 0 /\ host.upper[unit] = 0
    /\ current.phase \in {"boot", "hook", "wait", "run"} =>
         current.docker = IF unit = Cli2 /\ ~current.connected THEN "socket" ELSE "up"
CacheTrust ==
    \A unit \in Units : LET current == slot[unit] IN
    /\ current.data \in {Empty, <<jobs[unit].owner, jobs[unit].allowed>>}
    /\ current.home \in {Empty, current.data}
AckBeforeSteps == \A unit \in Units : slot[unit].phase = "run" => slot[unit].home # Empty
Released == Finished => host = Vacant
EventuallyReleased == <>Finished
=============================================================================
