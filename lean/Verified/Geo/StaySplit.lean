import Verified.Geo.SegmentMerge
import Verified.Geo.Worldline
import Verified.JsNum
import Verified.Fix
/-!
# Re-cutting segments on evidence

Two passes of `PassFold`'s tail that move a boundary the track alone put wrong,
over the fix helpers in `Shed`:

* `FootArrival` (`stayArrivalClaim`): a walk's tail that is already the stay
  after it;
* `Dwell` (`walkDwell`): stops carved out of a walk by held position and steps.

Discrete branches and arithmetic only, so exact. UNPROVEN; pinned by the
`#guard`s.
-/

/-! ## `Shed` — the fix type and the helpers the passes share -/

namespace Shed

open Verified.Geo.SegmentMerge (Seg)
open Verified.Hsmm.FloatScore (haversineMeters)

/-- A Kalman-filtered fix as the passes read it. -/
abbrev PointF := Verified.SpeedFix

/-- `refinedMode`, else `mode`. -/
def segMode (s : Seg) : String := s.refinedMode.getD s.mode

open Verified.JsNum (jsRound)

def sortedIn (points : Array PointF) (startTs endTs : Int) : Array PointF :=
  ((points.filter fun p => p.ts ≥ startTs && p.ts ≤ endTs).toList.mergeSort
    fun a b => a.ts ≤ b.ts).toArray

