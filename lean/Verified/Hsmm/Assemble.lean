import Verified.Hsmm.Assembly
import Verified.Hsmm.EmissionFull
import Verified.Hsmm.RouteModel
import Verified.Hsmm.TrainCandidates
import Verified.Hsmm.StateSpace
import Verified.Hsmm.SegmentEmission
import Verified.Hsmm.Leap
/-!
# Model orchestration

Bundles the resolved per-day context (observation tensor, state space, route
model, coverage, place maps, duration fits, flags, continuity) and produces the
five per-cell callbacks `emitAt`/`entryAt`/`initAt`/`transAt`/`durAt` from the
factor kernels.

The callbacks add no arithmetic, only lookups feeding already pinned composed
callbacks, so the guards here check that each pulls the right row, state,
coverage verdict and place. Not yet ported: the `placeNearLine` transition
hard-zero, learned emissions, per-place HR. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Hsmm.Assemble

open Verified.Hsmm.FloatScore (negInf)
open Verified.Hsmm.Emissions (Mode State)
open Verified.Hsmm.Observation (ObsRow Fix)
open Verified.Hsmm.Duration (GammaFit)
open Verified.Hsmm.RouteModel (RouteGraphModel LineEdge)
open Verified.Hsmm.StateSpace (FocusPlaceRef buildStateSpace)

/-- `KNOWN_LINES` — the served state space's train lines. -/
def KNOWN_LINES : List String :=
  ["Metropolitan Line", "Jubilee Line", "Victoria Line", "Piccadilly Line", "Bakerloo Line",
   "Northern Line", "Circle Line", "Hammersmith & City Line", "District Line", "Central Line",
   "Elizabeth Line"]

/-- `BASELINE_DURATION_FITS` — per-mode moments-matched Gamma fits. -/
def baselineFit : Mode → GammaFit
  | .stationary => ⟨0.85, 0.0043, 132⟩
  | .walking    => ⟨1.07, 0.034, 60⟩
  | .cycling    => ⟨1.0, 0.05, 0⟩
  | .driving    => ⟨0.42, 0.008, 24⟩
  | .train      => ⟨1.74, 0.053, 24⟩
  | .plane      => ⟨1.0, 0.011, 0⟩
  | .unknown    => ⟨0.45, 0.0034, 15⟩

/-- What a staying minute would pay of the way across the gap it lies in
    (`Geometric.gapTerm`), and where the day has fixes. -/
structure StayGaps where
  /-- `[t]`: those shares summed before minute `t`. -/
  share : FloatArray := FloatArray.empty
  /-- `[t]`: the first minute from `t` on with a fix, the day's end for none. -/
  nextLit : Array Nat := #[]
  /-- `[t]`: the minutes up to and with the last fix by minute `t`; 0 for none. -/
  litTo : Array Nat := #[]
  deriving Inhabited

/-- Everything `buildHsmmModel` resolves once per day, bundled: the observation
    tensor + state space, the route-graph model and its derived views, the
    train-generator coverage map, the place priors, and the C4 flags. -/
structure ModelContext where
  obs : Array ObsRow
  states : Array State
  model : RouteGraphModel
  modeledLines : List String
  edgesByLine : Std.HashMap String (List LineEdge)
  placeCoords : Std.HashMap Int (Float × Float)
  hourProfiles : Std.HashMap Int (Array Float)
  visitWeights : Std.HashMap Int Float
  nPlaces : Nat
  coverage : Std.HashMap Int (List String)
  placeNearLine : Std.HashSet String
  continuity : Option Continuity.ContinuityContext
  stepPref : Array Float
  /-- Per minute, what the line-proximity term asks of the graph
      (`RouteModel.minuteLines`) — computed once per minute, not per state. -/
  minuteLines : Array RouteModel.MinuteLines := #[]
  /-- The emission parameters per mode: the shipped table unless a request
      carries a fitted one (`flags.fittedPriors`, the harness's arm). -/
  priors : Mode → Emissions.ModePrior := Emissions.modePriors
  /-- The duration Gamma per mode, likewise. -/
  fits : Mode → GammaFit := baselineFit
  /-- The day is in progress and `obs` ends at its last observation: the
      segment at its end is still under way (`durPriorOpen`). -/
  openEnd : Bool := false
  /-- The mainline's duration (`unknown_rail`), when fitted apart from the
      named lines': a TGV and a Tube hop are not one length distribution. -/
  mainlineFit : Option GammaFit := none
  /-- The platform wait's duration, the journey's wait legs (`WAIT_MARK`). -/
  waitFit : Option GammaFit := none
  /-- The wait's duration floor, minutes: below it the leg is impossible (the
      narrator folds a shorter pause into the walk). -/
  waitMin : Float := Duration.minDurationByMode .stationary
  /-- Per-family weights (`EmissionFull.TermWeights`), all `1` when shipped. -/
  weights : EmissionFull.TermWeights := {}
  /-- `SegmentEmission`'s terms (heart rate per segment, fix presence as a
      chain, net displacement, the speed of each pair of fixes), from the
      decoder record's `segEmission`. -/
  segEm : SegmentEmission.Prepared
  segPref : SegmentEmission.Prefix := default
  /-- The listed places in local metres (`SegmentEmission.placesLocal`), the
      centres of the unlisted place's prior (`unlistedCentre`). -/
  placePrior : Array (Float × Float) := #[]
  /-- The transition weight: the shipped uniform split unless the harness
      carries a fitted mode matrix (`Transitions.fittedWeight`). -/
  transWeight : State → State → Float := Transitions.transitionWeight
  /-- Per minute, the best train state's line-proximity term: `LineProximity`
      ranks a train's lines and says nothing about train against other modes. -/
  lineProxBest : Array Float := #[]
  /-- Per source state, `log` of the stay states it may move to: a transition
      into a stay gives that back, so the place is chosen by the entry prior
      alone and not also by the even split. -/
  stayEntryLog : Array Float := #[]
  /-- The same for the train states, under `SegmentEmission.Params.trainLine`:
      the line is chosen by the entry alone. -/
  trainEntryLog : Array Float := #[]
  /-- Per state, the prefix sums over minute pairs `(t, t+1)` of the pair's
      speed score under the state (`pairTables`): entry `i` sums
      the pairs before `i`. -/
  pairPref : Array (Array Float) := #[]
  /-- Per minute `t`, the score of pair `(t, t+1)` across a boundary. -/
  pairBoundary : Array Float := #[]
  /-- The same where a ride ends (`SegmentEmission.RidePair`); empty without. -/
  pairOff : Array Float := #[]
  /-- The same across a platform wait's end (`SegmentEmission.Platform.leaving`). -/
  pairLeaving : Array Float := #[]
  /-- Per place, its count of visits (stay beginnings), when the request
      carries them. -/
  visitCounts : Std.HashMap Int Float := {}
  /-- Per local hour, `log P(place | a stay begins)` for each place and for a
      place not on the list (`entryCountsTable`); empty without the arm. -/
  entryTable : Array (Std.HashMap Int Float × Float) := #[]
  /-- Per stay segment `(d, e)` at `(d − 1) · T + e`, what moving about inside
      the place adds to its all-still reading (`stayMoveTable`); empty without
      `stayMove`. -/
  stayMoveCorr : FloatArray := FloatArray.empty
  /-- The day's gaps as its stays pay for them (`stayGapAt`, `JourneyBuild.besideDark`). -/
  stayGaps : StayGaps := {}
  /-- How the day before ended, where it is known (`initAt`). -/
  before : Option Observation.DayBefore := none
  /-- How often his rides ended where (`RideAhead`): board, alight, rides. -/
  rideEnds : Array (String × String × Float) := #[]
/-- The journey's wait state: stationary, no place, this in `lineName`. A leg
    of the journey state only; the outer trellis never holds it. -/
def WAIT_MARK : String := "wait"

/-- The longest segment the HSMM considers, in minutes: the trellis's `maxD`.
The only copy; the Rust request omits it. Four hours: a workday stay fits in one
segment, and the duration axis stays affordable at S ≈ 160. -/
def DEFAULT_MAX_DURATION : Nat := 240

/-- A segment does not continue into itself: the duration prior alone owns a
    segment's length, so the self-loop holds no mass and the cross mass is all
    of it. -/
def NO_SELF_LOOP : Float := negInf

/-- Assemble the resolved context from parsed inputs (mirrors `buildHsmmModel`'s
    map construction). `places` carry coords/profiles/dwell; the visit weight is
    dwell-normalised (`1/nPlaces` when total dwell is 0). -/
