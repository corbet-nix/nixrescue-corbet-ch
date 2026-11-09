# The B tool must CONSUME its trigger before it can exit on any path.
#
# The host's path unit watches <state>/pending-b with PathExists= (infra hosts/nixnas.nix and
# hosts/elitebook/rescue.nix). PathExists re-triggers for as long as the path exists, so a tool
# that early-exits and leaves the marker in place is restarted forever; on 2026-11-07 23:11-23:30
# CET exactly that (with a PathChanged watch on the whole state directory) hit srv's service start
# limit and left both units failed.
#
# This check drives the generated tool against a throwaway state directory and proves:
#   1. no marker                 -> exit 0, the gate never runs;
#   2. marker + passing gate     -> the marker is gone BEFORE the gate runs, one run, pass recorded;
#   3. marker + failing gate     -> marker gone, one run, fail recorded, exit 1;
#   4. marker while another VM   -> defer (exit 0), marker gone, gate not run;
#      holds vm.lock
#   5. marker whose slot is no   -> consumed, gate not run (a stale announcement cannot loop).
#      longer "pending"
#   6. SIGTERM to a RUNNING gate -> the trigger comes back (the interrupted run is not a result),
#      no claim survives, the slot stays "pending", and the next normal run records the pass.
# After every run no pending-b.running.* claim may be left behind.
{ pkgs, mkReconciler }:

let
  digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
  slot = "/dev/disk/by-partlabel/nixrescue-a";
  stateDir = "/build/state";
  fakeRelease = pkgs.runCommand "nixrescue-fake-claim-release" { } ''
    mkdir -p "$out"
    touch "$out/image" "$out/uki.efi" "$out/uki-selftest.efi" "$out/init-path"
    printf '%s\n' "${digest}" > "$out/image-sha256"
    printf '1\n' > "$out/image-size"
  '';
  # The trigger file must already be gone when the gate starts: that is the whole contract.
  gate = pkgs.writeShellScript "nixrescue-fake-vm-gate" ''
    set -eu
    if [ -e ${stateDir}/pending-b ]; then
      echo "the gate started while pending-b still existed" >&2
      exit 97
    fi
    printf '%s\n' "$*" >> ${stateDir}/gate.log
    if [ -n "''${FAKE_GATE_SLEEP:-}" ]; then
      sleep "''${FAKE_GATE_SLEEP}"
    fi
    exit "''${FAKE_GATE_RC:-0}"
  '';
  r = mkReconciler {
    inherit pkgs;
    name = "claim-check";
    release = fakeRelease;
    slots = [
      slot
      "/dev/disk/by-partlabel/nixrescue-b"
      "/dev/disk/by-partlabel/nixrescue-c"
    ];
    stateDir = stateDir;
    selfTest = {
      vmTest = { command = "${gate}"; };
    };
  };
  vm = "${r.passthru.selfTest.vm}/bin/nixrescue-selftest-vm-claim-check";
