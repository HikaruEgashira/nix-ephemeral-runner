# Model checks: every configuration of suites.nix must end as recorded there.
#   nix build .#formal-check
{
  lib,
  runCommand,
  tlaplus,
  jre_headless,
}:
let
  suites = import ./suites.nix;
  runs = lib.concatLists (
    lib.mapAttrsToList (
      model: suite:
      lib.mapAttrsToList (config: invariant: {
        inherit model config;
        invariant = if invariant == null then "" else invariant;
      }) suite
    ) suites
  );
  # Every .tla and .cfg in this directory must be registered.
  files = builtins.attrNames (builtins.readDir ./.);
  stems = ext: map (lib.removeSuffix ext) (builtins.filter (lib.hasSuffix ext) files);
  registered = lib.unique (map (r: r.config) runs);
  unregistered = lib.subtractLists registered (stems ".cfg") ++ lib.subtractLists (builtins.attrNames suites) (stems ".tla");
in
assert lib.assertMsg (unregistered == [ ]) "formal: not in suites.nix: ${toString unregistered}";
runCommand "formal-check"
  {
    nativeBuildInputs = [
      tlaplus
      jre_headless
    ];
  }
  ''
    positive=0; negative=0
    check() {
      model="$1"; config="$2"; invariant="$3"
      dir="$TMPDIR/$config"; mkdir "$dir"
      cp ${./.}/"$model".tla ${./.}/"$config".cfg "$dir"/
      case "$model" in Tag|Trace) cp ${./.}/Demand.tla "$dir"/ ;; esac
      set +e
      (cd "$dir" && tlc -workers 1 -seed 1 -fp 0 -metadir "$dir/states" -config "$config.cfg" "$model") > "$dir/out" 2>&1
      code=$?
      set -e
      if [ -z "$invariant" ]; then
        if [ "$code" = 0 ] && grep -q 'Model checking completed. No error has been found.' "$dir/out"; then
          positive=$((positive + 1)); echo "$config: $(grep -o '[0-9,]* distinct states found' "$dir/out" | tail -1)"
          return
        fi
      elif [ "$code" = 12 ] && grep -m1 '^Error: ' "$dir/out" | grep -Eq "^Error: Invariant $invariant is violated( by the initial state:|\.)$"; then
        negative=$((negative + 1)); echo "$config: reproduced $invariant"
        return
      fi
      echo "$config: exit $code, expected ''${invariant:-success}"; tail -40 "$dir/out"; exit 1
    }
    ${lib.concatMapStrings (r: "check ${r.model} ${r.config} '${r.invariant}'\n") runs}
    echo "$positive configurations passed; $negative expected counterexamples reproduced" | tee $out
  ''