def buildContext (obs : Array ObsRow) (model : RouteGraphModel)
    (places : List (FocusPlaceRef × Float × Float × Option (Array Float) × Float))
    (coverage : Std.HashMap Int (List String)) (placeNearLine : Std.HashSet String)
    (continuity : Option Continuity.ContinuityContext)
    (segEm : SegmentEmission.Params) : ModelContext :=
  -- A line is a state only where the day's route graph has its track: abroad
  -- a London line had no evidence against it and named a TGV (10-01).
  let lines := KNOWN_LINES.filter (RouteModel.linesInGraph model).contains
  let totalDwell := places.foldl (fun a (_, _, _, _, dwell) => a + dwell) 0.0
  let nPlaces := places.length
  let placeCoords := places.foldl (fun m (p, lat, lon, _, _) => m.insert p.id (lat, lon))
    ({} : Std.HashMap Int (Float × Float))
  let hourProfiles := places.foldl (fun m (p, _, _, prof, _) =>
    match prof with | some pr => m.insert p.id pr | none => m)
    ({} : Std.HashMap Int (Array Float))
  let visitWeights := places.foldl (fun m (p, _, _, _, dwell) =>
    m.insert p.id (if totalDwell > 0 then dwell / totalDwell else 1.0 / nPlaces.toFloat))
    ({} : Std.HashMap Int Float)
  { obs
    states := (buildStateSpace (places.map (·.1)) lines
      ++ [(⟨.train, none, some Emissions.UNKNOWN_METRO⟩ : State)]
      -- The journey states (`segEm.journey`): mode `unknown`, which no other
      -- state wears. One for a journey of any length within the bound, and two
      -- that last exactly the bound (`isFullJourney`): only those continue
      -- into another journey, so a journey longer than the bound decodes as
      -- several back to back and a shorter one never does (two of them: the
      -- trellis never continues a state into itself).
      ++ (if segEm.journey.isSome then
            [(⟨.unknown, none, none⟩ : State), (⟨.unknown, none, some "full"⟩ : State),
             (⟨.unknown, none, some "full-second"⟩ : State)] else [])
      ++ (if segEm.journey.any (·.wait) then [(⟨.stationary, none, some WAIT_MARK⟩ : State)] else [])).toArray
    model
    modeledLines := RouteModel.linesInGraph model
    edgesByLine := RouteModel.buildEdgesByLine model
    placeCoords, hourProfiles, visitWeights, nPlaces, coverage, placeNearLine, continuity
    segEm := SegmentEmission.prepare segEm obs.size
    stepPref := SegmentEvidence.stepPrefix obs
    minuteLines := obs.map (RouteModel.minuteLines model) }

/-- Whether the train generator vouches a ride at `ts`. -/
private def coveredAt (c : ModelContext) (ts : Int) : Bool := TrainCandidates.isCovered c.coverage ts

private def SEG_ZERO : Float := 0

/-- The median reported accuracy of a fix on the narrated days (10 m), for a
    fix that carries none. -/
def ACCURACY_DEFAULT_M : Float := 10

private def KMH_PER_MS : Float := 3.6
private def MIN_ONE : Float := 1
/-- Likelier carried than on foot. -/
private def CARRIED : Float := 0.5
private def SECONDS_PER_MINUTE_F : Float := 60

/-- A span's speed `v` (km/h, squared GPS noise `noise`) under a mode's prior:
    the moving Gaussian with the noise in quadrature, beside a standstill
    component for a vehicle that stops (`ModePrior.stopShare`). -/
def spanScore (prior : Emissions.ModePrior) (v noise : Float) : Float :=
  let extra := noise
  let sd := Float.sqrt (prior.speedStd * prior.speedStd + extra)
  let moving := FloatScore.logNormalPdf v prior.speedMean sd
  if prior.stopShare > SEG_ZERO then
    let stopped := FloatScore.logNormalPdf v SEG_ZERO
      (Float.sqrt (prior.stopStd * prior.stopStd + extra))
    let mx := max moving stopped
    mx + Float.log (prior.stopShare * Float.exp (stopped - mx)
      + (MIN_ONE - prior.stopShare) * Float.exp (moving - mx))
  else moving

/-- A driving prior on a road of known limit: the moving speed about the
    fitted share of the limit (`SegmentEmission.DrivingLimit`). Unchanged
    without the fit or the limit. -/
def onRoad (prior : Emissions.ModePrior) (dl : Option SegmentEmission.DrivingLimit)
    (limitKmh : Option Float) : Emissions.ModePrior :=
  match dl, limitKmh with
  | some d, some l => { prior with speedMean := d.mean * l, speedStd := d.sd * l }
  | _, _ => prior

-- 100 km/h is a motorway's ordinary minute and no car's on a 30 mph street.
#guard spanScore (onRoad (Emissions.modePriors .driving) (some ⟨0.8, 0.25⟩) (some 100)) 100 0
  > spanScore (onRoad (Emissions.modePriors .driving) (some ⟨0.8, 0.25⟩) (some 48)) 100 0 + 5
-- Without a limit or without the fit the prior is the mode's own.
#guard (onRoad (Emissions.modePriors .driving) (some ⟨0.8, 0.25⟩) none).speedMean == (Emissions.modePriors .driving).speedMean
#guard (onRoad (Emissions.modePriors .driving) none (some 100)).speedMean == (Emissions.modePriors .driving).speedMean

/-- The one-minute span between minute `t` and `t + 1`, both lit:
    `(km/h, (km/h)² noise)`. -/
def pairSpan (obs : Array ObsRow) (t : Nat) : Option (Float × Float) := do
  let a ← (obs[t]?).bind (·.gps)
  let b ← (obs[t + 1]?).bind (·.gps)
  let perS := KMH_PER_MS / (MIN_ONE * SECONDS_PER_MINUTE_F)
  let ea := a.accuracyM.getD ACCURACY_DEFAULT_M
  let eb := b.accuracyM.getD ACCURACY_DEFAULT_M
  pure (FloatScore.haversineMeters a.lat a.lon b.lat b.lon * perS,
    (ea * ea + eb * eb) * perS * perS)

/-- A boundary pair of `v` km/h: exponential of mean `m`, a share `e` uniform
    over 0–`uMaxKmh`. -/
def boundaryScore (c : ModelContext) (v m e : Float) : Float :=
  c.weights.base * Float.log ((MIN_ONE - e) * Float.exp (SEG_ZERO - v / m) / m + e / c.segEm.p.uMaxKmh)

/-- A pair of `v` km/h into a ride, a share `fast` of them the train's. -/
def intoRideScore (c : ModelContext) (r : SegmentEmission.RidePair) (fast v : Float) : Float :=
  let exp := fun (m : Float) => Float.exp (SEG_ZERO - v / m) / m
  c.weights.base * Float.log ((MIN_ONE - fast) * exp r.onSlowKmh + fast * exp r.onFastKmh)

/-- How a known line's train carries him from one minute to the next: it stands or crawls
    (exponential, km/h), four times in ten after a minute it did, once in nine after one
    it ran, else it runs (normal, wider by the noise of its fixes); one pair in three
    hundred is a stray fix's. By likelihood on 1,182 pairs of minutes inside the narrated
    rides, 0.25 nats a pair better held out than one normal beside a dead stop. -/
def TRAIN_CRAWL_KMH : Float := 2.6
def TRAIN_RUN_KMH : Float := 57.4
def TRAIN_RUN_SD_KMH : Float := 23.3
def TRAIN_STRAY : Float := 0.003
def TRAIN_SLOW : Float := 0.2
def TRAIN_SLOW_AFTER_SLOW : Float := 0.4
def TRAIN_SLOW_AFTER_RUN : Float := 0.11

/-- The prefix sums of a train's pairs under that law; a pair without a fix on both
    sides says nothing, and the one after it knows of none before. -/
