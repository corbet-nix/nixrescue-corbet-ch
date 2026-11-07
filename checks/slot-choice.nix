# Run the table-driven policy test for lib/slot-choice.sh. The very same file is embedded into the
# generated reconciler, so this check tests the production decision code, not a copy.
{ pkgs, lib }:

pkgs.runCommand "nixrescue-slot-choice-test"
  {
    nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils ];
  }
  ''
    bash ${../checks/slot-choice-test.sh} ${../lib/slot-choice.sh}
    touch "$out"
  ''