/--
Rebuild a walk over a new window from its own fixes. `ridePrecedes` gives the
boundary fix to the ride ending there (its speed is the vehicle's), or the walk
inherits the arrival speed. Labels from the parent's window are cleared and
`needsReenrich` set.
-/
def walkRemainder (seg : Seg) (startTs endTs : Int) (points : Array PointF)
    (ridePrecedes : Bool := false) : Seg :=
  let fixes := ((points.filter fun p =>
    (if ridePrecedes then p.ts > startTs else p.ts ≥ startTs) && p.ts < endTs).toList.mergeSort
      fun a b => a.ts ≤ b.ts).toArray
  let base : Seg :=
    { seg with
      startTs := startTs, endTs := endTs, pointCount := Int.ofNat fixes.size
      refinedMode := none, refinedReason := none, wayName := none, place := none
      needsReenrich := true }
  if h2 : fixes.size ≥ 2 then
    let speeds := fixes.map (·.speedKmh)
    let pathDist := Id.run do
      let mut acc : Float := 0
      for h : k in [0:fixes.size - 1] do
        have hk : k < fixes.size - 1 := h.upper
        acc := acc + haversineMeters fixes[k].lat fixes[k].lon fixes[k + 1].lat fixes[k + 1].lon
      return acc
    let last := fixes[fixes.size - 1]
    let straight := haversineMeters fixes[0].lat fixes[0].lon last.lat last.lon
    { base with
      avgSpeed := jsRound (Verified.FloatConst.median speeds.toList * 10) / 10
      maxSpeed := jsRound (speeds.foldl max fixes[0].speedKmh * 10) / 10
      -- The `min … 1` clamp is defensive only: a polyline's straight-line
      -- distance never exceeds its path length, so the ratio is ≤ 1 except for
      -- float noise on a perfectly straight run. Unpinnable; kept for fidelity.
      linearity := if pathDist > 0 then jsRound (min (straight / pathDist) 1 * 100) / 100 else 0 }
  else base

end Shed

/-! ## Walk→stay arrival boundary (`claimStayArrivalFromWalk`)

A walk's tail that is already standing at the stay after it goes to that stay. -/
namespace FootArrival

open Verified.Geo.SegmentMerge (Seg)
open Verified.Hsmm.FloatScore (haversineMeters)
open Shed (PointF segMode sortedIn walkRemainder)
open Verified.JsNum (jsRound)

/-- Steps below this pace are standing, not walking. -/
def MARCH_STILL_KMH : Float := 2.5

private def stepKmh (fixes : Array PointF) (i j : Fin fixes.size) : Float :=
  let dt := fixes[j].ts - fixes[i].ts
  if dt > 0 then
    haversineMeters fixes[i].lat fixes[i].lon fixes[j].lat fixes[j].lon / Float.ofInt dt * 3.6
  else 0

/-- Noise floor on the trailing still run, not the discriminator: the run is
anchored at the walk's last fix, so a pause at a crossing cannot qualify —
the walking that follows one breaks the run before it reaches the end. -/
def FOOT_ARRIVAL_MIN_DWELL_S : Int := 60
/-- Above this the tail is slow movement, not a held position, and where the
walk ended is no longer readable from it. Observed arrivals sit at 1–9 m. -/
def FOOT_ARRIVAL_SPREAD_MAX_M : Float := 30
/-- Never annihilate the walk: a correction leaving no walk behind is a
reclassification, which is not this pass's decision. -/
def FOOT_ARRIVAL_MIN_WALK_REMAINDER_S : Int := 60

/-- Index of the first fix of the trailing run of standing fixes. -/
private def arrivalIdx (fixes : Array PointF) : Nat :=
  if h0 : 0 < fixes.size then (go ⟨fixes.size - 1, by omega⟩).val else 0
where
  go (k : Fin fixes.size) : Fin fixes.size :=
    if hk : 0 < k.val then
      if stepKmh fixes ⟨k.val - 1, by omega⟩ k < MARCH_STILL_KMH then go ⟨k.val - 1, by omega⟩ else k
    else k
  termination_by k.val

/-- The walk `cur` gives its standing tail to the stay `next`: the shortened
    walk and the grown stay, or `none` when the tail is not a held position. A
    platform wait, the only stay here named for a station, begins where his steps
    put it: the fixes hold still while he walks down to the platform. -/
private def footArrival (cur next : Seg) (points : Array PointF) : Option (Seg × Seg) := Id.run do
      if !(segMode cur == "walking" && segMode next == "stationary") || next.placeSource.any (·.rule == "station") then return none
      let fixes := sortedIn points cur.startTs cur.endTs
      if fixes.size < 4 then return none
      let k := arrivalIdx fixes
      let run := fixes.extract k fixes.size
      if run.size < 2 then return none
      let some first := run[0]? | return none
      let some last := run.back? | return none
      let arrivalTs := first.ts
      let durS := last.ts - arrivalTs
      if durS < FOOT_ARRIVAL_MIN_DWELL_S then return none
      let cLat := (run.foldl (fun s p => s + p.lat) 0) / Float.ofNat run.size
      let cLon := (run.foldl (fun s p => s + p.lon) 0) / Float.ofNat run.size
      let spreadM := run.foldl (fun m p => max m (haversineMeters cLat cLon p.lat p.lon)) 0
      if spreadM > FOOT_ARRIVAL_SPREAD_MAX_M then return none
      if arrivalTs - cur.startTs < FOOT_ARRIVAL_MIN_WALK_REMAINDER_S then return none
      if cur.endTs - arrivalTs ≤ 0 then return none
      let movedS := cur.endTs - arrivalTs
      -- `jsRound … .toInt64.toInt`, not `Float.round`: the latter stays a Float
      -- and `s!` renders it "3.000000" where "3" is wanted. The reason string
      -- is compared field for field by the day gate.
      let reason := s!"arrival boundary moved back {movedS} s: the walk's tail held position within {toString (jsRound spreadM).toInt64.toInt} m for {durS} s"
      -- `walkRemainder` recomputes the kinematics, which is wanted: the removed
      -- seconds were the standing ones. Its enrichment reset is not: trimming an
      -- arrival changes the window, not what the segment is, and re-derivation
      -- turned a shortened leg into `cycling` that a later pass then absorbed into
      -- a train. Only the name is re-asked (`needsRename`), the street the
      -- shorter walk covers.
      let rebuilt := walkRemainder cur cur.startTs arrivalTs points
      let walk := { rebuilt with refinedMode := cur.refinedMode, wayName := cur.wayName, needsReenrich := false, needsRename := true, refinedReason := some reason }
      -- The stay keeps its enrichment (same place, entered earlier) but its
      -- window grew, so its sample-derived fields are recomputed over it.
      let stayFixes := points.filter fun p => p.ts ≥ arrivalTs && p.ts < next.endTs
      let staySpeeds := stayFixes.map (·.speedKmh)
      let stay :=
        if staySpeeds.isEmpty then { next with startTs := arrivalTs, pointCount := 0 }
        else
          let avg := jsRound (Verified.FloatConst.median staySpeeds.toList * 10) / 10
          let mx := jsRound ((staySpeeds.foldl max (staySpeeds[0]?.getD 0)) * 10) / 10
          { next with startTs := arrivalTs, pointCount := Int.ofNat stayFixes.size, avgSpeed := avg, maxSpeed := mx }
      return some (walk, stay)

/-- Move a walk→stay boundary back to the moment the walking actually stopped.
    See `footArrival` for the evidence; this is the pass over the segments. -/
def claimStayArrivalFromWalk (segments : Array Seg) (points : Array PointF) : Array Seg := Id.run do
  let mut segs : Vector Seg segments.size := ⟨segments, rfl⟩
  let mut out : Array Seg := #[]
  for h : i in [0:segments.size] do
    let cur := segs[i]
    if h1 : i + 1 < segments.size then
      match footArrival cur segs[i + 1] points with
      | some (walk, stay) =>
        out := out.push walk
        segs := segs.set (i + 1) stay
      | none => out := out.push cur
    else out := out.push cur
  return out

/-! ### Guards -/
namespace FootArrivalGuards

open Verified.Geo.SegmentMerge (Seg)
open Shed (PointF)

private def T0 : Int := 1000000
private def ORIGIN : Float := 51.0
private def northM (m : Float) : Float := ORIGIN + m / 111195

private def fx (ts : Int) (m : Float) : PointF := ⟨ts, northM m, 0, 0⟩

/-- 10 min walking at ~5.5 km/h (a fix every 28 s, 43 m a step), then a held
position jittering within `spread` m for `dwellS`. -/
private def arrivalDay (dwellS : Int) (spread : Float := 4) : Array PointF := Id.run do
  let mut pts : Array PointF := #[]
  let mut m : Float := 0
  let mut ts : Int := T0
  while ts < T0 + 600 do
    pts := pts.push (fx ts m)
    m := m + 43
    ts := ts + 28
  let arrival := ts
  let mut j : Nat := 0
  while ts ≤ arrival + dwellS do
    pts := pts.push (fx ts (if j % 2 == 0 then m else m + spread))
    ts := ts + 28
    j := j + 1
  return pts

private def walkSeg (endTs : Int) : Seg := { startTs := T0, endTs, mode := "walking" }
private def staySeg (startTs : Int) : Seg := { startTs, endTs := startTs + 3600, mode := "stationary" }

/-- The walk runs to T0+784; the walking stops at T0+616. -/
private def dayFor (dwellS : Int) (spread : Float := 4) : Array Seg × Array PointF :=
  let pts := arrivalDay dwellS spread
  let walkEnd := pts[pts.size - 1]!.ts + 28
  (#[walkSeg walkEnd, staySeg walkEnd], pts)

private def runOn (dwellS : Int) (spread : Float := 4) : Array Seg :=
  let (segs, pts) := dayFor dwellS spread
  FootArrival.claimStayArrivalFromWalk segs pts

-- The boundary lands on the first standing fix, not on the segmenter's window
-- edge: 1000616, where head left it at 1000784 (168 s late).
#guard (runOn 140)[0]!.endTs == 1000616
-- It does not force re-derivation: that redoes the mode too, and a shortened
-- leg comes back `cycling` on 04-29 and is absorbed into a train.
#guard (runOn 140)[0]!.needsReenrich == false
-- Time is moved, never dropped: the stay picks up exactly what the walk gave up.
#guard (runOn 140)[1]!.startTs == (runOn 140)[0]!.endTs
#guard (runOn 140)[0]!.startTs == 1000000

-- A 56 s pause is under the noise floor and does not move anything.
#guard (runOn 56)[0]!.endTs == ((dayFor 56).1)[0]!.endTs
#guard (runOn 56)[0]!.needsReenrich == false
-- A tail that drifts 80 m is slow movement, not an arrival.
#guard (runOn 140 80)[0]!.endTs == ((dayFor 140 80).1)[0]!.endTs

-- Before a platform wait the walk keeps its minutes.
#guard
  let (segs, pts) := dayFor 140
  let toWait := #[segs[0]!, { segs[1]! with place := some "Alpha", placeSource := some ⟨"Alpha", "station", none⟩ }]
  (FootArrival.claimStayArrivalFromWalk toWait pts)[0]!.endTs == segs[0]!.endTs

-- Only a walk followed by a stay is eligible.
#guard
  let (segs, pts) := dayFor 140
  let toTrain := #[segs[0]!, { segs[1]! with mode := "train" }]
  (FootArrival.claimStayArrivalFromWalk toTrain pts)[0]!.endTs == segs[0]!.endTs

end FootArrivalGuards

end FootArrival

/-! ## `splitWalksOnDwell`

A walk that stops for a few minutes (a shop, a queue) and carries on is one
segment, because the tumbling grid finds a short dwell only by luck; re-phasing
the grid lost confirmed rows four ways, so the dwell is found from the walk's
own fixes. A run holding within `DWELL_RADIUS_M` of its running mean for
`DWELL_MIN_S`, with `DWELL_MIN_REMAINDER_S` of walk either side, becomes a stay.
Steps are the veto: cadence at `DWELL_WALKING_CADENCE` is a frozen GPS on a
walking wearer; no step data lets the GPS decide.

Late in the cascade, after the rail and vehicle carvers, since a held position
beside a train is its platform wait. The stay is named as enrichment names any
stay; the remainders keep the walk's name and refinement. A boundary fix belongs
to both sides, and the second remainder is searched again. Entry is on the
effective mode.
-/

namespace Dwell

open Verified.Geo.SegmentMerge (Seg ResolvedPlace HERE_M)
open Verified.Geo.Worldline (FeasibilityStepPoint meanCadenceSpm)
open Verified.Hsmm.FloatScore (haversineMeters)
open Shed (PointF segMode sortedIn walkRemainder)
open Verified.JsNum (jsRound)

/-- Names a carved stop with the enrichment stage's own stationary branch:
window, centroid and kinematics in; `place`, `city`, `focusPlaceId` out. -/
abbrev Namer := Seg → Seg

/-- A held position must last this long to be a stop rather than a crossing. -/
def DWELL_MIN_S : Int := 240
/-- How far a fix may sit from the run's mean and still be "here" (foot
    arrivals hold within 1–9 m; a shop's aisles are wider). Swept on the corpus:
    40 m changes nothing confirmed, so 30 stands; a 180 s minimum turned a
    confirmed walk into a shop stop and broke a Work stay, so four minutes
    stands. -/
def DWELL_RADIUS_M : Float := 30
/-- A dwell at a walk's edge is the arrival and departure passes' business. -/
def DWELL_MIN_REMAINDER_S : Int := 60
/-- Cadence at or above which the run was walked through, not stood in. -/
def DWELL_WALKING_CADENCE : Float := 40
/-- Next to a train, a stop is carved only when the stretch between them was
    walked: at least this long at `PEDESTRIAN_MIN_CADENCE_SPM`. A platform wait
    sits against its train; a shop is reached on foot. -/
def DWELL_TRAIN_SIDE_WALK_S : Int := 120

/-- End (exclusive) of the longest run from `i` whose fixes all stay within
    `DWELL_RADIUS_M` of the run's running mean. -/
private def runEnd (fixes : Array PointF) (i : Fin fixes.size) : Nat := Id.run do
  let mut cLat := fixes[i].lat
  let mut cLon := fixes[i].lon
  let mut n : Nat := 1
  let mut e := i.val + 1
  for hm_j : j in [i.val + 1:fixes.size] do
    let p := fixes[j]
    if haversineMeters cLat cLon p.lat p.lon > DWELL_RADIUS_M then break
    n := n + 1
    cLat := cLat + (p.lat - cLat) / Float.ofNat n
    cLon := cLon + (p.lon - cLon) / Float.ofNat n
    e := j + 1
  return e

/-- The first dwell in a walk's fixes: `(first, last)` indices, inclusive. -/
private def findDwell (fixes : Array PointF) (steps : List FeasibilityStepPoint)
    (segStart segEnd : Int) (admit : Int → Int → Bool) :
    Option (Fin fixes.size × Fin fixes.size) := Id.run do
  for hm_i : i in [0:fixes.size] do
    let fi : Fin fixes.size := ⟨i, hm_i.upper⟩
    let e := runEnd fixes fi
    if he : e - 1 < fixes.size then
      let last : Fin fixes.size := ⟨e - 1, he⟩
      if e - i ≥ 3 then
        let ds := fixes[fi].ts
        let de := fixes[last].ts
        if de - ds ≥ DWELL_MIN_S && ds - segStart ≥ DWELL_MIN_REMAINDER_S
            && segEnd - de ≥ DWELL_MIN_REMAINDER_S then
          let walked := match meanCadenceSpm steps ds de with
            | some c => c ≥ DWELL_WALKING_CADENCE
            | none => false
          if !walked && admit ds de then return some (fi, last)
  return none

/-- The stop held over `run`, a walk's own fixes, named. -/
private def stopOver (seg : Seg) (run : Array PointF) (startTs endTs : Int) (name : Namer) : Seg :=
  let n := Verified.FloatConst.natToFloat run.size
  let cLat := (run.foldl (fun s p => s + p.lat) 0) / n
  let cLon := (run.foldl (fun s p => s + p.lon) 0) / n
  let spreadM := run.foldl (fun m p => max m (haversineMeters cLat cLon p.lat p.lon)) 0
  name
    { startTs, endTs, mode := "stationary"
      confidence := 0.9, confidenceMargin := 1000
      avgSpeed := 0, maxSpeed := 0, linearity := 0, pointCount := Int.ofNat run.size
      centroidLat := some cLat, centroidLon := some cLon
      displayTz := seg.displayTz
      refinedReason := some s!"stop inside a walk: held position within {toString (jsRound spreadM).toInt64.toInt} m for {endTs - startTs} s"
      refinedKinds := #["walk-dwell"] }

/-- Cut one walk at its first dwell; the trailing remainder is cut again. -/
private def cutWalk (seg : Seg) (points : Array PointF) (steps : List FeasibilityStepPoint)
    (name : Namer) (trainBefore trainAfter : Bool) : Nat → Array Seg
  | 0 => #[seg]
  | fuel + 1 =>
    let fixes := sortedIn points seg.startTs seg.endTs
    -- The stretch between train and stop must be walked: its last
    -- `DWELL_TRAIN_SIDE_WALK_S` before the stop at pedestrian cadence, not the
    -- whole stretch's mean, since the station exit (escalators, barriers) barely
    -- counts steps.
    let walkedSide := fun (a b : Int) (stopAtEnd : Bool) =>
      let (wa, wb) := if stopAtEnd then (b - DWELL_TRAIN_SIDE_WALK_S, b) else (a, a + DWELL_TRAIN_SIDE_WALK_S)
      decide (b - a ≥ DWELL_TRAIN_SIDE_WALK_S) &&
        (meanCadenceSpm steps wa wb).any (fun c => decide (c ≥ Verified.Geo.Worldline.PEDESTRIAN_MIN_CADENCE_SPM))
    -- Only the last stop before a train can be its platform wait; read to the
    -- train, the later stops would pull the cadence under the bar.
    let anotherStopAfter := fun (de : Int) =>
      (findDwell (fixes.filter (·.ts > de)) steps de seg.endTs (fun _ _ => true)).isSome
    let admit := fun (ds de : Int) =>
      (!trainBefore || walkedSide seg.startTs ds true)
        && (!trainAfter || anotherStopAfter de || walkedSide de seg.endTs false)
    match findDwell fixes steps seg.startTs seg.endTs admit with
    | none => #[seg]
    | some (a, b) =>
      let ds := fixes[a].ts
      let de := fixes[b].ts
      let stay := stopOver seg (fixes.extract a.val (b.val + 1)) ds de name
      -- The remainders keep the walk's name and refinement (a name re-derived
      -- over the shorter window picked the neighbouring street); only the
      -- kinematics are rebuilt.
      let keep (r : Seg) : Seg :=
        { r with wayName := seg.wayName, refinedMode := seg.refinedMode, place := seg.place
                 needsReenrich := false, needsRename := false }
      let before := keep (walkRemainder seg seg.startTs ds points false)
      let after := keep (walkRemainder seg de seg.endTs points true)
      #[before, stay] ++ cutWalk after points steps name false trainAfter fuel

/-- Whether two stops of a walk are one: they lie at one place (`HERE_M`), and on the way
    between them he was never out of its reach, twice as far. Of the four such pairs in
    269 days three were rounds of a shop, 66 m at the furthest; the fourth lay 700 m on. -/
private def oneRound (a way b : Seg) (points : Array PointF) : Bool :=
  match a.centroidLat, a.centroidLon, b.centroidLat, b.centroidLon with
  | some la, some lo, some lb, some mo =>
    let near := fun (m : Float) (p : PointF) =>
      min (haversineMeters la lo p.lat p.lon) (haversineMeters lb mo p.lat p.lon) ≤ m
    let between := points.filter fun p => p.ts > way.startTs && p.ts < way.endTs
    haversineMeters la lo lb mo ≤ HERE_M && between.all (near (2 * HERE_M))
      && (!between.isEmpty || way.endTs - way.startTs < DWELL_MIN_S)
  | _, _, _, _ => false

/-- The pieces of one walk, the stops that are one (`oneRound`) joined. -/
private def joinRounds (seg : Seg) (pieces : Array Seg) (points : Array PointF) (name : Namer) : Array Seg :=
  pieces.foldl (init := #[]) fun out s =>
    match (if out.size < 2 then none else out[out.size - 2]?), out.back? with
    | some a, some way =>
      if segMode a == "stationary" && segMode s == "stationary" && oneRound a way s points then
        out.pop.pop.push (stopOver seg (sortedIn points a.startTs s.endTs) a.startTs s.endTs name)
      else out.push s
    | _, _ => out.push s

/-- Carve every held position of `DWELL_MIN_S` or more out of each walking
    segment as a stay. Next to a train only a stop reached on foot is carved;
    one against the train is its platform wait. -/
def splitWalksOnDwell (segments : Array Seg) (points : Array PointF)
    (steps : List FeasibilityStepPoint) (name : Namer) : Array Seg := Id.run do
  let mut out : Array Seg := #[]
  for hm_i : i in [0:segments.size] do
    let seg := segments[i]
    let nextTrain := if h1 : i + 1 < segments.size then segMode segments[i + 1] == "train" else false
    let prevTrain := if h0 : 0 < i then segMode (segments[i - 1]'(by have h1 : i < segments.size := hm_i.upper; omega)) == "train" else false
    if segMode seg != "walking" then out := out.push seg
    else out := out ++ joinRounds seg (cutWalk seg points steps name prevTrain nextTrain points.size) points name
  return out

end Dwell

section DwellGuards

open Dwell
open Shed (PointF)
open Verified.Geo.SegmentMerge (Seg)

private def dLat0 : Float := 51.52
private def dLon0 : Float := -0.13
private def dMlat : Float := 1 / 111320
/-- A fix `m` metres north of the origin. -/
private def dfx (ts : Int) (m : Float) (spd : Float := 4) : PointF :=
  { ts, lat := dLat0 + m * dMlat, lon := dLon0, speedKmh := spd }

-- North at 1.5 m/s for 5 min, held within 3 m for 5 min, north again for 10
-- min: one walk becomes walk | stay | walk, the stay spanning exactly the held
-- fixes. 45 m between walking fixes, so no two of them sit inside the radius.
private def STOP : Array PointF :=
  (Array.range 10).map (fun i => dfx (Int.ofNat i * 30) (Float.ofNat i * 45)) ++
  (Array.range 11).map (fun i => dfx (300 + Int.ofNat i * 30) (450 + (if i % 2 == 0 then 0 else 3)) 0.5) ++
  (Array.range 20).map (fun i => dfx (630 + Int.ofNat i * 30) (495 + Float.ofNat i * 45))
private def WALK : Seg := { startTs := 0, endTs := 1200, mode := "walking" }
private def unnamed : Namer := id
private def cut := splitWalksOnDwell #[WALK] STOP [] unnamed
#guard cut.map (fun s => (s.mode, s.startTs, s.endTs)) ==
  #[("walking", 0, 300), ("stationary", 300, 600), ("walking", 600, 1200)]
-- 19, not 20: `walkRemainder` counts `[startTs, endTs)`, its family's convention.
#guard (cut.map (·.pointCount)) == #[10, 11, 19]

-- The same stop walked through at 60 steps a minute: a frozen GPS, left alone.
private def marching : Array Verified.Geo.Worldline.FeasibilityStepPoint :=
  (Array.range 20).map fun i => { ts := Int.ofNat i * 60, steps := 60 }
#guard (splitWalksOnDwell #[WALK] STOP marching.toList unnamed).size == 1

-- Five minutes at a shelf, a turn through the aisles, five more 20 m on: one stop. The
-- same with a turn round the block is two.
private def SLOW : Float := 0.5
private def WALKED_M : Array Float := #[0, 45, 90, 135, 180, 225, 270, 315, 360, 405, 450, 495, 540, 585, 630, 675, 720, 765, 810, 855]
private def round_ (far : Float) : Array PointF :=
  let still := fun (from_ : Int) (atM : Float) => (Array.range 11).map fun i =>
    dfx (from_ + Int.ofNat i * 30) (if i % 2 == 0 then atM else atM + 3) SLOW
  (WALKED_M.extract 0 10).mapIdx (fun i m => dfx (Int.ofNat i * 30) m)
    ++ still 300 450
    ++ (Array.range 6).map (fun i => dfx (630 + Int.ofNat i * 30) (if i % 2 == 0 then 450 + far else 450 - far))
    ++ still 810 470
    ++ WALKED_M.mapIdx (fun i m => dfx (1140 + Int.ofNat i * 30) (515 + m))
private def turn (far : Float) : Array (String × Int × Int) :=
  (splitWalksOnDwell #[{ startTs := 0, endTs := 1740, mode := "walking" }] (round_ far) [] unnamed).map
    fun s => (s.mode, s.startTs, s.endTs)
#guard turn 60 == #[("walking", 0, 300), ("stationary", 300, 1110), ("walking", 1110, 1740)]
#guard turn 200 == #[("walking", 0, 300), ("stationary", 300, 600), ("walking", 600, 810), ("stationary", 810, 1110),
  ("walking", 1110, 1740)]

-- The stop is named through the injected namer, which sees the carved stay
-- itself — window and centroid — and hands back its place and identity.
private def shopAlpha : Namer := fun s =>
  { s with place := some "Shop Alpha", city := some "Townsville", focusPlaceId := some 7 }
#guard ((splitWalksOnDwell #[WALK] STOP [] shopAlpha)[1]!).place == some "Shop Alpha"
#guard ((splitWalksOnDwell #[WALK] STOP [] shopAlpha)[1]!).focusPlaceId == some 7
#guard ((splitWalksOnDwell #[WALK] STOP [] shopAlpha)[1]!).startTs == 300

-- A walk with a train on either side is left alone: its held position is a
-- platform wait, and the rail absorbers own it.
private def TRAIN : Seg := { startTs := 1200, endTs := 2400, mode := "train" }
#guard (splitWalksOnDwell #[WALK, TRAIN] STOP [] unnamed).size == 2

-- Two stops before a train: the first has the second between it and the
-- train, so it is carved however slow the walk; the second needs the stretch
-- to the train walked.
private def TWO_STOPS : Array PointF :=
  (Array.range 10).map (fun i => dfx (Int.ofNat i * 30) (Float.ofNat i * 45)) ++
  (Array.range 11).map (fun i => dfx (300 + Int.ofNat i * 30) (450 + (if i % 2 == 0 then 0 else 3)) 0.5) ++
  (Array.range 10).map (fun i => dfx (630 + Int.ofNat i * 30) (495 + Float.ofNat i * 45)) ++
  (Array.range 11).map (fun i => dfx (930 + Int.ofNat i * 30) (945 + (if i % 2 == 0 then 0 else 3)) 0.5) ++
  (Array.range 10).map (fun i => dfx (1260 + Int.ofNat i * 30) (990 + Float.ofNat i * 45))
private def WALK2 : Seg := { startTs := 0, endTs := 1560, mode := "walking" }
private def TRAIN2 : Seg := { startTs := 1560, endTs := 3000, mode := "train" }
private def modes (segs : Array Seg) : Array (String × Int × Int) :=
  segs.map fun s => (s.mode, s.startTs, s.endTs)
#guard modes (splitWalksOnDwell #[WALK2, TRAIN2] TWO_STOPS [] unnamed) ==
  #[("walking", 0, 300), ("stationary", 300, 600), ("walking", 600, 1560), ("train", 1560, 3000)]
-- Walked from the second stop to the train: it is a stop too.
private def toTrain : List Verified.Geo.Worldline.FeasibilityStepPoint :=
  (List.range 5).map fun i => { ts := 1260 + Int.ofNat i * 60, steps := 100 }
#guard modes (splitWalksOnDwell #[WALK2, TRAIN2] TWO_STOPS toTrain unnamed) ==
  #[("walking", 0, 300), ("stationary", 300, 600), ("walking", 600, 930),
    ("stationary", 930, 1230), ("walking", 1230, 1560), ("train", 1560, 3000)]

-- A held position under four minutes is a crossing, not a stop.
private def BRIEF : Array PointF :=
  (Array.range 10).map (fun i => dfx (Int.ofNat i * 30) (Float.ofNat i * 45)) ++
  (Array.range 5).map (fun i => dfx (300 + Int.ofNat i * 30) 450 0.5) ++
  (Array.range 20).map (fun i => dfx (450 + Int.ofNat i * 30) (495 + Float.ofNat i * 45))
#guard (splitWalksOnDwell #[{ WALK with endTs := 1020 }] BRIEF [] unnamed).size == 1

-- Not a walk: untouched.
#guard splitWalksOnDwell #[{ WALK with mode := "driving" }] STOP [] unnamed == #[{ WALK with mode := "driving" }]

end DwellGuards