def trainPairs (weight maxKmh : Float) (spans : Array (Option (Float × Float))) : Array Float :=
  (spans.foldl (fun ((acc, slow?) : Array Float × Option Float) sp => match sp with
    | none => (acc.push acc.back!, none)
    | some (v, noise) =>
      let crawls := Float.exp (SEG_ZERO - v / TRAIN_CRAWL_KMH) / TRAIN_CRAWL_KMH
      let runs := Float.exp (FloatScore.logNormalPdf v TRAIN_RUN_KMH
        (Float.sqrt (TRAIN_RUN_SD_KMH * TRAIN_RUN_SD_KMH + noise)))
      let slow := match slow? with
        | some s => s * TRAIN_SLOW_AFTER_SLOW + (MIN_ONE - s) * TRAIN_SLOW_AFTER_RUN
        | none => TRAIN_SLOW
      let base := TRAIN_SLOW * crawls + (MIN_ONE - TRAIN_SLOW) * runs
      let own := slow * crawls + (MIN_ONE - slow) * runs
      (acc.push (acc.back! + weight * Float.log ((MIN_ONE - TRAIN_STRAY) * own + TRAIN_STRAY / maxKmh)),
        some (if base > SEG_ZERO then TRAIN_SLOW * crawls / base else SEG_ZERO))) (#[SEG_ZERO], none)).1

-- A train that has stood a minute goes on standing for less than it began to for, and
-- a minute without a fix ends what is known of the one before.
#guard
  let xs := trainPairs 1 300 #[some (60, 0), some (0, 0), some (0, 0), none, some (0, 0)]
  let d := fun (i : Nat) => xs[i + 1]! - xs[i]!
  d 1 < d 4 && d 4 < d 2 && d 3 == 0

/-- What a pair of minutes no walk holds costs one (`Leap.into`): more than any reading, and
    finite, as the pairs are summed. -/
def NO_WALK : Float := -10000

/-- The pair tables: per state, prefix sums of each pair's score (with the
    mode's outlier share; a line's train by `trainPairs`; on foot no leap); per minute, its cross-boundary pair's score,
    exponential at `pairBoundaryMeanKmh`, else uniform over 0–`uMaxKmh`; the
    same where a ride ends (`ridePair`), and where a platform wait does. -/
def pairTables (c : ModelContext) : Array (Array Float) × Array Float × Array Float × Array Float :=
  let q := c.segEm
  let spans := (Array.range c.obs.size).map (pairSpan c.obs)
  let leapInto := Leap.into c.obs
  let pref := c.states.map fun st =>
    if st.mode == .train && st.lineName.any (!Emissions.isPlaceholderLine ·) then trainPairs c.weights.base q.p.uMaxKmh spans else
    let prior := Emissions.priorOf c.priors st
    let limited := if st.mode == .driving then q.p.drivingLimit else none
    (Array.range spans.size).foldl (fun acc t =>
      let x := if st.mode == .walking && (leapInto[t + 1]?).getD false then NO_WALK else match spans[t]! with
        | some (v, noise) =>
          let g := spanScore (onRoad prior limited ((c.obs[t]?).bind (·.roadMaxKmh))) v noise
          c.weights.base * (g + SegmentEmission.speedRobust q.p st.mode g)
        | none => SEG_ZERO
      acc.push (acc.back! + x)) #[SEG_ZERO]
  let bound := spans.map fun sp =>
    match sp, q.p.pairBoundaryMeanKmh with
    | some (v, _), some m => boundaryScore c v m (q.p.pairBoundaryEps.getD SEG_ZERO)
    | some _, none => c.weights.base * (SEG_ZERO - Float.log q.p.uMaxKmh)
    | none, _ => SEG_ZERO
  let off := match q.p.ridePair with
    | none => #[]
    | some r => spans.map fun sp => match sp with
      | some (v, _) => boundaryScore c v r.offMeanKmh r.offEps
      | none => SEG_ZERO
  let leaving := match q.p.ridePair, q.p.journey.bind (·.platform) with
    | some r, some p => spans.map fun sp => match sp with
      | some (v, _) => intoRideScore c r p.leaving v
      | none => SEG_ZERO
    | _, _ => #[]
  (pref, bound, off, leaving)

/-- Whether a state is the platform wait. -/
def isWait (x : State) : Bool := x.lineName == some WAIT_MARK
/-- A place the outer model stays at: no platform wait, which is a journey's leg. -/
@[inline] def isStay (x : State) : Bool := x.mode == .stationary && !isWait x

/-- The law of a platform wait's minutes, for its state. -/
def platformOf (c : ModelContext) (x : State) : Option SegmentEmission.Platform :=
  if isWait x then c.segEm.p.journey.bind (·.platform) else none

/-- The pair across the end of a segment of `x` whose last minute is `i`. -/
def boundaryAt (c : ModelContext) (x : State) (i : Nat) : Float :=
  let pairs := if x.mode == .train && !c.pairOff.isEmpty then c.pairOff
    else if isWait x && !c.pairLeaving.isEmpty then c.pairLeaving else c.pairBoundary
  (pairs[i]?).getD SEG_ZERO

/-- What a ride straight after a walk, its first minute `t`, adds to the pair
    across the walk's end: that pair is one into a ride (`ridePair`). -/
def boardingPairAt (c : ModelContext) (t : Nat) : Float :=
  match c.segEm.p.ridePair, (if t == 0 then none else pairSpan c.obs (t - 1)) with
  | some r, some (v, _) => intoRideScore c r r.onFastShare v - (c.pairBoundary[t - 1]?).getD SEG_ZERO
  | _, _ => SEG_ZERO

/-- `P(the speed is not his own | on foot)`: the walk's outlier share against
    its pace, as `SegmentEmission.speedRobust` mixes them. -/
def carriedShare (p : SegmentEmission.Params) (walk : Emissions.ModePrior) (v : Float) : Float :=
  let eps := ((p.speedEps.find? (·.1 == .walking)).map (·.2)).getD SEG_ZERO
  let other := eps / p.uMaxKmh
  let own := (MIN_ONE - eps) * Float.exp (FloatScore.logNormalPdf v walk.speedMean walk.speedStd)
  if own + other > SEG_ZERO then other / (own + other) else SEG_ZERO

private def FOOT : State := ⟨.walking, none, none⟩

/-- How far (m) a step carries him as the crow flies, the mean over the recorded walks. -/
def STEP_NET_M : Float := 0.6
/-- Steps a minute at or above which a minute is walked, not pottered through. -/
def WALKED_SPM : Float := 60
/-- The fastest the lines' trains run (m/s). -/
def TRAIN_TOP_MS : Float := 25

/-- The minutes he walked between two fixes, minute `own` left out, and the way (m)
    their steps carried him. -/
def walkedBetween (c : ModelContext) (a b : Observation.Fix) (own : Nat) : Float × Float :=
  let at_ := fun (ts : Int) => (Int.fdiv (ts - ((c.obs[0]?).map (·.ts)).getD ts) Observation.SECONDS_PER_MINUTE).toNat
  (List.range (at_ b.ts - at_ a.ts - 1)).foldl (fun (n, m) i =>
    let t := at_ a.ts + 1 + i
    let k := ((c.obs[t]?).bind (·.cadence)).getD SEG_ZERO
    if t == own || k < WALKED_SPM then (n, m) else (n + MIN_ONE, m + k * STEP_NET_M)) (SEG_ZERO, SEG_ZERO)

/-- `P(he was carried from minute t to the next)`, as minute `own`'s steps ask it: with
    a fix in both, that the way is not at his own pace; within a gap, that the gap's is
    not, as far as a train at its mean speed leaves no minute of it to spare: steps in the
    dark are a change of trains wherever there was time for one. What he walked in the
    gap's other minutes gave a train no time, so it is asked of the rest alone too, unless
    that is faster than the lines' trains run: such a rest is a stray fix's. -/
def carriedBetween (c : ModelContext) (t own : Nat) : Float :=
  let share := carriedShare c.segEm.p (Emissions.priorOf c.priors FOOT)
  match pairSpan c.obs t with
  | some (v, _) => share v
  | none => match (c.obs[t]?).bind (·.prevGpsFix), (c.obs[t + 1]?).bind (·.nextGpsFix) with
    | some a, some b =>
      if b.ts ≤ a.ts then SEG_ZERO else
      let seconds := Float.ofInt (b.ts - a.ts)
      let wayM := FloatScore.haversineMeters a.lat a.lon b.lat b.lon
      let carried := fun (v seconds : Float) =>
        let spare := seconds / SECONDS_PER_MINUTE_F * (MIN_ONE - v / (c.priors .train).speedMean)
        share v * max SEG_ZERO (MIN_ONE - max SEG_ZERO spare)
      let all := carried (wayM / seconds * KMH_PER_MS) seconds
      let (walked, onFoot) := walkedBetween c a b own
      let rest := seconds - walked * SECONDS_PER_MINUTE_F
      if walked == SEG_ZERO || rest ≤ SEG_ZERO then all else
      let v := max SEG_ZERO (wayM - onFoot) / rest * KMH_PER_MS
      if v > TRAIN_TOP_MS * KMH_PER_MS then all else max all (carried v rest)
    | _, _ => SEG_ZERO

/-- How surely he was carried into a minute, and out of it. -/
abbrev Carried := Float × Float

def carriedAt (c : ModelContext) (t : Nat) : Carried :=
  (if t == 0 then SEG_ZERO else carriedBetween c (t - 1) t, carriedBetween c t t)

/-- Whether the way from minute `t` to the next is faster than he walks. -/
def carriedOn (c : ModelContext) (t : Nat) : Bool :=
  match pairSpan c.obs t with
  | some (v, _) => carriedShare c.segEm.p (Emissions.priorOf c.priors FOOT) v > CARRIED
  | none => false

/-- A train minute's steps (`SegmentEmission.Aboard`): carried into it and out
    of it they are steps aboard, carried off in it the few of a passenger as
    the train leaves; arriving or standing the mode's prior stays. -/
def trainSteps (a : SegmentEmission.Aboard) (prior : Emissions.ModePrior) (carried : Carried)
    (steps : Float) : Float :=
  let (into, out) := carried
  let through := into * out
  let off := out * (MIN_ONE - into)
  Float.log ((MIN_ONE - out) * Float.exp (Emissions.logCadencePdf steps prior)
    + through * a.through.pdf steps + off * a.off.pdf steps)

/-- A drive's minute: carried through it the steps are a passenger's, else the
    mode's prior stays. -/
def driveSteps (law : SegmentEmission.Steps) (prior : Emissions.ModePrior) (carried : Carried)
    (steps : Float) : Float :=
  let through := carried.1 * carried.2
  Float.log ((MIN_ONE - through) * Float.exp (Emissions.logCadencePdf steps prior)
    + through * law.pdf steps)

/-- A minute's steps under a state: the mode's prior, a ride's by how much of
    the minute he was carried (`trainSteps`, `driveSteps`). -/
def stepsTerm (q : SegmentEmission.Prepared) (c : ModelContext) (st : State) (o : ObsRow)
    (carried : Carried) : Float :=
  match o.cadence with
  | none => SEG_ZERO
  | some k =>
    let prior := Emissions.priorOf c.priors st
    match st.mode, q.p.aboard with
    | .train, some a => trainSteps a prior carried k
    | .driving, some { driving := some law, .. } => driveSteps law prior carried k
    | _, _ => Emissions.logCadencePdf k prior

/-- What minute `t`'s steps add where a ride begins in it: as far as he is
    carried into it he boarded in it, and they are a boarding's
    (`SegmentEmission.Aboard.boarding`). -/
def boardingStepsAt (c : ModelContext) (t : Nat) : Float :=
  match c.segEm.p.aboard, (c.segEm.p.aboard.bind (·.boarding)), (c.obs[t]?).bind (·.cadence) with
  | some a, some b, some k =>
    let carried := carriedAt c t
    let into := carried.1
    let ride := trainSteps a (c.priors .train) carried k
    c.weights.base * (Float.log (into * b.pdf k + (MIN_ONE - into) * Float.exp ride) - ride)
  | _, _, _ => SEG_ZERO

/-- What minute `t`'s steps add where a platform wait begins in it: they are an
    arrival's (`SegmentEmission.Platform.arrival`), not a stay's. -/
def arrivalStepsAt (c : ModelContext) (t : Nat) : Float :=
  match c.segEm.p.journey.bind (·.platform), (c.obs[t]?).bind (·.cadence) with
  | some p, some k => c.weights.base * (Float.log (p.arrival.pdf k)
      - Emissions.logCadencePdf k (c.priors .stationary))
  | _, _ => SEG_ZERO

/-- The base emission terms a minute keeps under `SegmentEmission`: cadence,
    the bed, a listed place's distance, a fitless mode's presence, heart rate and
    speed, and a fixless minute's speed. The segment scores the rest. `carried`
    (`carriedAt`) is read by a ride's steps alone. -/
def segBaseAt (q : SegmentEmission.Prepared) (c : ModelContext) (st : State) (o : ObsRow)
    (carried : Carried) : Float :=
  let thin := EmissionFull.toThin o
  let prior := Emissions.priorOf c.priors st
  let fitted := q.p.byMode.any (·.1 == st.mode)
  let presence := if fitted then SEG_ZERO else FloatScore.logBernoulli o.gps.isSome prior.gpsPresentProb
  let keepHr := if o.inBed then q.p.asleep.isNone else !fitted
  let hr := if keepHr then Emissions.hrTerm st thin prior else SEG_ZERO
  let speed := if o.gps.isSome && fitted then SEG_ZERO else Emissions.speedTerm st thin prior
  let cad := stepsTerm q c st o carried
  let bed := if o.inBed then Float.log (Emissions.inBedProbByMode st.mode) else SEG_ZERO
  let placeCoord := match st.placeId with | some pid => c.placeCoords.get? pid | none => none
  let centred := st.placeId.isNone && q.p.unlistedCentre.isSome
  let place := if st.mode == .stationary && centred then SEG_ZERO
    else Emissions.placeTerm st thin placeCoord
  presence + speed + hr + cad + bed + place

/-- What `SegmentEmission` adds per minute: the fix chain's class given the
    minute before (a train's `TrainRail` minute when fitted, a platform wait's
    own chain), and a train's
    best line-proximity rank. -/
def segMinuteAt (q : SegmentEmission.Prepared) (c : ModelContext) (t : Nat) (st : State)
    (o : ObsRow) : Float :=
  let prev := if t == 0 then none else c.obs[t - 1]?
  let chain := match st.mode, q.p.trainRail, platformOf c st with
    | .train, some tr, _ => SegmentEmission.trainRailMinute tr o prev
    | _, _, some p => SegmentEmission.chainMinute p.chain (SegmentEmission.obsClass o)
        (prev.map SegmentEmission.obsClass)
    | _, _, none => (SegmentEmission.obsMinute q.p st.mode (SegmentEmission.obsClass o)
        (prev.map SegmentEmission.obsClass)).getD SEG_ZERO
  let rank :=
    if st.mode == .train then
      -c.weights.lineProximity * (c.lineProxBest[t]?).getD SEG_ZERO
    else SEG_ZERO
  chain + rank

/-- `emission(s, obs[t])` — the full composed emission. Coverage does not reach
    it: the per-minute line factors stay live on a generator-covered minute;
    see `EmissionFull`. With `gap := false` a dark minute's share of its gap
    (`Geometric.gapTerm`) is left out, as a stay's is: its segment has it (`stayGapAt`). -/
def emitAt (c : ModelContext) (t s : Nat) (gap : Bool := true) : Float :=
  -- A minute or state off the model is impossible, hence `−∞` — the tensors
  -- are built over exactly `obs.size × states.size`, so it is never asked.
  match c.obs[t]?, c.states[s]? with
  | some o, some st =>
    -- A journey's minutes are scored by its legs (`Journey`).
    if st.mode == .unknown then SEG_ZERO else
    let minute := c.minuteLines.getD t (RouteModel.minuteLines c.model o)
    let rides := st.mode == .train || st.mode == .driving
    let carried : Carried := if rides && c.segEm.p.aboard.isSome then carriedAt c t else (SEG_ZERO, SEG_ZERO)
    let w := if gap && !(isStay st && c.stayGaps.litTo.size != 0) then c.weights else { c.weights with gap := SEG_ZERO }
    c.weights.base * segBaseAt c.segEm c st o carried
      + EmissionFull.emissionRestWith c.modeledLines minute c.placeCoords c.continuity
          st o c.priors w
      + segMinuteAt c.segEm c t st o
  | _, _ => negInf

private def SEG_ONE : Float := 1
/-- A flat hour profile, for a place without one. -/
private def UNIFORM_HOUR : Float := 1 / 24
private def HOURS : Nat := 24

/-- A place's share of hour `h` from its profile (dwell by hour, normalised to
    sum to one), flat when it has none. -/
