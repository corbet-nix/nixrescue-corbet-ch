#!/usr/bin/env bash
# Table-driven test of lib/slot-choice.sh: which slot gets written, and when the ESP pointer moves.
# Run by checks/default.nix with the library path as $1.
set -euo pipefail
lib=${1:?usage: slot-choice-test.sh <lib/slot-choice.sh>}
# shellcheck source=/dev/null
. "$lib"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0
case_no=0

# A 64-hex release digest stand-in per release letter.
R=$(printf 'a%.0s' {1..64})
OLD1=$(printf 'b%.0s' {1..64})
OLD2=$(printf 'c%.0s' {1..64})

slot() { # slot <n> <device> <label> <release> <b> <c> <protected> <mountable> <present>
  printf 'device=/dev/%s label=%s release=%s b=%s c=%s protected=%s mountable=%s present=%s\n' \
    "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9"
}

expect() { # expect <expected-output> <actual-output> <case description>
  case_no=$((case_no + 1))
  if [ "$1" != "$2" ]; then
    echo "FAIL case $case_no: $3" >&2
    echo "  expected: $1" >&2
    echo "  actual:   $2" >&2
    fail=1
  else
    echo "ok $case_no: $3"
  fi
}

table() { # table <file> <lines...> via stdin
  cat >"$1"
}

# ---------------------------------------------------------------------------------------------------
echo "--- choose-write"
# 1. Fresh medium: no slot holds the declared release; the first writable slot is chosen in order.
table "$work/t1" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD2" none none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD1" none none yes yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD2" none none yes yes yes)
EOF
expect "write /dev/disk/by-partlabel/nixrescue-a" "$(sc_choose_write "$work/t1" "$R")" \
  "the unpinned, untested slot is written first"

# 2. The declared release already sits in a slot: no write at all.
table "$work/t2" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none yes yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$R" pending none no yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD2" none none yes yes yes)
EOF
expect "present /dev/disk/by-partlabel/nixrescue-b" "$(sc_choose_write "$work/t2" "$R")" \
  "a slot that already holds the release is never rewritten"

# 3. One tested slot (B pass) and no other slot holds the release: the tested slot is not overwritten,
#    even though it is not protected by the installed UKI.
table "$work/t3" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD2" none none no yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD1" none none no yes yes)
EOF
expect "write /dev/disk/by-partlabel/nixrescue-b" "$(sc_choose_write "$work/t3" "$R")" \
  "the only tested release is the safety copy and is skipped"

# 4. Two tested slots: a tested one may go, but an untested one is preferred.
table "$work/t4" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD2" none pass no yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD1" none none no yes yes)
EOF
expect "write /dev/disk/by-partlabel/nixrescue-c" "$(sc_choose_write "$work/t4" "$R")" \
  "an untested slot is preferred while two tested releases remain"

# 5. Every writable slot is protected by the installed current/previous UKI, and the only tested slot
#    is one of them: blocked, never a destructive choice.
table "$work/t5" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none yes yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD2" none none yes yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD1" none none yes yes yes)
EOF
expect "blocked no slot is both overwritable and not the only tested release" \
  "$(sc_choose_write "$work/t5" "$R")" "all protected: blocked, not a rollback destroyer"

# 6. A mounted slot is never a candidate.
table "$work/t6" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" none none no no yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD2" none none no yes yes)
EOF
expect "write /dev/disk/by-partlabel/nixrescue-b" "$(sc_choose_write "$work/t6" "$R")" \
  "a mounted slot is skipped"

# 7. Unknown content (`release=-`) counts as untested and is written first.
table "$work/t7" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b - none none no yes yes)
EOF
expect "write /dev/disk/by-partlabel/nixrescue-b" "$(sc_choose_write "$work/t7" "$R")" \
  "a slot with unknown content is the first candidate"

# 8. A missing device is skipped; if nothing is present, blocked.
table "$work/t8" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" none none no yes no)
EOF
expect "blocked no slot is both overwritable and not the only tested release" \
  "$(sc_choose_write "$work/t8" "$R")" "no present slot: blocked"

# ---------------------------------------------------------------------------------------------------
echo "--- choose-pointer"
# 9. B has not passed: the pointer stays.
table "$work/p1" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$R" pending none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD1" pass none no yes yes)
EOF
expect "keep" "$(sc_choose_pointer "$work/p1" "$R")" "pointer does not move before B passed"

# 10. C passed but B did not: still no move (B is the publication gate).
table "$work/p2" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$R" none pass no yes yes)
EOF
expect "keep" "$(sc_choose_pointer "$work/p2" "$R")" "C alone does not move the pointer"

# 11. B passed: the pointer moves to that exact slot.
table "$work/p3" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none yes yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$R" pass none no yes yes)
$(slot 3 disk/by-partlabel/nixrescue-c nixrescue-c "$OLD2" fail none no yes yes)
EOF
expect "move /dev/disk/by-partlabel/nixrescue-b" "$(sc_choose_pointer "$work/p3" "$R")" \
  "B pass moves the pointer to the tested slot"

# 12. B passed for a DIFFERENT release: never move to it.
table "$work/p4" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$OLD1" pass none no yes yes)
$(slot 2 disk/by-partlabel/nixrescue-b nixrescue-b "$OLD2" pass none no yes yes)
EOF
expect "keep" "$(sc_choose_pointer "$work/p4" "$R")" "a passed slot of another release is not selected"

# 13. B passed but the device is gone: no move.
table "$work/p5" <<EOF
$(slot 1 disk/by-partlabel/nixrescue-a nixrescue-a "$R" pass none no yes no)
EOF
expect "keep" "$(sc_choose_pointer "$work/p5" "$R")" "a missing device is not published"

exit "$fail"
