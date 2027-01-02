## Summary

<!-- Briefly describe what this PR changes and why. -->

## Verification Level

Declare explicitly how this change was verified (check all that apply):

- [ ] **Unit / offline tests** (`Scripts/check.sh`, `python3 -m unittest`)
- [ ] **Simulated benchmark** (`Scripts/model_benchmark.py` — note suite & `--repeat` below)
- [ ] **Real-device hardware verified** (Mac mini / iPhone / live Home Assistant — note hardware & OS below)
- [ ] **Docs / community files only** (links & YAML validated)

<!-- Add verification commands, key output, or hardware details here. -->

## Checklist

- [ ] **Zero third-party Swift dependencies** (`Package.swift` introduces no external Swift packages; Python scripts remain stdlib-only).
- [ ] **Automated checks pass**: `Scripts/check.sh` and `python3 -m unittest Tests/test_model_benchmark.py Tests/test_acceptance_report.py` are green.
- [ ] **Safety & privacy boundaries preserved**: No weakening of `DataPolicy` local egress guards, `ExecutionPolicy` confirmation gates, or compile-time write tokens (`HomeResolvedStep` / `CameraResolvedLook` / `SpeakerResolvedAnnouncement`).
- [ ] **Privacy scan clean**: Zero personal home paths, private/Tailscale IPs, Apple Team IDs, device serials, API keys, or real credentials in the diff.
- [ ] **Documentation updated**: Relevant English / Simplified Chinese docs updated and all relative Markdown links verified.