private def hourShare (profiles : Std.HashMap Int (Array Float)) (p : Int) (h : Nat) : Float :=
  match profiles.get? p with
  | some pr =>
    if pr.size != HOURS then UNIFORM_HOUR else
    let tot := pr.foldl (· + ·) SEG_ZERO
    if tot > SEG_ZERO then pr.getD h SEG_ZERO / tot else UNIFORM_HOUR
  | none => UNIFORM_HOUR

/-- `P(place | a stay begins at hour h)` from visit counts with pseudo-counts
    `alpha` (place) and `beta` (hour): share `(n_p + α) / (V + α·(K + 1))`,
    hour `(n_p·prof_p[h] + β·g[h]) / (n_p + β)` with `g` the pooled hour
    profile, and an unlisted place `α / (V + α·(K + 1)) · g[h]` or `newShare`.
    Per hour, each place's log probability and the unlisted one's. -/
def entryCountsTable (places : List Int) (visits : Std.HashMap Int Float)
    (profiles : Std.HashMap Int (Array Float)) (alpha beta : Float)
    (newShare : Option Float := none) :
    Array (Std.HashMap Int Float × Float) :=
  let v := places.foldl (fun a p => a + visits.getD p SEG_ZERO) SEG_ZERO
  let k := Verified.FloatConst.natToFloat places.length
  (Array.range HOURS).map fun h =>
    let g := if v > SEG_ZERO
      then places.foldl (fun a p => a + visits.getD p SEG_ZERO * hourShare profiles p h) SEG_ZERO / v
      else UNIFORM_HOUR
    let w := places.map fun p =>
      let n := visits.getD p SEG_ZERO
      (p, (n + alpha) / (v + alpha * (k + SEG_ONE)) * ((n * hourShare profiles p h + beta * g) / (n + beta)))
    -- The unlisted place's mass: the Dirichlet's `α / (V + α(K+1))`, or a
    -- measured share of stays at no listed place (`newShare`), the listed
    -- places sharing the rest.
    let known := w.foldl (fun a (_, x) => a + x) SEG_ZERO
    let unk := match newShare with
      | some p => if p < SEG_ONE then known * p / (SEG_ONE - p) else known
      | none => alpha / (v + alpha * (k + SEG_ONE)) * g
    let tot := known + unk
    (w.foldl (fun m (p, x) => m.insert p (Float.log (x / tot))) {}, Float.log (unk / tot))

