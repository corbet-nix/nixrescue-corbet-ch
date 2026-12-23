#!/bin/busybox sh
# PID 1 of the reserve system (crash-recorder.nix). It saves the messages of the crashed kernel and restarts.
# Rules: only the messages leave the memory image; no shell, ever; every step has a time limit, and a step that
# fails or hangs never stops the next one.
/bin/busybox mkdir -p /proc /sys /dev /tmp /boot
/bin/busybox --install -s /bin
export PATH=/bin
trap '' HUP INT QUIT TSTP
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
# Last resort, should the script itself get stuck.
( sleep 600; echo b >/proc/sysrq-trigger ) &

serial=@serial@
keep=@keep@
stty -F $serial clocal -crtscts -hupcl 2>/dev/null
# Keep the reserve kernel's own lines out of the middle of the output.
echo 1 >/proc/sys/kernel/printk

say() { echo "crash-recorder: $*" >$serial; }
memory() { say "memory: $(grep -E '^(MemTotal|MemAvailable):' /proc/meminfo | tr -s ' ' | tr '\n' ' ')"; }

# step NAME SECONDS COMMAND...: run it in the background and leave it behind after the limit (a process stuck in
# the kernel cannot even be killed).
step() {
  step_name=$1 limit=$2
  shift 2
  ( "$@"; echo $? >/tmp/rc.$step_name ) &
  pid=$!
  i=0
  while [ ! -s /tmp/rc.$step_name ]; do
    if [ $i -ge $limit ]; then
      say "step $step_name: not finished after ${limit} s, going on"
      kill -9 $pid 2>/dev/null
      return 1
    fi
    sleep 1
    i=$((i + 1))
  done
  rc=$(cat /tmp/rc.$step_name)
  [ "$rc" = 0 ] || say "step $step_name: failed with status $rc, going on"
  return "$rc"
}

# The reader bounds its own output; head is the second line of the same limit.
read_messages() { vmcore-dmesg /proc/vmcore | head -c 2097152 >/tmp/log; }

print_serial() {
  {
    echo
    # The panic stands at the end: that part first, in case the line is too slow for the whole.
    echo "crash-recorder: ---- the last 64 KiB ----"
    tail -c 65536 /tmp/log
    echo "crash-recorder: ---- kernel messages of the crashed system, $(wc -c </tmp/log) bytes ----"
    cat /tmp/log
    echo "crash-recorder: ---- end of the kernel messages ----"
  } >$serial
}

# Each driver on its own and nothing waits for it: a controller that does not come back after the crash hangs its
# modprobe for good, and the disk may well sit on another one (seen in a VM with AHCI). find_boot waits instead.
load_modules() {
  for m in sd_mod ahci xhci_pci ehci_pci usb_storage uas vfat nls_cp437 nls_iso8859_1; do
    modprobe $m &
  done
}

find_boot() {
  uuid=$(sed -n 's/.*crashrec\.uuid=\([^ ]*\).*/\1/p' /proc/cmdline)
  [ -n "$uuid" ] || { say "no filesystem UUID was passed in"; return 1; }
  # A USB disk takes a few seconds to appear.
  while ! findfs UUID="$uuid" >/tmp/dev 2>/dev/null; do sleep 1; done
}

write_file() {
  mkdir -p /boot/crash || return 1
  # what a failed or interrupted write left behind
  rm -f /boot/crash/*.part
  stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
  cp /tmp/log /boot/crash/$stamp.part && mv /boot/crash/$stamp.part /boot/crash/$stamp.txt || return 1
  say "written to crash/$stamp.txt on the boot partition"
  # The newest $keep stay, the one just written among them whatever the clock says. Other files are left alone.
  ls /boot/crash | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z\.txt$' | grep -vx "$stamp.txt" | sort -r |
    tail -n +$keep | while read -r old; do rm "/boot/crash/$old"; done
}

say "started after a panic; $(uname -r)"
memory
step read 60 read_messages
if [ -s /tmp/log ]; then
  # 1 MiB of messages needs about 90 s at 115200 baud.
  step serial 240 print_serial
  memory
  load_modules
  if step device 60 find_boot && step mount 30 mount -t vfat -o noatime,codepage=437,iocharset=iso8859-1 "$(cat /tmp/dev)" /boot; then
    step write 30 write_file
    step sync 30 sync
    step umount 30 umount /boot
  fi
else
  say "no kernel messages could be read from /proc/vmcore"
fi
say "restarting"
sleep 2
# -n: the sync was done above with a time limit; a second one without could hang. In the background: an orderly
# restart shuts the devices down and can hang on one that did not come back (seen in a VM).
reboot -n -f &
sleep 10
say "the orderly restart did not happen, forcing it"
echo b >/proc/sysrq-trigger
sleep 60
