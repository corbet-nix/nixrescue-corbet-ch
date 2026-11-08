Checks are selected through `.ci/ccid.toml` and run by the pinned shared ccid runner on a trusted worker.

The job selects `native`, `eval` and `list`: `eval` evaluates every system without building, and the heavy runner is x86_64 only, so `all-systems` (which builds every system's checks) is declared but not selected until a builder per system exists. Native Linux success does not certify a foreign architecture, a separately selected image or hardware gate, or publication. Use `list` to inspect available native Nix checks, and select existing results or affected checks before scheduling more work.

Hosted Actions keeps the full portable workflow available for manual fallback.