/-- The counts model's entry for a stay at hour `h`, when the table is built. -/
def entryCountsAt (c : ModelContext) (st : State) (h : Nat) : Option Float :=
  match c.entryTable[h]? with
  | some (m, unk) => some (match st.placeId with | some pid => m.getD pid unk | none => unk)
  | none => none

/-- The train generator's entry for a train starting at `ts`: `log q` for a
    line it vouches there, the rest sharing `1 − q`, `1/n` each where it vouches
    none, plus the coverage term. -/
def trainLineLog (c : ModelContext) (tl : SegmentEmission.TrainLine) (covered : Bool) (ts : Int)
    (st : State) : Float :=
  let q := tl.vouchedShare
  let trains := c.states.filter (·.mode == .train)
  let n := Verified.FloatConst.natToFloat trains.size
  let vouched := TrainCandidates.linesAt c.coverage ts
  let isV := fun (x : State) => x.lineName.any vouched.contains
  let v := Verified.FloatConst.natToFloat (trains.filter isV).size
  let line :=
    if !covered || v == 0 || v == n then -Float.log n
    else if isV st then Float.log q else Float.log ((1 - q) / (n - v))
  line + if covered then tl.covered else tl.uncovered

/-- `entry(s, obs[t])` — the base entry prior, or a train's generator entry
    (`trainLineLog`), with the hour profile / visit weight / coverage verdict
    resolved for the state. -/
def entryAt (c : ModelContext) (t s : Nat) : Float :=
  match c.obs[t]?, c.states[s]? with
  | none, _ | _, none => negInf
  | some o, some st =>
  if st.mode == .unknown then SEG_ZERO else
  -- The wait's station is the ride's: the ride's entry prices the journey
  -- from it, once. A stay's entry (the share of stays at no listed place)
  -- is fitted on visits, a population the platform is not in.
  if isWait st then SEG_ZERO else
  let covered := coveredAt c o.ts
  let profile := match st.placeId with | some pid => c.hourProfiles.get? pid | none => none
  let weight := match st.placeId with | some pid => c.visitWeights.get? pid | none => none
  match (if st.mode == .stationary then entryCountsAt c st o.hourLocal else none) with
  | some v => c.weights.entry * v
  | none =>
  match (if st.mode == .train then c.segEm.p.trainLine else none) with
  | some tl => c.weights.entry * trainLineLog c tl covered o.ts st
  | none =>
    c.weights.entry * Assembly.entryLogProbFull st o.hourLocal true profile c.nPlaces weight

/-- The half of `durAt` that does not depend on the segment end: the state
    mode's duration prior at `d`, by `logp`. One per `(s, d)`; `durAtFrom`
    finishes each `e` from it; `durAt` is the two composed. -/
def durPriorWith (logp : Float → GammaFit → Float → Float → Float)
    (c : ModelContext) (s d : Nat) : Float :=
  match c.states[s]? with
  | none => negInf
  | some st =>
    -- A journey's length is its legs' lengths, each priced by its own prior.
    if st.mode == .unknown then SEG_ZERO else
    let fit := match c.mainlineFit with
      | some f => if Emissions.isMainline st then f else c.fits st.mode
      | none => c.fits st.mode
    let fit := if isWait st then c.waitFit.getD fit else fit
    c.weights.duration * logp (Verified.FloatConst.natToFloat d) fit
      (if isWait st then c.waitMin else Duration.minDurationByMode st.mode)
      Duration.HARD_FLOOR_LOG_PROB

def durPriorBase (c : ModelContext) (s d : Nat) : Float :=
  durPriorWith Duration.logDurationProbWith c s d

/-- `durPriorBase` for a segment still under way: that it lasts `d` minutes or
    more (`Duration.logDurationOpenWith`). -/
def durPriorOpen (c : ModelContext) (s d : Nat) : Float :=
  durPriorWith Duration.logDurationOpenWith c s d

/-- Whether a segment ending at minute `e` is still under way: the last
    minute of a day in progress. Scored as if it ended there, a long stay
    costs as much to continue as to leave, and a ride must have just ended. -/
def openAt (c : ModelContext) (e : Nat) : Bool := c.openEnd && e + 1 == c.obs.size

/-- The duration prior of a segment of `d` minutes ending at `e`. -/
def durPriorAt (c : ModelContext) (s d e : Nat) : Float :=
  if openAt c e then durPriorOpen c s d else durPriorBase c s d

/-- So many steps make a minute brisk: on his way, not about the shop or the office. -/
def BRISK_SPM : Float := 70
/-- How much seldomer a brisk minute follows two others inside a stay than a spell of
    moving about has it: 20 in 100, by 550 runs of them on 266 days, against 56. One who
    goes on walking has left. -/
def BRISK_ON : Float := Float.log (0.2 / 0.56)

/-- A segment of mode `base` read minute by minute as its own activity or as
    `alt`'s (a spell entered at `aIn`, kept at `pStay`, less so into a third brisk
    minute and any after it), the first and last minute its own, less the all-`base` reading the
    minutes already carry. One sweep forward from each start. -/
def spellTable (c : ModelContext) (maxD : Nat) (aIn pStay : Float) (base alt : Mode) : FloatArray := Id.run do
  let T := c.obs.size
  let own := Emissions.priorOf c.priors ⟨base, none, none⟩
  let other := Emissions.priorOf c.priors ⟨alt, none, none⟩
  let gain : Array Float := c.obs.map fun o => match o.cadence with
    | some k => c.weights.base * (Emissions.logCadencePdf k other - Emissions.logCadencePdf k own)
    | none => SEG_ZERO
  let brisk := fun (t : Nat) => ((c.obs[t]?).bind (·.cadence)).any (· ≥ BRISK_SPM)
  let on : Array Float := (Array.range T).map fun t =>
    if t > 1 && brisk t && brisk (t - 1) && brisk (t - 2) then c.weights.base * BRISK_ON else SEG_ZERO
  let stay0 := Float.log (MIN_ONE - aIn)
  let enter := Float.log aIn - stay0
  let keep := Float.log pStay - stay0
  let leave := Float.log (MIN_ONE - pStay) - stay0
  let mut out := Verified.FloatConst.floats (maxD * T) SEG_ZERO
  for s0 in [0:T] do
    let mut vm := Verified.FloatConst.negInf
    let mut v1 := Verified.FloatConst.negInf
    for d in [2:maxD + 1] do
      let e := s0 + d - 1
      if e ≥ T then break
      let vm' := max (max enter (vm + keep + on.getD e SEG_ZERO)) (v1 + enter) + gain.getD e SEG_ZERO
      v1 := max (vm + leave) v1
      vm := vm'
      out := out.set! ((d - 1) * T + e) (max SEG_ZERO v1)
  return out

/-- `ModelContext.stayMoveCorr`: for every stay segment of length `d ≤ maxD`
    ending at `e`, the best still-or-moving reading of its minutes less the
    all-still one. A spell's first and last minutes are still, so it is moving
    about inside, never leaving: of 68 narrated walks between named stays, one
    returned to where it left (`lean/experiments/round-trip-census.py`). -/
def stayMoveTable (c : ModelContext) (maxD : Nat) : FloatArray :=
  match c.segEm.p.stayMove with
  | some (aIn, pStay) => spellTable c maxD aIn pStay .stationary .walking
  | none => FloatArray.empty

/-- What moving about adds to stay `x` over `[lo, hi)`, at a listed place only.
    A placeless stay keeps the all-still reading, so a short walk between two
    nearby shops stays a walk. -/
def stayMoveAt (c : ModelContext) (x : State) (lo hi : Nat) : Float :=
  if x.mode != .stationary || x.placeId.isNone
    || c.stayMoveCorr.size == 0 || hi ≤ lo then SEG_ZERO
  else c.stayMoveCorr.get! ((hi - lo - 1) * c.obs.size + (hi - 1))

/-- A placeless stay's centre, integrated out once per segment around the
    listed places (`unlistedCentre`). A platform wait's is its station
    (`JourneyStations`), not where the walk before and the ride after left him. -/
