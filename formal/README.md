# Formal models

TLA+ models of the dispatcher's capacity, scheduling, lifecycle and delivery rules, checked with TLC.
They are finite abstractions: TLC checks the reachable states and temporal properties of these models,
not the Rust, shell or JavaScript code, and not behaviour under arbitrary load.

| Model | What it covers |
| --- | --- |
| `Capacity` | CPU pool, memory budget and floor, warm-up increments, shared and dedicated sizes, a branch group's share while others wait |
| `Scheduler` | Priority, per-repository CPU share, round-robin of shared jobs, retries |
| `Adaptive` | Adaptive shared capacity, head-of-line protection, cache credit, concurrent JIT |
| `MemoryEvents` | Parent and child `memory.events` separation and stop periods |
| `IoPace` | IO recovery pacing after a pressure burst |
| `JitTurn` | One scheduling round: refills, no repeated keys, bounds |
| `Fresh` | Late and duplicate JIT replacement |
| `Lifecycle` | JIT, run-attempt checks, start, retry and back-off |
| `Pipeline` | Queue, reservation, pickup and cleanup end to end |
| `Ingress` | Receive, persist, acknowledge and redelivery across restarts |
| `Slots` | Work folder, network and cache partition ownership |
| `Rollout` | Delivering a new version with checks and rollback |
| `Observations` | Metrics windows and their sealing |
| `Demand`, `Tag`, `Trace` | Demand and saturation, non-FIFO pickup, recorded arrival traces |

`suites.nix` lists every configuration and its expected outcome. Configurations named `*Legacy` (and a
few others) model earlier or deliberately broken behaviour and must violate the named invariant; the
others must complete without error.

```sh
nix build -L .#formal-check
```

The models were written against the original dispatcher. The Rust dispatcher implements the subset
listed in the main README; models of the parts on its Roadmap describe the target behaviour.
`IoPace` differs from the Rust pacing: the model paces starts only below a hard stop and also while
pressure is level, the implementation only while pressure falls and without a hard stop.
