// Splits a slow build into clock, shared CPUs, disk and network. Reads only; run by bench-probe.yml.
// Prints one `BENCH_PROBE {json}` line per measurement.
import { execFileSync, spawnSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";

const out = (kind, data) => console.log(`BENCH_PROBE ${JSON.stringify({ kind, at: new Date().toISOString(), ...data })}`);
const read = (path) => { try { return readFileSync(path, "utf8").trim(); } catch { return null; } };
const sh = (cmd, opts = {}) => spawnSync("bash", ["-c", cmd], { encoding: "utf8", maxBuffer: 1 << 28, ...opts });
const list = (text) => (text ?? "").split(",").flatMap((r) => { const [a, b = a] = r.split("-").map(Number); return Array.from({ length: b - a + 1 }, (_, i) => a + i); });
const cpu = "/sys/devices/system/cpu";
const mine = list(sh("taskset -cp $$ | sed 's/.*: //'").stdout.trim());
const siblings = (c) => list(read(`${cpu}/cpu${c}/topology/thread_siblings_list`)).filter((s) => s !== c);

const stat = () => Object.fromEntries(readFileSync("/proc/stat", "utf8").split("\n").filter((l) => /^cpu\d/.test(l)).map((l) => {
  const [name, ...t] = l.split(/\s+/); const v = t.slice(0, 8).map(Number);
  return [Number(name.slice(3)), { busy: v[0] + v[1] + v[2] + v[5] + v[6] + v[7], total: v.reduce((a, b) => a + b, 0) }];
}));
const busy = (a, b, cpus) => cpus.length ? cpus.reduce((t, c) => t + (b[c].busy - a[c].busy), 0) / cpus.reduce((t, c) => t + (b[c].total - a[c].total), 0) : null;
const mhz = (cpus) => { const v = cpus.map((c) => Number(read(`${cpu}/cpu${c}/cpufreq/scaling_cur_freq`)) / 1000).filter(Boolean); return v.length ? v.reduce((a, b) => a + b) / v.length : null; };
const psi = (kind) => Object.fromEntries((read(`/proc/pressure/${kind}`) ?? "").split("\n").map((l) => [l.split(" ")[0], Number(l.match(/total=(\d+)/)?.[1])]));

const f = `${cpu}/cpu${mine[0]}/cpufreq`;
out("host", { mine, siblings: Object.fromEntries(mine.map((c) => [c, siblings(c)])), online: read(`${cpu}/online`), boost: read(`${cpu}/cpufreq/boost`), driver: read(`${f}/scaling_driver`),
  governor: read(`${f}/scaling_governor`), epp: read(`${f}/energy_performance_preference`), maxKhz: read(`${f}/cpuinfo_max_freq`), scalingMaxKhz: read(`${f}/scaling_max_freq`),
  tcp: read("/proc/sys/net/ipv4/tcp_congestion_control"), rmem: read("/proc/sys/net/ipv4/tcp_rmem"), mounts: sh("df -T . /tmp /var/lib/docker | tail -n +2").stdout });

const bench = (cpus, seconds) => {
  const before = stat();
  const text = execFileSync("taskset", ["-c", cpus.join(","), "sysbench", "cpu", `--threads=${cpus.length}`, `--time=${seconds}`, "run"], { encoding: "utf8" });
  const freq = mhz(cpus), after = stat(), sib = [...new Set(cpus.flatMap(siblings))].filter((s) => !cpus.includes(s) && before[s]);
  return { cpus, eps: Number(text.match(/events per second:\s+([\d.]+)/)[1]), mhz: freq, ownBusy: busy(before, after, cpus), siblingBusy: busy(before, after, sib), hostBusy: busy(before, after, Object.keys(after).map(Number)) };
};
for (let round = 0; round < 6; round++) for (const c of mine) out("single", bench([c], 3));
for (let round = 0; round < 3; round++) out("all", bench(mine, 5));

for (const [name, url] of [["cloudflare-edge", "https://speed.cloudflare.com/__down?bytes=99000000"], ["kernel-cdn", "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.tar.xz"], ["github-release", "https://github.com/oven-sh/bun/releases/download/bun-v1.3.14/bun-linux-x64.zip"], ["crates-io", "https://static.crates.io/crates/windows-sys/windows-sys-0.52.0.crate"], ["npm", "https://registry.npmjs.org/typescript/-/typescript-5.9.2.tgz"]])
  for (const streams of [1, 8]) {
    const w = `-w '%{size_download} %{time_connect} %{time_starttransfer} %{time_total} %{remote_ip}\\n'`;
    const t = performance.now();
    const r = sh(Array.from({ length: streams }, () => `curl -sSL --max-time 60 -o /dev/null ${w} '${url}' &`).join("\n") + "\nwait").stdout.trim().split("\n").map((l) => l.split(" "));
    out("network", { name, streams, MiBps: r.reduce((s, x) => s + Number(x[0]), 0) / 2 ** 20 / ((performance.now() - t) / 1000), connectMs: Number(r[0][1]) * 1000, firstByteMs: Number(r[0][2]) * 1000, ip: r[0][4] });
  }
out("tcp", { retrans: sh("grep -A1 '^Tcp:' /proc/net/snmp | tail -1 | awk '{print $13\" of \"$12\" segments\"}'").stdout.trim() });

// The Rust suite with its downloads apart from its compilation.
const dir = `${process.env.RUNNER_TEMP}/probe-rust`;
sh(`git init -q ${dir} && cd ${dir} && git fetch -q --depth=1 https://github.com/aome510/spotify-player 7dc9d17a7bf5671eb6129fdf9127729f659637fc && git checkout -q FETCH_HEAD`);
const env = { ...process.env, CARGO_HOME: `${process.env.RUNNER_TEMP}/probe-cargo`, RUSTUP_TOOLCHAIN: "1.98.1" };
const timed = (name, command) => {
  const before = stat(), io = psi("io"), t = performance.now(), sampled = [];
  const r = sh(`(while sleep 2; do cat ${mine.map((c) => `${cpu}/cpu${c}/cpufreq/scaling_cur_freq`).join(" ")} 2>/dev/null; done > ${dir}.freq) & s=$!; TIMEFORMAT='TIMES %R %U %S'; time (${command}); e=$?; kill $s; exit $e`, { cwd: dir, env });
  const seconds = (performance.now() - t) / 1000, after = stat(), [, , user, sys] = (r.stderr.match(/TIMES (\S+) (\S+) (\S+)/) ?? []).map(Number);
  const freq = (read(`${dir}.freq`) ?? "").split("\n").map(Number).filter(Boolean), sib = [...new Set(mine.flatMap(siblings))].filter((s) => !mine.includes(s) && before[s]);
  const capacity = seconds * mine.length, total = busy(before, after, mine);
  out("build", { name, status: r.status, seconds, cpuSeconds: user + sys, ownShare: (user + sys) / capacity, othersShare: total - (user + sys) / capacity, idleShare: 1 - total,
    siblingBusy: busy(before, after, sib), hostBusy: busy(before, after, Object.keys(after).map(Number)), mhz: freq.reduce((a, b) => a + b, 0) / freq.length / 1000, ioFullShare: (psi("io").full - io.full) / 1e6 / seconds, tail: r.status ? r.stderr.slice(-300) : undefined });
};
const features = "--no-default-features --features rodio-backend,media-control,image,notify,fzf";
timed("fetch", "cargo fetch --locked");
timed("compile", `cargo test --offline --no-run ${features}`);
sh(`rm -rf ${dir}/target`);
timed("compile-tmpfs", `CARGO_TARGET_DIR=/dev/shm/target cargo test --offline --no-run ${features}`);
sh("rm -rf /dev/shm/target");