def centreTerm (c : ModelContext) (x : State) (st : SegmentEmission.Stats) : Float :=
  if x.mode != .stationary || x.placeId.isSome || isWait x then SEG_ZERO else
  match c.segEm.p.unlistedCentre with
  | some h => SegmentEmission.centreScore st h c.placePrior true
  | none => SEG_ZERO

/-- The least a dark minute pays, so that a sum over them stays a number. -/
def GAP_FLOOR : Float := -10000

def stayGapsOf (c : ModelContext) : StayGaps := Id.run do
  let T := c.obs.size
  let lit := fun (t : Nat) => (c.obs[t]?).any (·.gps.isSome)
  let mut share := (Verified.FloatConst.floats (T + 1) SEG_ZERO)
  let mut litTo := Array.replicate T 0
  let mut sum := SEG_ZERO
  let mut last := 0
  for t in [0:T] do
    if let some o := c.obs[t]? then
      sum := sum + max GAP_FLOOR (c.weights.gap * EmissionFull.gapOf ⟨.stationary, none, none⟩ o c.priors)
    share := share.set! (t + 1) sum
    if lit t then last := t + 1
    litTo := litTo.set! t last
  let mut nextLit := Array.replicate T T
  let mut next := T
  for k in [0:T] do
    let t := T - 1 - k
    if lit t then next := t
    nextLit := nextLit.set! t next
  return { share, nextLit, litTo }

/-- What stay `x` over `[lo, hi)` pays for the gaps it lies in. The way made across the
    dark before its first fix or after its last one is not its own: he was at its place at
    that fix, and who comes or goes there makes the way (`JourneyBuild.besideDark`). A stay
    without a fix pays its share, since nothing says that he was there. -/
def stayGapAt (c : ModelContext) (x : State) (lo hi : Nat) : Float :=
  let k := c.stayGaps
  if !isStay x || k.litTo.size == 0 || hi ≤ lo then SEG_ZERO else
  let first := k.nextLit.getD lo 0
  let (a, b) := if first < hi then (first, k.litTo.getD (hi - 1) 0) else (lo, hi)
  k.share.get! b - k.share.get! a

/-- The segment-level emission of state `s` over a segment of length `d` with
    window `w` (its net displacement) and statistics `st`. -/
def segEmFrom (c : ModelContext) (s d : Nat) (w : Option SegmentEvidence.Window)
    (st : SegmentEmission.Stats) (level : Bool := true)
    (dv : Option SegmentEmission.DispVec := none) : Float :=
  let q := c.segEm
  match c.states[s]? with
  | some x =>
    -- The journey state carries the heart-rate level alone (its `unknown`
    -- table); a leg under it (`level := false`) keeps its mode's sleep and
    -- fix-presence terms and the rest, without the level.
    if x.mode == .unknown then (SegmentEmission.scorePreparedParts q x.mode st).2 else
    (if level then SegmentEmission.scorePrepared q x.mode st
     else SegmentEmission.sleepScore q.p st + (SegmentEmission.scorePreparedParts q x.mode st).1)
      + centreTerm c x st
      + (if st.hi == 0 then SEG_ZERO else
           let pr := (c.pairPref[s]?).getD #[]
           -- The pairs inside `[lo, hi)`, and the one across its end.
           (pr[st.hi - 1]?).getD SEG_ZERO - (pr[st.lo]?).getD SEG_ZERO
             + boundaryAt c x (st.hi - 1))
      -- The displacement vector built once per `(d, e)` by the cells loop,
      -- else here. It reaches the fixes past the segment's ends: a platform
      -- wait's lie in the ways there and on.
      + (if isWait x then SEG_ZERO else match dv with
         | some v => SegmentEmission.dispPosteriorPrep q.p x.mode v
         | none => SegmentEmission.dispPosteriorScore q.p x.mode d w)
      + stayMoveAt c x st.lo st.hi
      + stayGapAt c x st.lo st.hi
  | none => SEG_ZERO

/-- `segEmFrom`'s terms one by one, for the path debugger. They sum to
    `segEmFrom` (guarded below). -/
def segEmParts (c : ModelContext) (s d : Nat) (w : Option SegmentEvidence.Window)
    (st : SegmentEmission.Stats) : List (String × Float) :=
  let q := c.segEm
  match c.states[s]? with
  | some x =>
    [("hrFix", SegmentEmission.scorePrepared q x.mode st),
     ("centre", centreTerm c x st),
     ("pairs", if st.hi == 0 then SEG_ZERO else
       let pr := (c.pairPref[s]?).getD #[]
       (pr[st.hi - 1]?).getD SEG_ZERO - (pr[st.lo]?).getD SEG_ZERO),
     ("pairBoundary", if st.hi == 0 then SEG_ZERO else boundaryAt c x (st.hi - 1)),
     ("disp", if isWait x then SEG_ZERO else SegmentEmission.dispPosteriorScore q.p x.mode d w),
     ("stayMove", stayMoveAt c x st.lo st.hi),
     ("stayGap", stayGapAt c x st.lo st.hi)]
  | none => []

/-- Per minute, the best line-proximity term over the train states. -/
def lineProxBestTable (c : ModelContext) : Array Float :=
  (Array.range c.obs.size).map fun t =>
    match c.obs[t]? with
    | none => SEG_ZERO
    | some o =>
      let ml := c.minuteLines.getD t (RouteModel.minuteLines c.model o)
      let best := c.states.foldl (fun acc st =>
        if st.mode == .train then max acc (RouteModel.lineProximityFactorWith c.modeledLines ml st o false)
        else acc) negInf
      if best == negInf then SEG_ZERO else best

/-- `segEmFrom` over the segment of length `d` ending at `e`. -/
def segEmAt (c : ModelContext) (s d e : Nat) : Float :=
  segEmFrom c s d (SegmentEvidence.windowAt c.obs c.stepPref d e)
    (SegmentEmission.statsAt c.segPref d e)

/-- `durAt` given `durPriorBase c s d`: only the train-hop relaxation and the
    segment emission are resolved at `e`. -/
def durAtFrom (c : ModelContext) (s d e : Nat) (base : Float) : Float :=
  match c.states[s]? with
  | none => negInf
  | some st =>
  let covered := match c.obs[e]? with | some o => coveredAt c o.ts | none => false
  Assembly.durationLogProbFrom st d covered (Duration.minDurationByMode .train) base
    + segEmAt c s d e

/-- Whether minute `e` is covered — one per `e`, shared by every state. -/
def coveredAtE (c : ModelContext) (e : Nat) : Bool :=
  match c.obs[e]? with | some o => coveredAt c o.ts | none => false

/-- `durAtFrom` with what depends only on `(d, e)` — the coverage and the
    segment's window — resolved by the caller once for every state. -/
def durAtFromW (c : ModelContext) (s d : Nat) (covered : Bool)
    (w : Option SegmentEvidence.Window) (sst : SegmentEmission.Stats) (base : Float)
    (level : Bool := true) (dv : Option SegmentEmission.DispVec := none) : Float :=
  match c.states[s]? with
  | none => negInf
  | some st =>
  Assembly.durationLogProbFrom st d covered (Duration.minDurationByMode .train) base
    + segEmFrom c s d w sst level dv

/-- A journey state that lasts exactly the bound and may continue into another
    journey. Two journeys back to back are one journey too long for the table,
    never two short ones: between those a rule between legs would not reach. -/
def isFullJourney (st : State) : Bool := st.mode == .unknown && st.lineName.isSome

/-- The journey state's index, when the context has one. -/
def journeyIdx (c : ModelContext) : Option Nat := c.states.findIdx? (·.mode == .unknown)

/-- A state that is a journey's leg: every moving state, and the wait. -/
def isLegState (st : State) : Bool :=
  (st.mode != .stationary && st.mode != .unknown) || isWait st

/-- How seldom he does something else than a minute before: 13 stretches a day. -/
def CHANGES : Float := Float.log (12 / 1440)

/-- `initial(s)`: a day begins in the midst of what the one before ended with, at rest at
    that place or on his way; anything else is a change in that very minute. Uniform where
    that is not known. A ride or a walk is a journey's leg there as at any other minute. -/
def initAt (c : ModelContext) (s : Nat) : Float :=
  match c.states[s]? with
  | none => negInf
  | some st =>
    if (journeyIdx c).isSome && isLegState st then negInf else
    let resting := st.mode == .stationary && !isWait st
    let goesOn := fun (d : Observation.DayBefore) =>
      if !d.rested then !resting else
        resting && (d.place.filter fun p => c.placeCoords.contains p).all fun p => st.placeId == some p
    match c.before with
    | some d => if goesOn d then SEG_ZERO else CHANGES
    | none => SEG_ZERO

