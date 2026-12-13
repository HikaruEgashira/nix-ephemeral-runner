# Every TLC configuration and its expected outcome: null = no error; a name = that invariant must be
# violated (a mutation of an earlier behaviour, kept as a counterexample).
{
  MemoryEvents = {
    MemoryEvents = null;
    MemoryAllLegacy = "Opportunity";
    MemoryParentLegacy = "HardStop";
    MemoryOomLegacy = "HardStop";
    MemoryProofLegacy = "HardStop";
    MemoryDebtLegacy = "HardStop";
    MemoryRestartLegacy = "HardStop";
    MemoryGapLegacy = "HardStop";
    MemoryStackLegacy = "NoStack";
  };
  IoPace = {
    IoPace = null;
    IoStopLegacy = "Opportunity";
    IoStarveLegacy = "Opportunity";
    IoOverLegacy = "NoOverload";
    IoRateLegacy = "NoOverload";
    IoRestartLegacy = "NoOverload";
    IoRefillLegacy = "PaceBound";
    IoEventLegacy = "PaceBound";
    IoProbeLegacy = "PaceBound";
  };
  JitTurn = {
    JitTurn = null;
    JitTurnLegacy = "NoRepeat";
    JitTurnPopLegacy = "NoRepeat";
    JitTurnBatchLegacy = "Immediate";
  };
  Adaptive = {
    Adaptive = null;
    AdaptiveHeadLegacy = "Backfill";
    AdaptiveDrainLegacy = "Drain";
    AdaptiveFixedLegacy = "Drain";
    AdaptiveMissingLegacy = "MissingGuard";
    AdaptiveEvictLegacy = "NoEviction";
    AdaptiveReach48 = "BelowTarget";
    AdaptiveGrowthLegacy = "GrowthGuard";
    AdaptiveCacheLegacy = "CacheProgress";
    AdaptiveDirtyLegacy = "CacheSafety";
    AdaptiveIdleOnlyLegacy = "ActiveProgress";
    AdaptiveOverlapLegacy = "ActiveSafety";
    AdaptiveUncappedLegacy = "ActiveSafety";
    AdaptiveBlockBuildLegacy = "BuildBackfill";
    AdaptiveRefillBatchLegacy = "BuildBackfill";
    AdaptiveNoRescueLegacy = "BuildRescue";
    AdaptiveChainLegacy = "BuildDrain";
    AdaptiveAgentLegacy = "BuildRescue";
    AdaptiveWarmOnlyLegacy = "ActiveProgress";
    AdaptiveFloodLegacy = "ActiveSafety";
    AdaptiveDoubleLegacy = "ExclusiveProgress";
    AdaptiveUnarmedLegacy = "ExclusiveGuard";
    AdaptiveSkewLegacy = "SliceCredit";
    AdaptiveSingleLegacy = "PrefetchProgress";
    AdaptiveGreedyLegacy = "PrefetchBound";
    AdaptiveLostLegacy = "PrefetchProgress";
    AdaptiveReserveLegacy = "LightCapacity";
    AdaptiveBatchLegacy = "WorkConserving";
    AdaptiveRestartLegacy = "Leases";
    AdaptiveFailureLegacy = "Leases";
    AdaptiveCoverageLegacy = "Coverage";
    AdaptiveReplayLegacy = "Preserve";
  };
  Capacity = {
    Capacity = null;
    CapacitySmall = null;
    CapacityLegacy = "AdmissionExact";
  };
  Scheduler = {
    Scheduler = null;
    Legacy = "SharedTurn";
    SchedulerBatchLegacy = "BuildTurn";
    SchedulerHeadLegacy = "GlobalRescue";
    SchedulerFailureLegacy = "RetryTurn";
    SchedulerRefillLegacy = "BuildTurn";
  };
  Fresh = {
    Fresh = null;
    FreshLegacy = "NoRedundantRetry";
  };
  Demand = {
    Demand = null;
    DemandStress = null;
    DemandOverload = "WaitBound";
    Smooth = null;
    FiveMin = null;
    Reduced = "WaitBound";
    PeakMinute = "WaitBound";
    Backlog = "WaitBound";
  };
  Tag = {
    Tag = "PerJob";
  };
  Trace = {
    TraceMean = null;
    Trace70 = null;
    Trace24 = "WaitBound";
    Trace75 = "WaitBound";
  };
  Pipeline = {
    Pipeline = null;
    PipelineLegacy = "PendingUntilPickup";
  };
  Ingress = {
    Ingress = null;
    IngressLegacy = "RestartRecovers";
  };
  Lifecycle = {
    Lifecycle = null;
    LifecycleClockLegacy = "NoEarlyRestore";
    LifecyclePickupLegacy = "NoFalsePenalty";
    LifecycleIntentLegacy = "NoDuplicate";
    LifecycleNameLegacy = "BusyHasPickup";
    LifecycleParentLegacy = "EligibleGrant";
    LifecycleProbeLegacy = "LeaseSafety";
    LifecycleRetryLegacy = "RespectBackoff";
    LifecycleStopLegacy = "LeaseSafety";
  };
  Slots = {
    Slots = null;
    SlotsLegacy = "CacheTrust";
    SlotsNetLegacy = "Network";
  };
  Rollout = {
    Rollout = null;
    RolloutInterruptedLegacy = "IdleClean";
    RolloutLegacy = "RollbackIntact";
  };
  Observations = {
    Observations = null;
    BadRowLegacy = "StoreExact";
    ConflictLegacy = "StoreExact";
    ForeignLegacy = "GaugeExact";
    ObservationsLegacy = "PickupExact";
    OrderLegacy = "BeforeSeal";
    WatermarkLegacy = "Watermark";
  };
}
