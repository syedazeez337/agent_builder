## Rung

Closes #<issue> (rung <N>). Branch `rung/NN-name`.

## What changed

## How it was checked

- [ ] `mix check` (format, compile with warnings as errors, native-code audit, tests)
- [ ] CI green on Windows, macOS and Linux
- [ ] Failure cases tested, not only the happy path
- [ ] No new dependency, or the reason is given below and the audit passes
- [ ] BEAM checklist (`docs/principles/beam-robustness.md`, part 4): supervision, crash boundaries, timeouts, bounds, telemetry
- [ ] Weather conditions covered by tests: <list W-IDs>

## Interface changes

Anything other rungs must know.

## Reviews

- Cross-family review: <link or summary>
- Integrator review: <link or summary>
