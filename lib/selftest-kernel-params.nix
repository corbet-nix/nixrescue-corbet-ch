# The kernel options of the self-test UKI, beyond the image binding every rescue UKI carries. One
# list, used by lib/mkRelease.nix and by checks/selftest-vm-test.nix, so the test boots the same
# command line a host does.
#
#   nixrescue.selftest      selects the self-test (modules/selftest.nix). Inside the signed UKI
#                           because systemd-stub ignores a loader-supplied command line under
#                           Secure Boot.
#   panic=10                a kernel panic resets the machine after 10 s instead of holding it
#                           (the default is to wait forever, with the keyboard LEDs blinking).
#   systemd.watchdog_sec=60 PID 1 arms the hardware watchdog (the Intel TCO, i6300esb, ...) with
#                           a 60 s timeout once its driver is loaded, so a hard lockup ends in a
#                           reset too. A machine without a watchdog ignores it.
[
  "nixrescue.selftest"
  "panic=10"
  "systemd.watchdog_sec=60"
]
