import Verified.Hsmm.Emissions
import Verified.Hsmm.Observation
import Verified.Hsmm.Duration
import Verified.Hsmm.SegmentEvidence
import Verified.Hsmm.StopCalls
import Verified.Hsmm.Packed
/-!
# Segment-level emissions

Heart rate and fix presence are properties of a stretch, not a minute (a
minute's heart rate correlates 0.8 with the next; a stay's fix share is nearly
all or nothing). Scored as independent minutes, a small bias compounds with
length, and a long stay a few beats nearer a vehicle's mean decodes as a ride.
So each is scored under a generative model:

* Heart rate: the segment's mean is drawn around the mode's (`hrTau`), minutes
  scatter around it (`sigmaW`) with lag-1 correlation `rho`, giving
  `nEff = n·(1−ρ)/(1+ρ)` and a closed-form marginal in count, sum and sum of
  squares. Asleep minutes have their own term.
* Fix presence: a per-mode chain (`obsMinute`), so a regime change costs one
  switch. Without a chain the share is Beta(`fixA`, `fixB`) and the sequence
  scores the beta-binomial, which splits a stay going from dark to lit. A
  train's fix is near a railway up to its own error (`TrainRail`).
* Net displacement between the bracketing fixes: lognormal speed for a ride,
  lognormal metres for a stay, plus a flat share `eps` up to `uMaxKmh`, so it is
  evidence, never a veto. It replaces `SegmentEvidence` for fitted modes.

Parameters are fitted on the narrated runs; a mode with none asserts nothing.
-/

namespace Verified.Hsmm.SegmentEmission

open Verified.Hsmm.Emissions (Mode)
open Verified.Hsmm.Observation (ObsRow)

private def ZERO : Float := 0
private def ONE : Float := 1
private def HALF : Float := 0.5
private def TWO : Float := 2
/-- The top of the outlier share's even spread of net speeds (km/h). -/
def DEFAULT_U_MAX_KMH : Float := 300
private def KM_M : Float := 1000
private def MIN_PER_H : Float := 60

structure ModeParams where
  hrMean : Float
  hrTau : Float
  fixA : Float
  fixB : Float
  deriving Inhabited

/-- A mode's net displacement: lognormal `(mu, sigma)` in log-space — of net
    speed in km/h for a ride, of displacement in metres for a stay — and the
    share `eps` outside it. -/
structure DispParams where
  mu : Float
  sigma : Float
  eps : Float
  deriving Inhabited

/-- Asleep heart rate as a segment-level random effect (`Params.asleep`). -/
structure SleepParams where
  hrMean : Float
  hrTau : Float
  sigmaW : Float
  rho : Float
  /-- The spread of a night's lag-1 heart-rate differences. Set, the night's
      level drifts (the night mean's prior plus the differences' likelihood),
      so a night is not cheaper split; zero is one constant level. -/
  diffSd : Float := ZERO
  deriving Inhabited

/-- What follows a walk and a ride inside a journey (`JourneyParams.next`), as
    log ratios counted on the narratives. The mode-to-mode matrix counts the
    outer day, where what follows a walk is mostly a stay; inside a journey a
    stay is only ever the wait for a ride. -/
structure NextLeg where
  /-- The wait for a ride against boarding it straight away. -/
  waitAfterWalk : Float
  /-- A wait, and another train, against the walk that follows a ride. -/
  waitAfterRide : Float
  rideAfterRide : Float
  deriving Inhabited

/-- `NextLeg` from the counts, by the rule of succession. -/
def NextLeg.ofCounts (walkRide walkWait rideWalk rideWait rideRide : Float) : NextLeg :=
  let ratio := fun (a b : Float) => Float.log ((a + ONE) / (b + ONE))
  { waitAfterWalk := ratio walkWait walkRide, waitAfterRide := ratio rideWait rideWalk
    rideAfterRide := ratio rideRide rideWalk }

/-- A passenger's steps in a minute: none with `zero`, else exponential with
    `mean`. -/
structure Steps where
  zero : Float
  mean : Float
  deriving Inhabited

def Steps.pdf (s : Steps) (steps : Float) : Float :=
  if steps == ZERO then s.zero else (ONE - s.zero) * Float.exp (ZERO - steps / s.mean) / s.mean

/-- What sets a platform wait's minutes apart from a stay's, fitted on the narrated
    ones (`fitPlatform`): a stay's are those of a home, with no railway by and a fix
    hardly ever lost. Its steps after the first minute stay a stay's: with a likelier
    law of its own every stay with steps in it, near a station, is a wait. -/
structure Platform where
  /-- The steps of its first minute: half of the waits begin with the last of the
      walk there. -/
  arrival : Steps
  /-- Its fixes, as `Params.obsChain` has a mode's. -/
  chain : Array (Array Float)
  /-- How often the pair across its end is the train's leaving
      (`RidePair.onFastKmh`). -/
  leaving : Float
  /-- How far its fixes' centre lies from its station's point (m, per axis), and
      the share of waits that lie anywhere within reach of it. -/
  spreadM : Float
  apart : Float
  deriving Inhabited