/-- The day's named lines. -/
def namedLines (c : ModelContext) : Array String :=
  c.states.filterMap fun st => if st.mode == .train then st.lineName.filter (!Emissions.isPlaceholderLine ·) else none

/-- The legs' states, a wait once for each line it can be for, a train of no
    known line among them. -/
def legsFor (c : ModelContext) : Array (Nat × Option String) :=
  (c.states.zipIdx.filter fun (st, _) => isLegState st).flatMap fun (st, i) =>
    if isWait st then
      (namedLines c).push Emissions.UNKNOWN_METRO |>.map fun l => (i, some l)
    else #[(i, none)]

/-- The leg states' indices. -/
def legIdxs (c : ModelContext) : Array Nat := (legsFor c).map (·.1)

/-- Per leg, the line a wait is for. -/
def waitsFor (c : ModelContext) : Array (Option String) := (legsFor c).map (·.2)

theorem durAtFrom_eq_W (c : ModelContext) (s d e : Nat) (base : Float) :
    durAtFrom c s d e base
      = durAtFromW c s d (coveredAtE c e) (SegmentEvidence.windowAt c.obs c.stepPref d e)
          (SegmentEmission.statsAt c.segPref d e) base := by
  unfold durAtFrom durAtFromW coveredAtE segEmAt
  cases c.states[s]? <;> rfl

/-- `duration(s, d, obs[e])`: duration prior, train-hop relaxation and segment
    emission. Defined as `durPriorAt` then `durAtFrom`, so the hoisted decoder
    and this reference cannot drift. -/
def durAt (c : ModelContext) (s d e : Nat) : Float :=
  durAtFrom c s d e (durPriorAt c s d e)

/-- What a transition into a stay gives back (`ModelContext.stayEntryLog`);
    `0` otherwise. -/
def stayEntryAt (c : ModelContext) (a : Nat) (dst : State) : Float :=
  if dst.mode == .stationary then c.stayEntryLog.getD a SEG_ZERO
  else if dst.mode == .train then c.trainEntryLog.getD a SEG_ZERO
  else SEG_ZERO

/-- `transition(a, b, obs[t])` — static prior + chain context (with the `−∞`
    short-circuit), chain penalty resolved over the model + place coords. -/
def transAt (c : ModelContext) (a b t : Nat) : Float :=
  match c.states[a]?, c.states[b]? with
  | none, _ | _, none => negInf
  | some src, some dst =>
  let chainVal :=
    match c.obs[t]? with
    | some o => RouteModel.chainContext c.edgesByLine c.placeCoords src dst o (coveredAt c o.ts)
    | none => negInf
  let placeNear := fun (pid : Int) (line : String) => c.placeNearLine.contains s!"{pid}|{line}"
  Assembly.transitionLogProbFull placeNear c.states.toList NO_SELF_LOOP src dst
    (c.weights.chain * chainVal) c.transWeight
    + stayEntryAt c a dst

-- Resolution wiring (composition values ride on EmissionFull / Assembly's own pins).
private def jEdge (id : String) (g : List RouteGraph.LatLon) (n1 n2 : String) : RouteModel.RouteEdge :=
  ⟨id, g, ["Jubilee Line"], n1, n2⟩
private def jm : RouteGraphModel := RouteModel.buildRouteGraphModel #[
  jEdge "way:1" [⟨51.50, -0.10⟩, ⟨51.525, -0.075⟩] "nA" "nMid",
  jEdge "way:2" [⟨51.525, -0.075⟩, ⟨51.55, -0.05⟩] "nMid" "nB"]
private def obsTrain : ObsRow :=
  { ts := 1600, gps := none, hr := none, cadence := none, hourLocal := 9, dayOfWeekLocal := 0,
    inBed := false, roadDistM := none, railDistM := none, prevGpsFix := some ⟨1000, 51.50, -0.10⟩, nextGpsFix := some ⟨1600, 51.55, -0.05⟩ }
private def places : List (FocusPlaceRef × Float × Float × Option (Array Float) × Float) :=
  [(⟨5, some "Home"⟩, 51.52, -0.13, none, 100.0)]
-- A record with no fitted mode: every base term stays per minute.
private def segNone : SegmentEmission.Params := { sigmaW := 8, rho := 0.8, byMode := [] }
-- Uncovered day, and a day where the generator vouches "Jubilee Line" at ts 1600.
private def ctxU : ModelContext := buildContext #[obsTrain] jm places {} {} none segNone
private def ctxC : ModelContext :=
  buildContext #[obsTrain] jm places (({} : Std.HashMap Int (List String)).insert 1600 ["Jubilee Line"])
    {} none segNone
private def jubIdx : Nat := (ctxU.states.findIdx? (fun s => s.lineName == some "Jubilee Line")).getD 0
private def statIdx : Nat := (ctxU.states.findIdx? (fun s => s.placeId == some 5)).getD 0
private def noneIdx : Nat := (ctxU.states.findIdx? (fun s => s.mode == .stationary && s.placeId == none)).getD 0
private def jub : State := ⟨.train, none, some "Jubilee Line"⟩
private def approxG (a b : Float) : Bool := Float.abs (a - b) < 1e-6

-- State space built correctly: KNOWN_LINES present, place 5 present.
#guard KNOWN_LINES.length == 11
#guard ctxU.states.size == 9           -- 4 movement + 2 stationary + the graph's one line + unknown_rail + unknown_metro
#guard ctxU.nPlaces == 1

-- emitAt: with no fitted mode the composed value is EmissionFull's pinned
-- emission, and coverage does not reach it: it flows through the entry and
-- duration terms (below).
#guard approxG (emitAt ctxU 0 jubIdx)
  (EmissionFull.emissionLogProbFull jm (RouteModel.linesInGraph jm) ctxU.placeCoords none jub obsTrain)
#guard (emitAt ctxU 0 jubIdx) == (emitAt ctxC 0 jubIdx)

-- entryAt: a train's entry is the generator's, under a record that carries it.
private def segLine : SegmentEmission.Params :=
  { segNone with trainLine := some { vouchedShare := 0.9, covered := 1.2, uncovered := -1.5 } }
private def trainsN : Float := Verified.FloatConst.natToFloat (ctxU.states.filter (·.mode == .train)).size
-- Covered and vouched: `log q` and the coverage term.
#guard approxG (entryAt { ctxC with segEm := SegmentEmission.prepare segLine 1 } 0 jubIdx)
  (Float.log 0.9 + 1.2)
-- Uncovered: the even split over the train states and the uncovered term.
#guard approxG (entryAt { ctxU with segEm := SegmentEmission.prepare segLine 1 } 0 jubIdx)
  (-Float.log trainsN - 1.5)
-- Without it, no train term at all (train state ⇒ base entry 0).
#guard entryAt ctxC 0 jubIdx == 0

-- durAt: coverage resolution drives the one-stop-hop relaxation of the sub-floor.
#guard durAt ctxC jubIdx 1 0 == 0                          -- covered sub-floor hop → relaxed
#guard durAt ctxU jubIdx 1 0 == -10                        -- uncovered → hard floor

-- A stay still under way at the end of a day in progress is scored by having
-- lasted that long, far above its having ended this minute; any earlier end,
-- and a day that is over, keep the density.
private def ctxOpen : ModelContext := { ctxU with openEnd := true }
#guard durPriorAt ctxOpen statIdx 200 0 == durPriorOpen ctxU statIdx 200
#guard durPriorOpen ctxU statIdx 200 > durPriorBase ctxU statIdx 200 + 4
#guard durPriorAt ctxOpen statIdx 200 1 == durPriorBase ctxU statIdx 200
#guard durPriorAt ctxU statIdx 200 0 == durPriorBase ctxU statIdx 200

-- A train's steps: carried through the minute they are a passenger's, and a
-- hundred of them are no wonder; not carried, the mode's prior stays.
private def riding : SegmentEmission.Aboard := { through := ⟨0.735, 13.7⟩, off := ⟨0.85, 8⟩ }
#guard trainSteps riding (Emissions.modePriors .train) (0, 0) 96
  == Emissions.logCadencePdf 96 (Emissions.modePriors .train)
#guard trainSteps riding (Emissions.modePriors .train) (1, 1) 96
  > trainSteps riding (Emissions.modePriors .train) (0, 0) 96 + 20
#guard trainSteps riding (Emissions.modePriors .train) (0, 1) 20
  < trainSteps riding (Emissions.modePriors .train) (1, 1) 20
-- In a car the same: fifty steps at speed are a passenger's, at the kerb a walk's.
#guard driveSteps ⟨0.94, 15⟩ (Emissions.modePriors .driving) (1, 1) 50
  > driveSteps ⟨0.94, 15⟩ (Emissions.modePriors .driving) (0, 0) 50 + 5
