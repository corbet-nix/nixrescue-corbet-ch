# lib/slot-choice.sh -- WHICH rescue slot may be written, and WHEN the ESP pointer moves.
#
# One implementation, used by `lib.mkReconciler`'s generated actuator (embedded at build time from
# this file) and by the table-driven check `checks/slot-choice-test.sh`. The policy is deliberately
# pure: it reads a slot table that the caller assembles from recorded state plus live device probes,
# and prints a decision. It never touches a device.
#
# TABLE FORMAT (one line per declared slot, whitespace-separated key=value):
#
#   device=/dev/disk/by-partlabel/nixrescue-a label=nixrescue-a release=<digest|-> b=<pass|fail|pending|none> c=<pass|fail|none> protected=<yes|no> mountable=<yes|no> present=<yes|no>
#
#   release   the release digest the slot is RECORDED and VERIFIED to hold; `-` when unknown
#   b         the QEMU boot result of that release from that slot (the pre-publication gate)
#   c         the real-hardware self-test result of that release (rides on normal reboots)
#   protected the slot is authenticated by the installed (current or previous) rescue UKI, or is the
#             slot the published pointer names: overwriting it could remove the last bootable rescue
#   mountable the slot is not mounted
#   present   the block device exists
#
# TESTED means b=pass or c=pass for a known release. A slot whose release is `-` is never tested.

sc_reset() {
  SC_DEV=()
  SC_LABEL=()
  SC_REL=()
  SC_B=()
  SC_C=()
  SC_PROT=()
  SC_MNT=()
  SC_PRES=()
}

sc_load() { # <table-file>
  sc_reset
  local line kv k v dev label rel b c prot mnt pres
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '' | '#'*) continue ;; esac
    dev=""
    label=""
    rel="-"
    b="none"
    c="none"
    prot="no"
    mnt="no"
    pres="no"
    for kv in $line; do
      k=${kv%%=*}
      v=${kv#*=}
      case "$k" in
        device) dev=$v ;;
        label) label=$v ;;
        release) rel=$v ;;
        b) b=$v ;;
        c) c=$v ;;
        protected) prot=$v ;;
        mountable) mnt=$v ;;
        present) pres=$v ;;
      esac
    done
    [ -n "$dev" ] || continue
    SC_DEV+=("$dev")
    SC_LABEL+=("$label")
    SC_REL+=("$rel")
    SC_B+=("$b")
    SC_C+=("$c")
    SC_PROT+=("$prot")
    SC_MNT+=("$mnt")
    SC_PRES+=("$pres")
  done <"$1"
}

sc_known() { [ "${SC_REL[$1]}" != "-" ] && [ -n "${SC_REL[$1]}" ]; }

sc_tested() { sc_known "$1" && { [ "${SC_B[$1]}" = pass ] || [ "${SC_C[$1]}" = pass ]; }; }

# choose-write <table> <declared-digest>
#
# Prints exactly one of:
#   present <device>   a slot already holds the declared release; write nothing
#   write <device>     the slot that may be overwritten
#   blocked <reason>   no safe slot exists (fail closed; the current rescue stays intact)
sc_choose_write() {
  sc_load "$1"
  local declared=$2 i n=${#SC_DEV[@]} only="" tested=0
  local -a candidates=()

  for ((i = 0; i < n; i++)); do
    sc_tested "$i" && tested=$((tested + 1))
  done
  # The ONE tested release is the safety copy: it is never overwritten while it is the only one.
  if [ "$tested" -eq 1 ]; then
    for ((i = 0; i < n; i++)); do
      if sc_tested "$i"; then only=${SC_DEV[$i]}; fi
    done
  fi

  for ((i = 0; i < n; i++)); do
    if [ "${SC_PRES[$i]}" = yes ] && [ "${SC_REL[$i]}" = "$declared" ]; then
      printf 'present %s\n' "${SC_DEV[$i]}"
      return 0
    fi
  done

  for ((i = 0; i < n; i++)); do
    [ "${SC_PRES[$i]}" = yes ] || continue
    [ "${SC_MNT[$i]}" = yes ] || continue
    [ "${SC_PROT[$i]}" = no ] || continue
    if [ -n "$only" ] && [ "${SC_DEV[$i]}" = "$only" ]; then continue; fi
    candidates+=("$i")
  done

  if [ "${#candidates[@]}" -eq 0 ]; then
    printf 'blocked no slot is both overwritable and not the only tested release\n'
    return 0
  fi

  # Prefer a slot whose content has never passed: the safety copies stay as long as possible.
  for i in "${candidates[@]}"; do
    if ! sc_tested "$i"; then
      printf 'write %s\n' "${SC_DEV[$i]}"
      return 0
    fi
  done
  printf 'write %s\n' "${SC_DEV[${candidates[0]}]}"
}

# choose-pointer <table> <declared-digest>
#
# Prints `move <device>` only when a slot holds the declared release AND that exact release passed
# the VM boot test (B) from that slot. Anything else keeps the current pointer: the untested release
# is never made the preferred boot target.
sc_choose_pointer() {
  sc_load "$1"
  local declared=$2 i
  for ((i = 0; i < ${#SC_DEV[@]}; i++)); do
    if [ "${SC_PRES[$i]}" = yes ] && [ "${SC_REL[$i]}" = "$declared" ] && [ "${SC_B[$i]}" = pass ]; then
      printf 'move %s\n' "${SC_DEV[$i]}"
      return 0
    fi
  done
  printf 'keep\n'
}