/-- The journey state's parameters (`Params.journey`). -/
structure JourneyParams where
  /-- The longest journey the inner pass considers (minutes); longer decodes as
      two. A table size, not a behaviour: the duration prior prices length, and
      the decode corpus fails loudly if a journey reaches this. The sweep grows
      with its square. -/
  maxJ : Nat
  /-- `log P(mode)` of a journey's first leg, per leg mode. -/
  firstLeg : List (Mode × Float)
  /-- `log P(mode)` of a journey's last leg, per leg mode. -/
  lastLeg : List (Mode × Float)
  /-- `log P(a journey continues into another)`: a journey longer than `maxJ`
      decodes as two back to back at this price; `−∞` forbids it. -/
  continueLog : Float := Verified.FloatConst.negInf
  /-- The platform wait as a leg (S1): on when the record fits its duration
      (`durationFits.wait`) and its minutes (`platform`). -/
  wait : Bool := false
  /-- A train leg's evidence at the stations it passes (`StopCalls`): on when
      the record fits it (`journey.stops`). -/
  stops : Option Verified.Hsmm.StopCalls.Params := none
  /-- What follows a walk and a ride; without it the mode-to-mode matrix says. -/
  next : Option NextLeg := none
  /-- How far (m) from its station a ride begins or ends, beside the fixes' own
      accuracy (`JourneyStations.edgeTable`); without it nothing is asked. -/
  edgeM : Option Float := none
  /-- A platform wait's minutes and where it lies. -/
  platform : Option Platform := none
  /-- How long a change of trains lasts, as the shape and rate of a gamma: the walk
      at a station from the ride that ended there to the next one or its wait
      (`Journey.Walk.at`). Without it such a walk is a dark one, and as long as any. -/
  change : Option (Float × Float) := none
  deriving Inhabited

/-- The train generator's evidence at a train leg's first minute, fitted
    (`fitTrainLine`):

* `vouchedShare`: `P(the generator vouches the ride's own line)`; a vouched
  line scores `log vouchedShare`, the rest share the remainder, and the chain
  names among vouched lines.
* `covered` / `uncovered`: the log ratio of coverage at a train leg's start to
  coverage at another mode's, once per leg (per minute would recount one
  window). -/
structure TrainLine where
  vouchedShare : Float
  covered : Float
  uncovered : Float
  deriving Inhabited

/-- A train's minute as fix presence and, given a fix, whether it reads near a
    railway (`Params.trainRail`). The train is on the track, so a fix reads
    elsewhere only by its own error: with probability
    `eps + (1 − eps)·exp(−coarseM / accuracy)`, where `coarseM` is the reported
    accuracy at which 1/e of fixes land past `RAIL_NEAR_M` and `eps` the share
    that jumped. Fitted on the narrated train minutes (`fitTrainRail`); a
    3-class chain cannot tell a sharp fix on a road from a coarse one in a
    tunnel, and priced both as a train's ordinary minute. -/
structure TrainRail where
  /-- `presence[prev][now]`, 0 no fix and 1 a fix. -/
  presence : Array (Array Float)
  coarseM : Float
  eps : Float
  deriving Inhabited

/-- Driving speed on a road whose limit the map tags (`Params.drivingLimit`):
    the moving speed is Gaussian about `mean`·limit with spread `sd`·limit,
    fitted on the narrated drives (`fitDrivingLimit`). One Gaussian in km/h for
    every road was a city's on a motorway and a motorway's in a city. -/
structure DrivingLimit where
  mean : Float
  sd : Float
  deriving Inhabited

/-- Steps taken aboard (`Params.aboard`), fitted on the narrated ride minutes
    (`fitAboard`): a quarter of a train's minutes at speed hold some, a tenth of
    a car's. A minute he was not carried through keeps the mode's own step prior,
    since steps there are a walk through the station or to the car, and what parts
    two rides: with the arriving minutes' own, every ride ended a minute late. -/
structure Aboard where
  /-- A minute he is carried into and out of. -/
  through : Steps
  /-- A minute he is carried off in. -/
  off : Steps
  /-- A ride's first minute, when he is carried into it: the steps before the
      doors closed. -/
  boarding : Option Steps := none
  /-- A minute he is carried through in a car or a bus. -/
  driving : Option Steps := none
  deriving Inhabited

/-- The one-minute pair across a ride's edges (`Params.ridePair`). Any other
    boundary is one at rest, and at that pair's price a ride ended a minute late
    rather than while the train still moved. -/
structure RidePair where
  /-- Out of a ride: exponential, with a share uniform over 0–`uMaxKmh`. -/
  offMeanKmh : Float
  offEps : Float
  /-- From a walk into a ride: the train mostly stands a while, and in a share of
      them leaves at once; an exponential each. -/
  onSlowKmh : Float
  onFastKmh : Float
  onFastShare : Float
  deriving Inhabited