in
pkgs.runCommand "nixrescue-selftest-vm-claim" { nativeBuildInputs = [ pkgs.util-linux ]; } ''
  set -eu
  state=${stateDir}
  mkdir -p "$state"

  write_pending() {
    printf 'release=%s\nsize=1\ndevice=%s\nlabel=nixrescue-a\nuki=%s\n' \
      ${digest} ${slot} ${fakeRelease}/uki.efi > "$state/pending-b.new"
    mv -f "$state/pending-b.new" "$state/pending-b"
  }
  write_slots() {
    printf '%s\t%s\t%s\tnone\t-\n' ${slot} ${digest} "$1" > "$state/slots.new"
    mv -f "$state/slots.new" "$state/slots"
  }
  gate_runs() {
    if [ -f "$state/gate.log" ]; then wc -l < "$state/gate.log"; else echo 0; fi
  }
  assert_clean() {
    local label="$1" leftover
    [ ! -e "$state/pending-b" ] || { echo "$label: pending-b survived the run" >&2; exit 1; }
    for leftover in "$state"/pending-b.running.*; do
      [ -e "$leftover" ] || continue
      echo "$label: a claim was left behind: $leftover" >&2
      exit 1
    done
  }

  # 1. nothing pending
  ${vm}
  [ "$(gate_runs)" = 0 ] || { echo "no marker must not run the gate" >&2; exit 1; }
  assert_clean "no marker"

  # 2. a pending marker and a passing gate
  write_slots pending
  write_pending
  rc=0; FAKE_GATE_RC=0 ${vm} || rc=$?
  assert_clean "passing gate"
  [ "$(gate_runs)" = 1 ] || { echo "the passing gate must run exactly once" >&2; exit 1; }
  grep -q "^${slot}	${digest}	pass	" "$state/slots" || {
    echo "the pass was not recorded in the slot state" >&2
    exit 1
  }

  # 3. a pending marker and a failing gate
  write_slots pending
  write_pending
  rc=0; FAKE_GATE_RC=1 ${vm} || rc=$?
  [ "$rc" = 1 ] || { echo "a failing gate must make the tool exit 1, got $rc" >&2; exit 1; }
  assert_clean "failing gate"
  [ "$(gate_runs)" = 2 ] || { echo "the failing gate must run exactly once more" >&2; exit 1; }
  grep -q "^${slot}	${digest}	fail	" "$state/slots" || {
    echo "the failure was not recorded in the slot state" >&2
    exit 1
  }

  # 4. a pending marker while another VM boot test holds vm.lock
  write_slots pending
  write_pending
  ${pkgs.util-linux}/bin/flock -x "$state/vm.lock" ${pkgs.coreutils}/bin/sleep 2 &
  holder=$!
  ${pkgs.coreutils}/bin/sleep 0.3
  rc=0; FAKE_GATE_RC=0 ${vm} || rc=$?
  [ "$rc" = 0 ] || { echo "the deferring instance must exit 0, got $rc" >&2; exit 1; }
  assert_clean "busy vm.lock"
  [ "$(gate_runs)" = 2 ] || { echo "a deferring instance must not run the gate" >&2; exit 1; }
  wait "$holder"

  # 5. a stale announcement: the slot state no longer says pending
  write_slots pass
  write_pending
  ${vm}
  assert_clean "stale marker"
  [ "$(gate_runs)" = 2 ] || { echo "a stale marker must not run the gate" >&2; exit 1; }

  # 6. a RUNNING gate that is stopped (SIGTERM, as systemd sends when the unit is stopped) is not a
  #    result: the trigger comes back, the slot stays pending, and no claim is left behind. The
  #    next normal run then records the real outcome. Bash defers the trap until its foreground
  #    child (the gate) exits, so the fake gate sleeps briefly and the kill lands mid-run.
  write_slots pending
  write_pending
  FAKE_GATE_SLEEP=3 ${vm} &
  victim=$!
  ${pkgs.coreutils}/bin/sleep 0.5
  kill -TERM "$victim"
  wait "$victim" || true
  [ -e "$state/pending-b" ] || { echo "an interrupted run must put the trigger back" >&2; exit 1; }
  for leftover in "$state"/pending-b.running.*; do
    [ -e "$leftover" ] || continue
    echo "an interrupted run left a claim behind: $leftover" >&2
    exit 1
  done
  grep -q "^${slot}	${digest}	pending	" "$state/slots" || {
    echo "an interrupted run must not record a pass or a fail" >&2
    exit 1
  }
  [ "$(gate_runs)" = 3 ] || { echo "the interrupted gate must have started exactly once" >&2; exit 1; }

  # 7. the restored trigger is consumed by the next normal run, which records its pass. (The fake
  #    release carries no valid init path, so the reconciler after a pass exits 1; that is the
  #    fixture, not the tool, and this case is about the trigger and the recorded result.)
  FAKE_GATE_RC=0 ${vm} || true
  assert_clean "retried after interruption"
  [ "$(gate_runs)" = 4 ] || { echo "the retry must run the gate once" >&2; exit 1; }
  grep -q "^${slot}	${digest}	pass	" "$state/slots" || {
    echo "the retry did not record the pass" >&2
    exit 1
  }

  touch "$out"
''
