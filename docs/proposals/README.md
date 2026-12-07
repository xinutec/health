# Proposals

In-flight design work for health-sync — substantial architecture or
pipeline changes being thought through, built, or finished. Each file
here has live work remaining.

**This directory is staging, not a log.** When a proposal's work is
fully done (shipped with no remaining phases), superseded, or
abandoned: summarise the durable, current-behaviour parts into
`docs/design/` and **delete the proposal**. Git history is the log —
it keeps the full text and the commit that landed it, so a kept `.md`
copy would just be a worse version of `git log`. A "this happened"
doc with no live work does not belong here.

`docs/design/` is the source of truth for how the system works *now*.
A proposal that has shipped describes current behaviour, so its
content belongs there, where a reader looking up "how does X work"
will find it.

## In flight

| File | Status | Topic |
|---|---|---|
| `2026-12-service-api.md` | design, for review | One versioned API for the services that read health: a token per caller, shared types, travel pulls the position, journey summaries computed in Lean |
| `2026-11-generative-day.md` | vision, for review | **The decoder's end state.** One generative model of the day — where (worldline), what (activity, apart from location), the body (heart rate answering the steps) — every observation a density under every state; the invariants as tests |
| `2026-11-stay-position.md` | measured; design A refuted as an addition | A stay's position: stray fixes and moving spots; the measurements under the generative day's first step |
| `decoder-roadmap.md` | active | **The single forward plan for the decoder line of work.** One joint probabilistic decoder owning a continuous map-matched worldline; Phases 0–5 |
| `geometry-roadmap.md` | active | **The single forward plan for the positioning/geometry line of work.** A moving leg as the MAP estimate of one robust energy; Phases G0–G4, the measured landmines |
| `2026-11-incremental-today.md` | design; step 1 next | Today decoded from the earliest minute whose per-minute tables changed, the rest reused exactly; no extra CPUs |
| `2026-10-posterior-confidence.md` | phase A built; phase B refuted (two cuts and a 720-minute cap) | Decoder step 3: forward–backward confidence; `unknown` as an output, not a state; the station chain's gates as posteriors |
| `2026-10-segment-emissions.md` | built behind a harness flag; three arms, not at the gate | Correlated evidence: heart rate per segment, fix presence as a chain, fitted net displacement — the per-minute independence the hand-set numbers compensated for |
| `2026-10-station-states.md` | S1 refuted (three arms) | Decoder step 2: platform states per station; the 22-journey gap to the cutover, measured; why S1 failed |
| `2026-07-continuity-c4.md` | C4.0–C4.3 live; C4.4 open | Cross-segment continuity (#224): the acceptance suite (#327), the cadence-null emission hole, the journey-authority flip |
| `2026-07-soft-venue-attribution.md` | P0 shipped; P1 truth-neutral, unshipped | The venue-naming lead (#325 owns the blocker): weight, don't filter — posterior-weighted attribution with an `other` component |
| `2026-07-venue-measurement-model.md` | V0 shipped; V1 refuted by V0 | Venues as extents, the sensor's lie learned. Read "What V0 measured" before acting on it |
| `2026-06-magnetic-focus-places.md` | shipped; Phase 3 deferred | Place attribution as a stateful pull from focus_places. Phase 3 (magnet on unmined locations) remains |
| `2026-06-presence-continuity.md` | Phases 1 & 3 shipped; Phase 4 pending | Established stays persist across sparse-data days via `presence_log`; Phase 4 retires sleep inheritance |
| `2026-07-verified-core-lean.md` | port finished (#975) | The argument for the Lean core. Kept because the HSMM modules cite its reasoning; the seam is `docs/design/lean-and-rust.md` |
| `2026-07-osm-into-lean.md` | superseded by the ask protocol (#1709) | Kept for the buffer-sizing and line-metric measurements the code cites |

Retired on 2026-09-25, their durable parts folded into `docs/design/`: the Lean
port roadmap and the deterministic-fixtures design (the port is finished, the
fixtures are the corpus), the Google Health migration
(`docs/design/google-health.md`), and the learned-emissions pipeline
(`probabilistic-principles.md`, the to-add list). Git history has the text.

Shipped work that used to have a proposal here now lives in
`docs/design/` — the HSMM/joint-sequence decode shell, the
generator/scorer split, and the route-aware retirement are in
`probabilistic-principles.md`; the three-tier `ts_utc` schema is in
`timezone.md`; conflated-place splitting and the focus-place
weighting lessons are in `overview.md`; the pedestrian smoother and
the `smoothed` geometry kind are in `episode-geometry.md`. The earlier
2025 model docs were retired with the monorepo split (2026-07-05) and
live only in git history — there is no `docs/archive/` in this repo.

**Read `docs/design/probabilistic-principles.md` before adding new
factors, tuning parameters, or proposing alternatives.** It is the
contract behind these proposals: the philosophy (probabilistic
constraint solver, not heuristic stack), the rules (no hard
constraints in *scoring* — they belong in the *generator*; graduated
probabilities; offline precompute; do it right, not MVP-shortcut), and
the current factor library.

Rail-snap shipped 2026-05-18 (station-anchored, offline-precomputed) — its proposal was retired into `docs/design/rail-snap.md`.