structure Params where
  sigmaW : Float
  rho : Float
  byMode : List (Mode × ModeParams)
  disp : List (Mode × DispParams) := []
  uMaxKmh : Float := DEFAULT_U_MAX_KMH
  /-- A minute's speed is the mode's Gaussian with this share of outliers spread
      evenly over 0–`uMaxKmh` (a fix that jumped): one bad fix must not outvote
      the steps and the minutes around it. -/
  speedEps : List (Mode × Float) := []
  /-- The pair across a boundary as an exponential of
      this mean (km/h, fitted on the narrated boundaries) instead of uniform. -/
  pairBoundaryMeanKmh : Option Float := none
  /-- The boundary pair's outlier share, uniform over 0–`uMaxKmh`. -/
  pairBoundaryEps : Option Float := none
  /-- The pair across a ride's edges; without it the shared one. -/
  ridePair : Option RidePair := none
  /-- A minute as no fix, a fix within `RAIL_NEAR_M` of a railway, or a fix
      elsewhere, scored by a 3×3 chain per mode on the minute before: fix
      presence and rail adjacency together. A listed mode skips the
      beta-binomial. -/
  obsChain : List (Mode × Array (Array Float)) := []
  /-- The train's minute in place of its `obsChain` row. -/
  trainRail : Option TrainRail := none
  /-- Driving speed as a share of the road's limit, where one is known. -/
  drivingLimit : Option DrivingLimit := none
  /-- Steps aboard a train; without it every train minute has the mode's prior. -/
  aboard : Option Aboard := none
  /-- Asleep minutes' heart rate per segment, one physiology for every state
      (`hrMean`, `hrTau`, `sigmaW`, `rho`). A state-dependent per-minute mean
      made a night at Home want to become a placeless stay at waking. -/
  asleep : Option SleepParams := none
  /-- A stay at no listed place has a latent centre with a Gaussian prior of
      this bandwidth (m) around each listed place, integrated out once per
      segment (`centreScore`), so the cost does not grow with the stay. -/
  unlistedCentre : Option Float := none
  /-- Moving about inside the stay's listed place (`Assemble.stayMoveTable`):
      the chances a still minute is followed by a moving one and a moving by a
      moving. A moving minute's steps score as a walk's; place and levels stay. -/
  stayMove : Option (Float × Float) := none
  /-- What the train generator knows at a train's start (`TrainLine`); without
      it a train's line is an even split. -/
  trainLine : Option TrainLine := none
  /-- The journey state: one outer-trellis segment whose cell is the best leg
      path over its window (`Journey`), with levels drawn once per journey
      (`byMode`'s `unknown`) and the `unknown` duration fit. `firstLeg` and
      `lastLeg` are the narrated `log P(mode)` of its first and last leg. -/
  journey : Option JourneyParams := none
  deriving Inhabited

/-- Prefix sums over the day's minutes: awake heart-rate count, sum and sum of
    squares, and the count of minutes with a fix. Index `i` covers `[0, i)`. -/
structure Prefix where
  hrN : Array Float
  hrSum : Array Float
  hrSq : Array Float
  fixN : Array Float
  /-- The same three for the asleep minutes. -/
  bedN : Array Float := #[ZERO]
  bedSum : Array Float := #[ZERO]
  bedSq : Array Float := #[ZERO]
  /-- The lit minutes' positions in local metres, each weighted by the inverse
      of its variance (`withPositions`): the weights, the weighted x and y,
      and the weighted squared radius. -/
  posW : Array Float := #[ZERO]
  posWX : Array Float := #[ZERO]
  posWY : Array Float := #[ZERO]
  posWRR : Array Float := #[ZERO]
  /-- The awake runs, `[runStart, runEnd)` minute indices, and per minute its
      run (the next one, in bed). A sleep resets the awake heart-rate level, so
      a segment pays one level term per run it spans. -/
  runStart : Array Nat := #[]
  runEnd : Array Nat := #[]
  runOf : Array Nat := #[]
  /-- The asleep minutes' squared lag-1 heart-rate differences and their
      count, cumulative over the pair ending at each minute. -/
  bedDiffSq : Array Float := #[ZERO]
  bedDiffN : Array Float := #[ZERO]
  deriving Inhabited

private def METRES_PER_DEGREE : Float := 111320
private def RADIANS_PER_DEGREE : Float := 0.017453292519943295

/-- A point in metres east and north of `ref`, flat around it. -/
def localXY (ref : Float × Float) (lat lon : Float) : Float × Float :=
  ((lon - ref.2) * METRES_PER_DEGREE * Float.cos (ref.1 * RADIANS_PER_DEGREE),
   (lat - ref.1) * METRES_PER_DEGREE)

/-- The position prefix sums: each lit minute's aggregate at weight
    `1 / (sigmaM² + accuracy²)`, the accuracy its own reported one or
    `accDefaultM`. -/
def withPositions (p : Prefix) (obs : Array ObsRow) (ref : Float × Float)
    (sigmaM accDefaultM : Float) : Prefix := Id.run do
  let mut w := #[ZERO]
  let mut wx := #[ZERO]
  let mut wy := #[ZERO]
  let mut wrr := #[ZERO]
  for o in obs do
    let (dw, dx, dy, drr) := match o.gps with
      | some g =>
        let (x, y) := localXY ref g.lat g.lon
        let acc := g.accuracyM.getD accDefaultM
        let k := ONE / (sigmaM * sigmaM + acc * acc)
        (k, k * x, k * y, k * (x * x + y * y))
      | none => (ZERO, ZERO, ZERO, ZERO)
    w := w.push (w.back?.getD ZERO + dw)
    wx := wx.push (wx.back?.getD ZERO + dx)
    wy := wy.push (wy.back?.getD ZERO + dy)
    wrr := wrr.push (wrr.back?.getD ZERO + drr)
  return { p with posW := w, posWX := wx, posWY := wy, posWRR := wrr }

/-- The listed places in local metres: the centres of the unlisted place's
    prior (`centreScore`). -/
def placesLocal (ref : Float × Float) (coords : List (Float × Float)) : Array (Float × Float) :=
  (coords.map fun (lat, lon) => localXY ref lat lon).toArray

/-- The day's first fix, the origin of the local metres. -/
def refOf (obs : Array ObsRow) : Float × Float :=
  (obs.findSome? (·.gps.map fun g => (g.lat, g.lon))).getD (ZERO, ZERO)

def prefixOf (obs : Array ObsRow) : Prefix := Id.run do
  let mut p : Prefix := { hrN := #[ZERO], hrSum := #[ZERO], hrSq := #[ZERO], fixN := #[ZERO] }
  let mut prevBed : Option Float := none
  for o in obs do
    let (n, s, q, bn, bs, bq) := match o.hr with
      | some h => if o.inBed then (ZERO, ZERO, ZERO, ONE, h, h * h) else (ONE, h, h * h, ZERO, ZERO, ZERO)
      | none => (ZERO, ZERO, ZERO, ZERO, ZERO, ZERO)
    let (dq, dn) := match o.hr, prevBed with
      | some h, some hp => if o.inBed then ((h - hp) * (h - hp), ONE) else (ZERO, ZERO)
      | _, _ => (ZERO, ZERO)
    prevBed := match o.hr with | some h => if o.inBed then some h else none | none => none
    p := { p with
           bedDiffSq := p.bedDiffSq.push (p.bedDiffSq.back?.getD 0 + dq),
           bedDiffN := p.bedDiffN.push (p.bedDiffN.back?.getD 0 + dn),
           hrN := p.hrN.push (p.hrN.back?.getD 0 + n), hrSum := p.hrSum.push (p.hrSum.back?.getD 0 + s),
           hrSq := p.hrSq.push (p.hrSq.back?.getD 0 + q),
           fixN := p.fixN.push (p.fixN.back?.getD 0 + (if o.gps.isSome then ONE else ZERO)),
           bedN := p.bedN.push (p.bedN.back?.getD 0 + bn), bedSum := p.bedSum.push (p.bedSum.back?.getD 0 + bs),
           bedSq := p.bedSq.push (p.bedSq.back?.getD 0 + bq) }
  -- The awake runs.
  let mut runStart : Array Nat := #[]
  let mut runEnd : Array Nat := #[]
  let mut runOf : Array Nat := #[]
  let mut open_ := false
  for (o, t) in obs.zipIdx do
    if o.inBed then
      if open_ then
        runEnd := runEnd.push t
        open_ := false
      runOf := runOf.push runStart.size
    else
      if !open_ then
        runStart := runStart.push t
        open_ := true
      runOf := runOf.push (runStart.size - 1)
  if open_ then runEnd := runEnd.push obs.size
  return { p with runStart, runEnd, runOf }

/-- A segment's sufficient statistics. -/
structure Stats where
  n : Float
  hrN : Float
  hrSum : Float
  hrSq : Float
  fixN : Float
  /-- The asleep minutes' heart-rate count, sum and sum of squares. -/
  bedN : Float := ZERO
  bedSum : Float := ZERO
  bedSq : Float := ZERO
  /-- The lit minutes' weighted positions (`Prefix.posW` and the rest). -/
  posW : Float := ZERO
  posWX : Float := ZERO
  posWY : Float := ZERO
  posWRR : Float := ZERO
  /-- The same weighted sums over the lit minutes just outside the segment
      (the one before it and the one after): where the neighbouring segments
      left the wearer, the anchor. -/
  anchorW : Float := ZERO
  anchorWX : Float := ZERO
  anchorWY : Float := ZERO
  /-- The segment's minutes `[lo, hi)`, for the terms tabulated per state
      (the pair tables). -/
  lo : Nat := 0
  hi : Nat := 0
  /-- The awake heart-rate count, sum and sum of squares of each awake run
      the segment spans, when it spans more than one (`Prefix.runStart`);
      empty otherwise, and the level is one over the segment. -/
  runs : Array (Float × Float × Float) := #[]
  /-- The asleep minutes' squared lag-1 differences and their count, over
      the pairs inside the segment. -/
  bedDiffSq : Float := ZERO
  bedDiffN : Float := ZERO
/-- A prefix array's share of the minute before `[lo, hi)` and the minute
    after it; a minute off the day adds nothing. -/
private def outside (a : Array Float) (lo hi : Nat) : Float :=
  let one := fun (i : Nat) => match a[i]?, a[i + 1]? with
    | some x, some y => y - x
    | _, _ => ZERO
  (if lo == 0 then ZERO else one (lo - 1)) + one hi

/-- The segment of length `d` ending at minute `e`. -/
def statsAt (p : Prefix) (d e : Nat) : Stats :=
  let hi := e + 1
  let lo := hi - d
  let get := fun (a : Array Float) (i : Nat) => a[i]?.getD ZERO
  ⟨Verified.FloatConst.natToFloat d,
   get p.hrN hi - get p.hrN lo, get p.hrSum hi - get p.hrSum lo,
   get p.hrSq hi - get p.hrSq lo, get p.fixN hi - get p.fixN lo,
   get p.bedN hi - get p.bedN lo, get p.bedSum hi - get p.bedSum lo,
   get p.bedSq hi - get p.bedSq lo,
   get p.posW hi - get p.posW lo, get p.posWX hi - get p.posWX lo,
   get p.posWY hi - get p.posWY lo, get p.posWRR hi - get p.posWRR lo,
   -- Minute `lo - 1` and minute `hi`, each `0` when dark or off the day.
   outside p.posW lo hi, outside p.posWX lo hi, outside p.posWY lo hi, lo, hi,
   awakeRuns p lo hi,
   -- The pairs ending inside the segment: the prefix at `hi` less the one
   -- at `lo + 1`.
   get p.bedDiffSq hi - get p.bedDiffSq (lo + 1), get p.bedDiffN hi - get p.bedDiffN (lo + 1)⟩
where
  /-- The awake runs `[lo, hi)` spans, each's heart-rate statistics, when
      there are two or more. -/
  awakeRuns (p : Prefix) (lo hi : Nat) : Array (Float × Float × Float) := Id.run do
    if p.runStart.isEmpty then return #[]
    let get := fun (a : Array Float) (i : Nat) => a[i]?.getD ZERO
    let mut k := p.runOf[lo]?.getD p.runStart.size
    let mut pieces : Array (Float × Float × Float) := #[]
    while k < p.runStart.size && p.runStart[k]! < hi do
      let a := max lo p.runStart[k]!
      let b := min hi (p.runEnd[k]?.getD hi)
      if b > a then
        pieces := pieces.push (get p.hrN b - get p.hrN a, get p.hrSum b - get p.hrSum a, get p.hrSq b - get p.hrSq a)
      k := k + 1
    return if pieces.size ≥ 2 then pieces else #[]

private def TWO_PI : Float := 6.283185307179586

def logBeta (a b : Float) : Float :=
  Duration.logGamma a + Duration.logGamma b - Duration.logGamma (a + b)

/-- The marginal log-likelihood of `n` correlated minutes (sum `sum`, sum of
    squares `sq`) whose mean is a draw around `hrMean` with spread `hrTau`,
    scattering with `sigmaW` and lag-1 `rho`. -/
def hrMarginal (sigmaW rho hrMean hrTau n sum sq : Float) : Float :=
  if n < ONE then ZERO
  else
    let mean := sum / n
    let ssw := max ZERO (sq - n * mean * mean)
    let w := (ONE - rho) / (ONE + rho)
    let nEff := max ONE (n * w)
    let s2 := sigmaW * sigmaW
    let within := -HALF * (nEff - ONE) * Float.log (TWO_PI * s2) - w * ssw / (TWO * s2)
    let v := hrTau * hrTau + s2 / nEff
    let between := -HALF * Float.log (TWO_PI * v) - (mean - hrMean) * (mean - hrMean) / (TWO * v)
    within + between

/-- The segment's awake heart-rate marginal under one mode. -/
def hrScore (p : Params) (m : ModeParams) (st : Stats) : Float :=
  hrMarginal p.sigmaW p.rho m.hrMean m.hrTau st.hrN st.hrSum st.hrSq

/-- A stay at no listed place, its centre `μ` integrated out: fixes scatter
    around `μ` at weight `w = 1/σ²`, and `μ` is a Gaussian of bandwidth `h`
    around each of the `K` listed places (lit stays beyond 150 m of a place lie
    within 700 m of one). With `W = Σw`, weighted centroid `x̄` and scatter `S`,
    `∫ Π N(x; μ, 1/w) (1/K) Σ_k N(μ; P_k, h²) dμ
       = e^{−S/2} · (2π/W) · (1/K) Σ_k N(x̄; P_k, h² + 1/W)`.
    `0` with no lit minute or no place. Each fix is floored at
    `PLACE_DISTANCE_FLOOR`, or a stay spanning a day's travel would overflow
    the packed trellis. -/
def centreScore (st : Stats) (h : Float) (places : Array (Float × Float))
    (anchored : Bool := false) : Float :=
  if st.posW ≤ ZERO || places.isEmpty then ZERO else
  let xb := st.posWX / st.posW
  let yb := st.posWY / st.posW
  let scatter := max ZERO (st.posWRR - (st.posWX * st.posWX + st.posWY * st.posWY) / st.posW)
  if anchored && st.anchorW > ZERO then
    -- `∫ Π N(x; μ, 1/w) N(μ; a, 1/Wa) dμ = e^{−S/2}·(2π/W)·N(x̄; a, 1/Wa + 1/W)`.
    let ax := st.anchorWX / st.anchorW
    let ay := st.anchorWY / st.anchorW
    let va := ONE / st.anchorW + ONE / st.posW
    let g := ZERO - HALF * scatter + Float.log (TWO_PI / st.posW) - Float.log (TWO_PI * va)
      - ((xb - ax) * (xb - ax) + (yb - ay) * (yb - ay)) / (TWO * va)
    max g (Verified.Hsmm.Emissions.PLACE_DISTANCE_FLOOR * st.fixN)
  else
  let v := h * h + ONE / st.posW
  let r2 := fun (p : Float × Float) => (xb - p.1) * (xb - p.1) + (yb - p.2) * (yb - p.2)
  let near := places.foldl (fun a p => min a (r2 p)) (r2 places[0]!)
  -- log Σ_k exp(−r_k²/2v), taken from the nearest place so nothing underflows.
  let lse := Float.log (places.foldl (fun a p => a + Float.exp ((near - r2 p) / (TWO * v))) ZERO)
    - near / (TWO * v)
  let gauss := ZERO - HALF * scatter + Float.log (TWO_PI / st.posW)
    - Float.log (Verified.FloatConst.natToFloat places.size) - Float.log (TWO_PI * v) + lse
  max gauss (Verified.Hsmm.Emissions.PLACE_DISTANCE_FLOOR * st.fixN)

/-- The segment's asleep heart-rate marginal, the same for every state
    (`Params.asleep`); `0` without it. -/
def sleepScore (p : Params) (st : Stats) : Float :=
  match p.asleep with
  | some sp =>
    if sp.diffSd > ZERO then
      -- A drifting level: the night mean's prior, and each lag-1 difference
      -- a draw of spread `diffSd`; nothing charges the drift itself.
      if st.bedN < ONE then ZERO else
      let mean := st.bedSum / st.bedN
      let v := sp.hrTau * sp.hrTau
      let between := -HALF * Float.log (TWO_PI * v) - (mean - sp.hrMean) * (mean - sp.hrMean) / (TWO * v)
      let d2 := sp.diffSd * sp.diffSd
      between + st.bedDiffN * (-HALF * Float.log (TWO_PI * d2)) - st.bedDiffSq / (TWO * d2)
    else hrMarginal sp.sigmaW sp.rho sp.hrMean sp.hrTau st.bedN st.bedSum st.bedSq
  | none => ZERO

/-- The segment's fix-presence sequence log-probability under one mode. -/
def fixScore (m : ModeParams) (st : Stats) : Float :=
  logBeta (st.fixN + m.fixA) (st.n - st.fixN + m.fixB) - logBeta m.fixA m.fixB

private def SQRT_TWO_PI : Float := 2.5066282746310002

private def logNormalDensity (x mu sigma : Float) : Float :=
  let z := (Float.log x - mu) / sigma
  Float.exp (-HALF * z * z) / (x * sigma * SQRT_TWO_PI)

/-- The net-displacement score of a window under mode `mode`'s fitted
parameters `q`, over the minutes between its fixes. A train fills only as many of
those outside the segment as its usual speed asks for: he waits for it and walks
from it, and with their minutes counted a ride in the dark is a slow drive. -/
@[inline] def dispScoreWith (p : Params) (mode : Mode) (q : DispParams) (d : Nat)
    (w : SegmentEvidence.Window) : Float :=
  let slopMin := Float.sqrt w.slopVar / SegmentEvidence.SLOP_SPEED_M_PER_MIN
  let own := Verified.FloatConst.natToFloat d / MIN_PER_H
  let all := (Verified.FloatConst.natToFloat d + slopMin) / MIN_PER_H
  let dist := max w.dispM ONE
  let hours := if mode == .train then min (max own (dist / KM_M / Float.exp q.mu)) all else all
  let main := if mode == .stationary then logNormalDensity dist q.mu q.sigma
    else logNormalDensity (dist / KM_M / hours) q.mu q.sigma / (hours * KM_M)
  Float.log ((ONE - q.eps) * main + q.eps / (p.uMaxKmh * hours * KM_M))

/-- Every fitted mode's displacement density of a window, in `p.disp`'s order,
    and the flat component; built once per `(d, e)` for every class. -/
def dispVector (p : Params) (d : Nat) (w : SegmentEvidence.Window) : FloatArray × Float := Id.run do
  -- A mode with no fitted displacement is the flat component alone, so a
  -- one-minute "flight" that went nowhere is no free bridge between stays.
  let flat := Float.log (ONE / (p.uMaxKmh * (Verified.FloatConst.natToFloat d / MIN_PER_H) * KM_M))
  let mut vals := FloatArray.emptyWithCapacity p.disp.length
  for (m, q) in p.disp do
    vals := vals.push (dispScoreWith p m q d w)
  return (vals, flat)

/-- The posterior of `mode` from a built `dispVector`, summed in a fixed order. -/
def dispPosteriorFrom (p : Params) (mode : Mode) (v : FloatArray × Float) : Float := Id.run do
  let (vals, flat) := v
  let n := vals.size
  let mut own := flat
  let mut found := false
  let mut i := 0
  for (m, _) in p.disp do
    if !found && m == mode then
      own := vals.get! i
      found := true
    i := i + 1
  let mut mx := own
  for k in [0:n] do
    mx := max mx (vals.get! k)
  mx := max mx flat
  let mut acc := ZERO
  for k in [0:n] do
    acc := acc + Float.exp (vals.get! k - mx)
  acc := acc + Float.exp (flat - mx)
  return own - (mx + Float.log acc)

/-- A `dispVector` with its log-sum, which no mode changes: built once per
    `(d, e)`, so each class pays only for its own entry. -/
structure DispVec where
  vals : FloatArray
  flat : Float
  /-- `mx + log Σ exp (· − mx)` as `dispPosteriorFrom` sums it. NaN when an
      entry is NaN or every entry is `−∞`; then the posterior is taken the
      long way. -/
  lse : Float

/-- The log-sum of `v`, in `dispPosteriorFrom`'s order. Its maximum starts
    from `−∞` where that one starts from the mode's own entry, which is one of
    the entries, so without a NaN the two maxima are the same double. -/
def dispPrep (v : FloatArray × Float) : DispVec := Id.run do
  let (vals, flat) := v
  let n := vals.size
  let mut mx := Verified.FloatConst.negInf
  for k in [0:n] do
    mx := max mx (vals.get! k)
  mx := max mx flat
  let mut acc := ZERO
  for k in [0:n] do
    acc := acc + Float.exp (vals.get! k - mx)
  acc := acc + Float.exp (flat - mx)
  return { vals, flat, lse := mx + Float.log acc }

/-- `dispPosteriorFrom` over a prepared vector. -/
def dispPosteriorPrep (p : Params) (mode : Mode) (v : DispVec) : Float :=
  if v.lse.isNaN then dispPosteriorFrom p mode (v.vals, v.flat) else
  let i := dispIdx mode p.disp 0
  (if i < v.vals.size then v.vals.get! i else v.flat) - v.lse
where
  /-- The position of `mode`'s first entry in `p.disp`, past the end for none. -/
  dispIdx (mode : Mode) : List (Mode × DispParams) → Nat → Nat
    | [], i => i + p.disp.length
    | (m, _) :: rest, i => if m == mode then i else dispIdx mode rest (i + 1)

private def dvT : FloatArray × Float := (⟨#[-3.5, -0.25, -7]⟩, -2)
private def dvInf : FloatArray × Float := (⟨#[Verified.FloatConst.negInf]⟩, Verified.FloatConst.negInf)
private def dvNaN : FloatArray × Float := (⟨#[0.0 / 0.0, -1]⟩, -2)
private def pDispT : Params :=
  { (default : Params) with disp := [(.walking, default), (.train, default), (.walking, default)] }
#guard [Mode.walking, .train, .stationary].all fun m =>
  dispPosteriorPrep pDispT m (dispPrep dvT) == dispPosteriorFrom pDispT m dvT
#guard [Mode.walking, .stationary].all fun m =>
  let a := dispPosteriorPrep pDispT m (dispPrep dvInf)
  let b := dispPosteriorFrom pDispT m dvInf
  a.isNaN && b.isNaN
#guard [Mode.walking, .train, .stationary].all fun m =>
  let a := dispPosteriorPrep pDispT m (dispPrep dvNaN)
  let b := dispPosteriorFrom pDispT m dvNaN
  (a.isNaN && b.isNaN) || a == b

/-- `log f_mode(D) − log Σ_m f_m(D)`: the mode's posterior given net
    displacement under a flat prior. A raw density charged every extra segment
    about `−log(scale)`; this is at most `0`. `0` without bracketing fixes. -/
def dispPosteriorScore (p : Params) (mode : Mode) (d : Nat) (w : Option SegmentEvidence.Window) : Float :=
  match w with
  | none => ZERO
  | some w' => dispPosteriorFrom p mode (dispVector p d w')

/-- Within GPS noise of a railway: 99% of fixes fall within 31 m of the truth. -/
def RAIL_NEAR_M : Float := 30
private def ONE_THIRD : Float := 1 / 3

/-- A minute's class for `obsChain`: 0 no fix, 1 a fix near a railway, 2 a fix elsewhere. -/
def obsClass (o : ObsRow) : Nat :=
  match o.gps with
  | none => 0
  | some _ => match o.railDistM with
    | some d => if d < RAIL_NEAR_M then 1 else 2
    | none => 2

/-- A minute's class under a chain, given the minute before (`none` at the day's
    first minute: a third). -/
def chainMinute (m : Array (Array Float)) (cls : Nat) (prev : Option Nat) : Float :=
  match prev with
  | some i => Float.log (((m[i]?).bind (·[cls]?)).getD ONE_THIRD)
  | none => Float.log ONE_THIRD

/-- `chainMinute` under the mode's chain; `none` when it has none. -/
def obsMinute (p : Params) (mode : Mode) (cls : Nat) (prev : Option Nat) : Option Float :=
  (p.obsChain.find? (·.1 == mode)).map fun (_, m) => chainMinute m cls prev

private def TWO_THIRDS : Float := 2 / 3
private def ONE_HALF : Float := 1 / 2

/-- `P(a train's fix of this accuracy reads elsewhere)`. -/
def trainElsewhere (tr : TrainRail) (accuracyM : Float) : Float :=
  tr.eps + (ONE - tr.eps) * Float.exp (-tr.coarseM / accuracyM)

/-- A train's minute under `TrainRail`, given the minute before (`none` at the
    day's first minute: a third dark, as the chains start). Adjacency is scored
    only where it was observed: a fix with an accuracy, on a minute the
    proximity table held. -/
def trainRailMinute (tr : TrainRail) (o : ObsRow) (prev : Option ObsRow) : Float :=
  let now := if o.gps.isSome then 1 else 0
  let presence := match prev with
    | some p => Float.log (((tr.presence[if p.gps.isSome then 1 else 0]?).bind (·[now]?)).getD ONE_HALF)
    | none => Float.log (if o.gps.isSome then TWO_THIRDS else ONE_THIRD)
  let adjacency := match o.gps.bind (·.accuracyM) with
    | some a =>
      if (o.proxKnown || o.railDistM.isSome) && a > ZERO then
        let pe := trainElsewhere tr a
        Float.log (if obsClass o == 1 then ONE - pe else pe)
      else ZERO
    | none => ZERO
  presence + adjacency

/-- What the speed outlier share adds to a minute whose Gaussian speed term is
    `gauss`: `log((1−ε)·e^gauss + ε/uMax) − gauss`. `0` without a share. -/
def speedRobust (p : Params) (mode : Mode) (gauss : Float) : Float :=
  match p.speedEps.find? (·.1 == mode) with
  | some (_, eps) => Float.log ((ONE - eps) * Float.exp gauss + eps / p.uMaxKmh) - gauss
  | none => ZERO

def score (p : Params) (mode : Mode) (st : Stats) : Float :=
  sleepScore p st
    + match p.byMode.find? (·.1 == mode) with
      | some (_, m) => hrScore p m st + fixScore m st
      | none => ZERO

/-! ### Tabulated

Every count is a whole number no larger than the day, so the log-gamma and log
terms are tabulated per day per mode. `scorePrepared` equals `score`
(guarded). -/

structure ModeTable where
  mode : Mode
  m : ModeParams
  /-- `logGamma (k + a)`, `logGamma (k + b)`, `logGamma (k + a + b)` for `k ≤ N`. -/
  lgA : Array Float
  lgB : Array Float
  lgAB : Array Float
  lbAB : Float
  /-- Per heart-rate count: `log (2π·v)` and `1 / (2v)` of the segment mean's variance. -/
  logTwoPiV : Array Float
  invTwoV : Array Float

/-- A mode's slot in the per-mode arrays below. -/
def modeSlot : Mode → Nat
  | .stationary => 0 | .walking => 1 | .cycling => 2 | .driving => 3
  | .train => 4 | .plane => 5 | .unknown => 6
def MODE_SLOTS : Nat := 7

structure Prepared where
  p : Params
  /-- Per heart-rate count: the within-segment term's constant part. -/
  withinConst : Array Float
  tables : List ModeTable
  /-- `tables` by `modeSlot`: the first table of each mode, read per cell
      without walking the list. -/
  tableOf : Array (Option ModeTable) := Array.replicate MODE_SLOTS none
  /-- Whether `p.obsChain` has a chain for the mode, by `modeSlot`. -/
  chainOf : Array Bool := Array.replicate MODE_SLOTS false

def prepare (p : Params) (N : Nat) : Prepared :=
  let w := (ONE - p.rho) / (ONE + p.rho)
  let s2 := p.sigmaW * p.sigmaW
  let nEffAt := fun (k : Nat) => max ONE (Verified.FloatConst.natToFloat k * w)
  let ks := Array.range (N + 1)
  let base : Prepared := {
    p := p
    withinConst := ks.map fun k => -HALF * (nEffAt k - ONE) * Float.log (TWO_PI * s2)
    tables := p.byMode.map fun (mode, m) =>
      let vAt := fun (k : Nat) => m.hrTau * m.hrTau + s2 / nEffAt k
      { mode, m
        lgA := ks.map fun k => Duration.logGamma (Verified.FloatConst.natToFloat k + m.fixA)
        lgB := ks.map fun k => Duration.logGamma (Verified.FloatConst.natToFloat k + m.fixB)
        lgAB := ks.map fun k => Duration.logGamma (Verified.FloatConst.natToFloat k + m.fixA + m.fixB)
        lbAB := logBeta m.fixA m.fixB
        logTwoPiV := ks.map fun k => Float.log (TWO_PI * vAt k)
        invTwoV := ks.map fun k => ONE / (TWO * vAt k) } }
  { base with
    tableOf := base.tables.foldl (fun acc t =>
      let i := modeSlot t.mode
      if (acc[i]!).isSome then acc else acc.set! i (some t)) (Array.replicate MODE_SLOTS none)
    chainOf := p.obsChain.foldl (fun acc (m, _) => acc.set! (modeSlot m) true) (Array.replicate MODE_SLOTS false) }

private def idx (x : Float) : Nat := (x + HALF).toUInt64.toNat

/-- `scorePrepared`'s two mode-table terms apart: the fix-presence term and
    the heart-rate level. A journey's legs keep the first (a ride is dark, a
    walk lit — the leg's own fact) and the journey draws the second once. -/
@[inline] def scorePreparedParts (q : Prepared) (mode : Mode) (st : Stats) : Float × Float :=
  match q.tableOf[modeSlot mode]! with
  | none => (ZERO, ZERO)
  | some t =>
    let n := idx st.n
    let k := idx st.fixN
    let fix := if q.chainOf[modeSlot mode]! then ZERO
      else t.lgA.getD k ZERO + t.lgB.getD (n - k) ZERO - t.lgAB.getD n ZERO - t.lbAB
    let level := fun (hrN hrSum hrSq : Float) =>
      let hn := idx hrN
      if hn == 0 then ZERO else
      let mean := hrSum / hrN
      let ssw := max ZERO (hrSq - hrN * mean * mean)
      let w := (ONE - q.p.rho) / (ONE + q.p.rho)
      let s2 := q.p.sigmaW * q.p.sigmaW
      q.withinConst.getD hn ZERO - w * ssw / (TWO * s2)
        - HALF * t.logTwoPiV.getD hn ZERO - (mean - t.m.hrMean) * (mean - t.m.hrMean) * t.invTwoV.getD hn ZERO
    -- One level per awake run the segment spans: a sleep resets it.
    let hr := if st.runs.isEmpty then level st.hrN st.hrSum st.hrSq
      else st.runs.foldl (fun acc (n, sm, sq) => acc + level n sm sq) ZERO
    (fix, hr)

def scorePrepared (q : Prepared) (mode : Mode) (st : Stats) : Float :=
  let (fix, hr) := scorePreparedParts q mode st
  sleepScore q.p st + fix + hr

-- A train's minute on the track, at the fitted shape's order of magnitude.
private def trT : TrainRail := { presence := #[#[0.9, 0.1], #[0.05, 0.95]], coarseM := 190, eps := 0.014 }
private def fixT (acc : Option Float) (rail : Option Float) (known : Bool) : ObsRow :=
  { ts := 0, gps := some { lat := 0, lon := 0, speedKmh := 60, accuracyM := acc }, hr := none, cadence := none,
    hourLocal := 12, dayOfWeekLocal := 1, inBed := false, roadDistM := some 2, railDistM := rail,
    proxKnown := known, prevGpsFix := none, nextGpsFix := none }
private def onTrack := fixT (some 5) (some 4) true
-- A sharp fix on a road with no railway in range is a jumped fix or no train: under 2%.
#guard trainRailMinute trT (fixT (some 5) none true) (some onTrack) < Float.log 0.02
-- The same fix on the track costs its presence and next to nothing more.
#guard trainRailMinute trT onTrack (some onTrack) > Float.log 0.9
-- A coarse fix elsewhere is a tunnel's ordinary minute.
#guard trainRailMinute trT (fixT (some 400) none true) (some onTrack) > Float.log 0.5
-- Unasked ground and a fix without an accuracy say nothing about the track.
#guard trainRailMinute trT (fixT (some 5) none false) (some onTrack) == Float.log 0.95
#guard trainRailMinute trT (fixT none none true) (some onTrack) == Float.log 0.95
-- The elsewhere share grows with the fix's error and never leaves (eps, 1).
#guard trainElsewhere trT 5 < trainElsewhere trT 50 && trainElsewhere trT 50 < trainElsewhere trT 500
#guard trainElsewhere trT 0.001 == 0.014 && trainElsewhere trT 1e9 < 1

-- A dark five-hour stretch is a stay's, not a ride's; a lit one a walk's.
private def pTest : Params :=
  { sigmaW := 8, rho := 0.8
    byMode := [(.stationary, ⟨84, 9, 0.09, 0.064⟩), (.train, ⟨89, 9, 2.55, 1.04⟩)]
    disp := [(.stationary, ⟨3.5, 1.5, 0.006⟩), (.train, ⟨3.4, 0.6, 0.025⟩)] }
#guard score pTest .stationary ⟨300, 0, 0, 0, 0, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩ > score pTest .train ⟨300, 0, 0, 0, 0, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩ + 10
#guard score pTest .stationary ⟨300, 0, 0, 0, 300, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩ > score pTest .train ⟨300, 0, 0, 0, 300, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩ - 1
#guard score pTest .walking ⟨300, 0, 0, 0, 0, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩ == 0
-- An 84-minute café at 30 m scatter, 150 m place radius, 300 m from the
-- nearest of three listed places at a 300 m bandwidth: a few nats of scatter
-- and one Occam factor, not 168.
private def cafe : Stats :=
  { n := 84, hrN := 0, hrSum := 0, hrSq := 0, fixN := 84,
    posW := 84 / 22500, posWX := 0, posWY := 0, posWRR := 84 * 1800 / 22500 }
private def threePlaces : Array (Float × Float) := #[(300, 0), (5000, 5000), (-8000, 2000)]
#guard centreScore cafe 300 threePlaces > -20
#guard centreScore cafe 300 threePlaces < -5
-- The same stay 20 km from every listed place pays more.
#guard centreScore cafe 300 #[(20000, 0)] < centreScore cafe 300 threePlaces - 5
-- A "stay" whose fixes span 100 km is floored at every fix an outlier.
#guard centreScore { cafe with posWRR := 84 * 10000000000 / 22500 } 300 threePlaces
  == Verified.Hsmm.Emissions.PLACE_DISTANCE_FLOOR * 84
-- A five-minute stop where the walk left him: about the log of n+1, not the
-- price of a location among all his places.
private def stop5 : Stats :=
  { n := 5, hrN := 0, hrSum := 0, hrSq := 0, fixN := 5,
    posW := 5 / 22500, posWX := 0, posWY := 0, posWRR := 5 * 1800 / 22500,
    anchorW := 2 / 22500, anchorWX := 0, anchorWY := 0 }
#guard centreScore stop5 300 threePlaces true > -3
-- The tables agree with the closed form.
private def stT : Stats := ⟨120, 90, 7650, 652000, 40, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, ZERO, 0, 0, #[], ZERO, ZERO⟩
#guard Float.abs (scorePrepared (prepare pTest 400) .train stT - score pTest .train stT) < 1e-6
#guard Float.abs (scorePrepared (prepare pTest 400) .stationary stT - score pTest .stationary stT) < 1e-6

end Verified.Hsmm.SegmentEmission