#guard driveSteps ⟨0.94, 15⟩ (Emissions.modePriors .driving) (0, 1) 50
  == Emissions.logCadencePdf 50 (Emissions.modePriors .driving)
-- Four kilometres in the dark: over four minutes he rode it all; over fifteen
-- there was time to change trains, unless he walked twelve of them.
private def segWalk : SegmentEmission.Params := { segNone with speedEps := [(.walking, 0.05)] }
private def darkFor (min : Int) (walked : Nat := 0) (to : Float := 51.536) : ModelContext :=
  let row := fun (ts : Int) (at? : Option Float) => { obsTrain with
    ts, gps := at?.map fun lat => ⟨lat, 0, 0, none⟩, prevGpsFix := some ⟨0, 51.5, 0⟩, nextGpsFix := some ⟨min * 60, to, 0⟩ }
  buildContext (#[row 0 (some 51.5), row 60 none, row 120 none]
    ++ (Array.range walked).map fun i => { row (180 + 60 * Int.ofNat i) none with cadence := some 110 }) jm places {} {} none segWalk
#guard carriedBetween (darkFor 4) 1 1 > 0.95
#guard carriedBetween (darkFor 15) 1 1 == 0
#guard carriedBetween (darkFor 15 12) 1 1 > 0.95
-- A walk in the dark carried him nowhere faster than he walks, and none carries him
-- faster than a train.
#guard carriedBetween (darkFor 60 57) 1 1 < 0.05
#guard carriedBetween (darkFor 15 12 51.58) 1 1 == 0
-- An express is aboard whatever he walked in it.
#guard carriedBetween (darkFor 15 2 51.95) 1 1 > 0.95

-- A pair at 27 km/h out of a ride is an arriving train's, out of a walk an
-- outlier; from a walk into a ride it is a train that left at once.
private def moved (steps : Float) (p : SegmentEmission.Params) : ModelContext :=
  let row := fun (ts : Int) (lat k : Float) => { obsTrain with ts, gps := some ⟨lat, 0, 0, none⟩, cadence := some k }
  let c := buildContext #[row 0 51.5 100, row 60 51.504 steps, row 120 51.504 0] jm places {} {} none p
  let (_, pairBoundary, pairOff, pairLeaving) := pairTables c
  { c with pairBoundary, pairOff, pairLeaving }
private def edged : ModelContext := moved 0 { segNone with
  pairBoundaryMeanKmh := some 2.1, pairBoundaryEps := some 0.14, ridePair := some ⟨27, 0, 2.25, 28, 0.26⟩ }
#guard boundaryAt edged jub 0 > boundaryAt edged FOOT 0 + 3
#guard boardingPairAt edged 1 > 1.5 && boardingPairAt edged 2 < 0.5
-- The steps of a ride's first minute, when it carried him in, are a boarding's.
private def boarded (steps : Float) : Float :=
  boardingStepsAt (moved steps { segWalk with aboard := some { riding with boarding := some ⟨0.84, 12⟩ } }) 1
#guard boarded 36 > 2 && boarded 0 < 0

-- A platform wait's end at 27 km/h is the train's leaving, where a stay's is an
-- outlier; a fix lost beside the track is no surprise there, nor are the last steps
-- of the walk in its first minute; and it has no centre of its own.
private def WAITING : State := ⟨.stationary, none, some WAIT_MARK⟩
private def RESTING : State := ⟨.stationary, none, none⟩
private def onPlatform (steps : Float) : ModelContext := moved steps { segNone with
  pairBoundaryMeanKmh := some 2.1, pairBoundaryEps := some 0.14, ridePair := some ⟨27, 0, 2.25, 28, 0.26⟩
  obsChain := [(.stationary, #[#[0.98, 0.01, 0.01], #[0.01, 0.98, 0.01], #[0.01, 0.01, 0.98]])], unlistedCentre := some 300
  journey := some { maxJ := 60, firstLeg := [], lastLeg := []
                    platform := some ⟨⟨0.46, 23⟩, #[#[0.7, 0.2, 0.1], #[0.1, 0.8, 0.1], #[0.1, 0.1, 0.8]], 0.85, 23, 0.03⟩ } }
#guard boundaryAt (onPlatform 0) WAITING 0 > boundaryAt (onPlatform 0) RESTING 0 + 2
#guard arrivalStepsAt (onPlatform 40) 1 > 3 && arrivalStepsAt (onPlatform 0) 1 < 0
private def lostFix : ObsRow := { obsTrain with gps := none }
#guard segMinuteAt (onPlatform 0).segEm (onPlatform 0) 1 WAITING lostFix > segMinuteAt (onPlatform 0).segEm (onPlatform 0) 1 RESTING lostFix + 1
private def far : SegmentEmission.Stats :=
  { n := 2, hrN := 0, hrSum := 0, hrSq := 0, fixN := 2, posW := 2, anchorW := 1, anchorWX := 900 }
private def listed : ModelContext := { onPlatform 0 with placePrior := #[(0, 0)] }
#guard centreTerm listed WAITING far == 0 && centreTerm listed RESTING far < -1

-- A mode the segment does not score answers for its speed with a fix too: nobody cycles at rest.
private def standing (st : State) : Float :=
  segBaseAt ctxU.segEm ctxU st { obsTrain with gps := some { lat := 51.5, lon := -0.1, speedKmh := 0 } } (0, 0)
#guard standing ⟨.cycling, none, none⟩ < standing RESTING - 3

-- A day goes on with what the one before ended with: at rest at that place, or on his way.
-- Of a place that is no longer listed it is any rest, and where nothing is known, anything.
private def begun (mode : String) (place : Option Int := some 5) (s : Nat) : Float :=
  initAt { ctxU with before := some { mode, since := 0, place } } s
#guard begun "stationary" (s := statIdx) == 0 && begun "stationary" (s := noneIdx) < -4 && begun "stationary" (s := jubIdx) < -4
#guard begun "stationary" (some 6) noneIdx == 0 && begun "train" (s := jubIdx) == 0 && begun "train" (s := statIdx) < -4
#guard initAt ctxU jubIdx == 0
-- Under the journey it holds the rides from the first minute on.
private def withJourney : ModelContext := { ctxU with states := ctxU.states ++ #[WAITING, ⟨.unknown, none, none⟩] }
#guard [jubIdx, ctxU.states.size].map (initAt withJourney) == [negInf, negInf]
#guard [statIdx, ctxU.states.size + 1].map (initAt withJourney) == [0, 0]

-- Moving about inside a stay: a second brisk minute costs what any minute of it does, a
-- third `BRISK_ON` beside.
private def about (walked : Nat) : Float :=
  let rows := (Array.range (walked + 2)).map fun i =>
    { obsTrain with cadence := some (if i == 0 || i == walked + 1 then 0 else 100) }
  (spellTable (buildContext rows jm places {} {} none segNone) (walked + 2) 0.01 0.6 .stationary .walking).get!
    ((walked + 1) * (walked + 2) + (walked + 1))
#guard about 2 > about 1 && approxG (about 3 - about 2) (about 2 - about 1 + BRISK_ON)

-- At a desk, a fix, four dark minutes, a kilometre on. While it holds the fix the stay owes
-- nothing for the dark after it, nor before its first; without one it pays its minutes.
private def kmOn : ModelContext :=
  let here : Observation.Fix := ⟨1000, 51.52, -0.13⟩
  let there : Observation.Fix := ⟨1300, 51.529, -0.13⟩
  let at_ := fun (i : Nat) (f : Option Observation.Fix) => { obsTrain with
    ts := 1000 + 60 * Int.ofNat i, gps := f.map fun f => { lat := f.lat, lon := f.lon, speedKmh := 0 }
    prevGpsFix := some here, nextGpsFix := some there }
  let c := buildContext #[at_ 0 (some here), at_ 1 none, at_ 2 none, at_ 3 none, at_ 4 none, at_ 5 (some there)] jm places {} {} none segNone
  { c with stayGaps := stayGapsOf c }
#guard [stayGapAt kmOn RESTING 0 4, stayGapAt kmOn RESTING 2 6] == [0, 0]
#guard stayGapAt kmOn RESTING 1 4 < -5 && stayGapAt kmOn WAITING 1 4 == 0
-- Its minutes have no share of their own: the segment's is all.
#guard emitAt kmOn 2 noneIdx == emitAt kmOn 2 noneIdx false && emitAt { kmOn with stayGaps := {} } 2 noneIdx < emitAt kmOn 2 noneIdx - 1

-- transAt: the `−∞` hard-zero short-circuit survives the chain-context layer.
#guard transAt ctxU statIdx noneIdx 0 == negInf  -- stat@5 → stat@none

end Verified.Hsmm.Assemble
