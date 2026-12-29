#!/usr/bin/env bun
// Collects benchmark runs from the GitHub API and prints medians with 95% bootstrap intervals.
//
// Usage: bun bench/collect.ts <out.json> <run id>...     fetch the runs, write the raw samples, print the tables
//        bun bench/collect.ts <samples.json>             print the tables again
//
// Times are GitHub's step timestamps (whole seconds), as in CelestoAI/ci-benchmarks. Failed jobs are
// kept in the samples and counted, but have no time. Needs an authenticated `gh`.
import { $ } from "bun";

const REPO = Bun.env.BENCH_REPO ?? "HikaruEgashira/nix-ephemeral-runner";
type Sample = {
  run: number; job: number; attempt: number; runner: string; suite: string; iteration: number; conclusion: string;
  created: string; started: string; queue: number; workload: number | null; phases: Record<string, number>;
  failedAt: string | null; env: Record<string, string>[]; hardware: any;
};

const seconds = (from: string, to: string) => (Date.parse(to) - Date.parse(from)) / 1000;

async function fetchRun(run: string): Promise<Sample[]> {
  const pages = await $`gh api --paginate --slurp ${`repos/${REPO}/actions/runs/${run}/jobs?per_page=100&filter=all`}`.json();
  const samples: Sample[] = [];
  for (const job of pages.flatMap((page: any) => page.jobs)) {
    const match = job.name.match(/^(\S+) (\S+) (\d+)$/);
    if (!match || job.conclusion === "skipped") continue;
    const steps = (job.steps ?? []).filter((s: any) => s.name.startsWith("phase: ") && s.conclusion !== "skipped");
    const phases = Object.fromEntries(steps.map((s: any) => [s.name.slice(7), seconds(s.started_at, s.completed_at)]));
    const log = await #!/usr/bin/env bun
// Collects benchmark runs from the GitHub API and prints medians with 95% bootstrap intervals.
//
// Usage: bun bench/collect.ts <out.json> <run id>...     fetch the runs, write the raw samples, print the tables
//        bun bench/collect.ts <samples.json>             print the tables again
//
// Times are GitHub's step timestamps (whole seconds), as in CelestoAI/ci-benchmarks. Failed jobs are
// kept in the samples and counted, but have no time. Needs an authenticated `gh`.
import { $ } from "bun";

const REPO = Bun.env.BENCH_REPO ?? "HikaruEgashira/nix-ephemeral-runner";
type Sample = {
  run: number; job: number; attempt: number; runner: string; suite: string; iteration: number; conclusion: string;
  created: string; started: string; queue: number; workload: number | null; phases: Record<string, number>;
  failedAt: string | null; env: Record<string, string>[]; hardware: any;
};

const seconds = (from: string, to: string) => (Date.parse(to) - Date.parse(from)) / 1000;

async function fetchRun(run: string): Promise<Sample[]> {
  const pages = await $`gh api --paginate --slurp ${`repos/${REPO}/actions/runs/${run}/jobs?per_page=100&filter=all`}`.json();
  const samples: Sample[] = [];
  for (const job of pages.flatMap((page: any) => page.jobs)) {
    const match = job.name.match(/^(\S+) (\S+) (\d+)$/);
    if (!match || job.conclusion === "skipped") continue;
    const steps = (job.steps ?? []).filter((s: any) => s.name.startsWith("phase: ") && s.conclusion !== "skipped");
    const phases = Object.fromEntries(steps.map((s: any) => [s.name.slice(7), seconds(s.started_at, s.completed_at)]));
    const log = await gh api --allow-escape-sequences ${`repos/${REPO}/actions/jobs/${job.id}/logs`}`.nothrow().quiet().text();
    const lines = (tag: string) => [...log.matchAll(new RegExp(`^\\S+ ${tag} (\\{.*\\})\\s*$`, "gm"))].map((m) => JSON.parse(m[1]));
    samples.push({
      run: Number(run), job: job.id, attempt: job.run_attempt, runner: match[1], suite: match[2], iteration: Number(match[3]),
      conclusion: job.conclusion, created: job.created_at, started: job.started_at, queue: seconds(job.created_at, job.started_at),
      workload: job.conclusion === "success" && steps.length ? Object.values(phases).reduce((a: number, b: any) => a + b, 0) : null,
      phases, failedAt: job.steps?.find((s: any) => s.conclusion === "failure")?.name ?? null,
      env: lines("BENCH_ENV"), hardware: lines("BENCH_HW")[0] ?? null,
    });
  }
  return samples;
}

const quantile = (xs: number[], q: number) => {
  const s = xs.toSorted((a, b) => a - b), at = (s.length - 1) * q, low = Math.floor(at);
  return s[low] + (s[Math.ceil(at)] - s[low]) * (at - low);
};
const median = (xs: number[]) => quantile(xs, 0.5);

// Fixed seed: the same samples always print the same interval.
let state = 1;
const random = () => ((state = (state * 48271) % 2147483647) - 1) / 2147483646;
const resample = (xs: number[]) => xs.map(() => xs[Math.floor(random() * xs.length)]);
const interval = (stat: () => number) => {
  const draws = Array.from({ length: 10000 }, stat);
  return [quantile(draws, 0.025), quantile(draws, 0.975)];
};
const show = (x: number) => (Math.abs(x) >= 1000 ? Math.round(x).toLocaleString("en") : String(+x.toFixed(x < 10 ? 2 : 1)));
const range = (xs: number[]) => (xs.length ? `${show(median(xs))} (${show(Math.min(...xs))}–${show(Math.max(...xs))})` : "–");

const [file, ...runs] = Bun.argv.slice(2);
if (!file) throw new Error("usage: bun bench/collect.ts <out.json> [run id...]");
if (runs.length) {
  const samples = (await Promise.all(runs.map(fetchRun))).flat();
  await Bun.write(file, JSON.stringify(samples, null, 1) + "\n");
}
const samples: Sample[] = await Bun.file(file).json();
const of = (runner: string, suite: string) => samples.filter((s) => s.runner === runner && s.suite === suite);
const suites = [...new Set(samples.map((s) => s.suite))];
const runners = [...new Set(samples.map((s) => s.runner))];

console.log("\n## Workload seconds: median (min–max)\n\n| Suite | " + runners.join(" | ") + " | hosted / nix (95% interval) |\n| --- |" + " ---: |".repeat(runners.length + 1));
for (const suite of suites.filter((s) => samples.some((x) => x.suite === s && x.workload !== null))) {
  const times = runners.map((r) => of(r, suite).flatMap((s) => s.workload ?? []));
  const cells = runners.map((r, i) => `${range(times[i])}, ${times[i].length}/${of(r, suite).length} passed`);
  const nix = times[runners.indexOf("nix")] ?? [], hosted = times[runners.indexOf("hosted")] ?? [];
  let ratio = "–";
  if (nix.length > 2 && hosted.length > 2) {
    const [low, high] = interval(() => median(resample(hosted)) / median(resample(nix)));
    ratio = `${(median(hosted) / median(nix)).toFixed(2)} (${low.toFixed(2)}–${high.toFixed(2)})`;
  }
  console.log(`| ${suite} | ${cells.join(" | ")} | ${ratio} |`);
}

console.log("\n## Phases: median seconds\n\n| Suite | Phase | " + runners.join(" | ") + " |\n| --- | --- |" + " ---: |".repeat(runners.length));
for (const suite of suites)
  for (const phase of new Set(samples.filter((s) => s.suite === suite && s.workload !== null).flatMap((s) => Object.keys(s.phases))))
    console.log(`| ${suite} | ${phase} | ${runners.map((r) => range(of(r, suite).flatMap((s) => (s.workload === null ? [] : (s.phases[phase] ?? []))))).join(" | ")} |`);

console.log("\n## Queue seconds (job created → started)\n\n| Runner | Suite | n | median | p95 | max |\n| --- | --- | ---: | ---: | ---: | ---: |");
for (const runner of runners)
  for (const suite of suites) {
    const queue = of(runner, suite).map((s) => s.queue);
    if (queue.length) console.log(`| ${runner} | ${suite} | ${queue.length} | ${show(median(queue))} | ${show(quantile(queue, 0.95))} | ${show(Math.max(...queue))} |`);
  }

const hardware = samples.filter((s) => s.hardware);
if (hardware.length) {
  const flatten = (o: any, prefix = ""): [string, number][] =>
    Object.entries(o ?? {}).flatMap(([k, v]) => (typeof v === "number" ? [[prefix + k, v] as [string, number]] : v && typeof v === "object" ? flatten(v, `${prefix}${k}.`) : []));
  const metrics = [...new Set(hardware.flatMap((s) => flatten(s.hardware).map(([k]) => k)))].filter((k) => !k.startsWith("groupSeconds"));
  console.log("\n## Hardware: median (min–max)\n\n| Metric | " + runners.join(" | ") + " |\n| --- |" + " ---: |".repeat(runners.length));
  for (const metric of metrics)
    console.log(`| ${metric} | ${runners.map((r) => range(hardware.filter((s) => s.runner === r).flatMap((s) => flatten(s.hardware).filter(([k]) => k === metric).map(([, v]) => v)))).join(" | ")} |`);
}

console.log("\n## Environment\n");
for (const runner of runners) {
  const env = samples.filter((s) => s.runner === runner).flatMap((s) => s.env.slice(0, 1));
  const values = (key: string) => [...new Set(env.map((e) => e[key]?.trim()))].join(" / ");
  console.log(`- ${runner}: ${values("cpu")}; nproc ${values("nproc")}; memory.max ${values("memMax")}; ${values("memTotal")}; kernel ${values("kernel")}; virt ${values("virt")}; ${values("seccomp")}; kvm ${values("kvm")}`);
  console.log(`  load at start: ${range(env.map((e) => parseFloat(e.load)))}; IO full avg10: ${range(env.flatMap((e) => Number(e.psiIo?.match(/full avg10=([\d.]+)/)?.[1] ?? NaN)).filter((x) => !Number.isNaN(x)))}`);
}
for (const s of samples.filter((s) => s.conclusion !== "success")) console.log(`- ${s.conclusion}: ${s.runner} ${s.suite} ${s.iteration} at ${s.failedAt} (job ${s.job})`);
