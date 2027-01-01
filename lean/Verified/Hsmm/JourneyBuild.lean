import Verified.Hsmm.Journey
import Verified.Hsmm.JourneyStations
import Verified.Hsmm.DarkChange
import Verified.Hsmm.StationStops
import Verified.Hsmm.RideAhead
import Verified.Geo.GpsQuality

/-!
# The journey's tables, from the day's model

Which legs a journey may be made of (a base leg per moving state; a named
line's leg and a wait per station within reach of the fixes), where each may
start, what boarding there costs, where the fixes say it ends and what the
along-line path to it prices. `Journey` sweeps the tables; this builds them.
-/

namespace Verified.Hsmm.JourneyBuild

open Verified.Hsmm
open Verified.Hsmm.StationChain (ChainNode ChainGraph)
open Verified.Hsmm.ServedStations (RailStopRelation)
open Verified.Hsmm.JourneyStations
open Verified.FloatConst (floats natToFloat negInf)

/-- The floor under one minute's emission in the journey's leg prefix sums:
    a leg over 240 such minutes stays inside the packed envelope. -/
def journeyEmitFloor : Float := -10000
/-- A Float zero for the journey builders' loops (a literal there is a GMP call). -/
def journeyZero : Float := 0
def journeyOne : Float := 1
def journeySecPerMin : Float := 60
/-- Lines on one track read alike to the last nat; the first known one is
    taken, by this much per place, not by the last bit of a sum. -/
def journeyLineOrder : Float := 1e-7

/-- A leg: its outer state, its base leg's index, and where a ride or a wait
    begins: the station's index and its node on the line's own track. -/
abbrev Leg := Nat × Nat × Option (Nat × ChainNode)

def isWaitLeg (c : Assemble.ModelContext) (l : Nat) : Bool :=
  Assemble.isWait c.states[l]!

def isFoot (c : Assemble.ModelContext) (l : Nat) : Bool := (c.states[l]!).mode == .walking

/-- Per leg, the prefix sums of its minutes' emissions. A minute a leg cannot
    emit is −∞ per cell in the outer trellis; in a prefix sum it would poison
    every later minute, so it is floored: still far beyond any leg that spans
    it. A wait is at its station and has no share of a gap: the way there and on
    from it is the rides'. The last row is the walk's without its share. -/
def emitPrefix (c : Assemble.ModelContext) (T : Nat) (legs : Array Nat) : FloatArray := Id.run do
  let rows := legs.push ((legs.find? (isFoot c)).getD 0)
  let mut out := floats (rows.size * (T + 1)) journeyZero
  for (l, li) in rows.zipIdx do
    let gap := !isWaitLeg c l && li < legs.size
    let mut acc := journeyZero
    for t in [0:T] do
      let v := Assemble.emitAt c t l gap
      acc := acc + (if v < journeyEmitFloor then journeyEmitFloor else v)
      out := out.set! (li * (T + 1) + t + 1) acc
  return out

/-- Per leg and minute, the entry prior of starting there, a named line's less
    its place among them (`journeyLineOrder`). -/
def entryTable (c : Assemble.ModelContext) (T : Nat) (legs : Array Nat) : FloatArray := Id.run do
  let lines := Assemble.namedLines c
  let mut out := floats (legs.size * T) journeyZero
  for (l, li) in legs.zipIdx do
    let place := (c.states[l]!).lineName.bind fun name => lines.findIdx? (· == name)
    let order := natToFloat (place.getD 0) * journeyLineOrder
    for t in [0:T] do
      out := out.set! (li * T + t) (Assemble.entryAt c t l - order)
  return out

/-- `log P(mode)` of a journey's first or last leg. The first leg's is spread
    over the lines of its mode (which line), as the fitted transition weight
    is; the last leg's is the leg's own. -/
def legPrior (c : Assemble.ModelContext) (legs : Array Nat) (spread : Bool)
    (xs : List (Emissions.Mode × Float)) (l : Nat) : Float :=
  let st := c.states[l]!
  match xs.find? (·.1 == st.mode) with
  | some (_, lp) =>
    if !spread then lp else
    let n := (legs.foldl (fun (acc : List (Option String)) l2 =>
      let s2 := c.states[l2]!
      if s2.mode == st.mode && !acc.contains s2.lineName then s2.lineName :: acc else acc) []).length
    lp - Float.log (natToFloat (max n 1))
  | none => negInf

/-! ## The legs -/

/-- A state's named line; `none` for a ride on no known one. -/
def namedLine (st : Emissions.State) : Option String :=
  if st.mode != .train then none else st.lineName.filter (!Emissions.isPlaceholderLine ·)

/-- The walks at no station, a leg each. -/
def WALKS : List Journey.Walk := [.lit, .left, .dark, .off, .to]

/-- The rides and the waits at the lines' stations. -/
def stationLegs (c : Assemble.ModelContext) (legs : Array Nat) (onLine : String → Array (Nat × ChainNode)) : Array Leg :=
  let waits := Assemble.waitsFor c
  legs.zipIdx.flatMap fun (l, li) =>
    match (namedLine c.states[l]!).orElse fun _ => (waits[li]?).bind id with
    | some line => (onLine line).map fun x => (l, li, some x)
    | none => #[]

/-- S2: beside each base leg, a named line's leg per board station (sharing its
    base's tables, priced by the along-line path to the station the fixes end
    at), and a wait per station of the line it is for. A train of no known line is
    waited for where no known one calls; its ride has no station. The walk's base
    leg is the first of those at no station, and the others follow (`walksOf`). -/
def allLegs (c : Assemble.ModelContext) (legs : Array Nat) (stations : Array Station)
    (onLine : String → Array (Nat × ChainNode)) : Array Leg := Id.run do
  let mut out : Array Leg := legs.zipIdx.map fun (l, li) => (l, li, none)
  for (l, li) in legs.zipIdx do
    if isFoot c l then out := out ++ Array.replicate (WALKS.length - 1) (l, li, none)
  let named := (Assemble.namedLines c).flatMap fun line => (onLine line).map (·.1)
  let unnamed := stations.zipIdx.filterMap fun (s, si) =>
    if named.contains si then none else s.places[0]?.map fun n => (si, n)
  return out ++ stationLegs c legs fun line => if Emissions.isPlaceholderLine line then unnamed else onLine line

/-- `Journey.Tables.walk`, by the order of the walk's legs (`allLegs`). -/
def walksOf (c : Assemble.ModelContext) (legList : Array Leg) : Array Journey.Walk :=
  (legList.foldl (fun (acc : Array Journey.Walk × List Journey.Walk) (l, _, st?) =>
    if !isFoot c l then (acc.1.push .none, acc.2)
    else if st?.isSome then (acc.1.push .at, acc.2)
    else (acc.1.push (acc.2.headD .none), acc.2.tail)) (#[], WALKS)).1

/-- The line whose platforms lie far from the others' at a station (`Journey.ON_FOOT_FAR`). -/
def FAR_LINE : String := "Elizabeth Line"
/-- The minutes a change to or from it takes, a gamma's shape and rate: six, 4 to 9 in
    15 changes. -/
def FAR_MIN : Float × Float := (16, 2.7)
/-- To another train of the same line (`Journey.ON_FOOT_SAME`): two, 1 to 4 in 43. -/
def SAME_MIN : Float × Float := (6, 2.8)

/-- What a change of trains lies between: other lines, those or two trains of one, the
    far one and any, or another and the far one. -/
inductive Way where
  | near
  | within
  | fromFar
  | toFar
  deriving Inhabited, BEq

def Way.leads : Way → Journey.Leads
  | .near => .another
  | .within => .either
  | .fromFar | .toFar => .far

/-- The changes at station `s`, `walk` the walking leg: the far line's own only where it
    calls (`farStops`), one `within` a line only where that is quick. -/
def changesAt (walk : Nat × Nat) (si : Nat) (s : Station) (farStops : Array (Nat × ChainNode))
    (within : Bool) : Array (Leg × Way) :=
  match s.places[0]? with
  | none => #[]
  | some n =>
    let leg : Leg := (walk.1, walk.2, some (si, n))
    let far := farStops.any fun (_, f) => StationChain.placesDistM s.places f.lat f.lon ≤ journeyReachM
    #[(leg, if within then .within else .near)] ++ (if far then #[(leg, .fromFar), (leg, .toFar)] else #[])

/-- `Journey.Tables.changeFrom`. -/
def changeFrom (lines : Array String) (way : Way) : Nat :=
  let far := match lines.findIdx? (· == FAR_LINE) with | some i => 1 <<< i | none => 0
  if way == .fromFar then far else ((1 <<< (lines.size + 1)) - 1) ^^^ far

/-- A leg's key, a station leg's with `@<station>`, a wait's with its line, a change's
    with the far one it is from or to. -/
def legNames (c : Assemble.ModelContext) (legList : Array Leg) (walks : Array Journey.Walk)
    (ways : Array Way) : Array String :=
  let waits := Assemble.waitsFor c
  legList.zipIdx.map fun ((l, li, st?), ai) =>
    let base := StateSpace.stateKey c.states[l]! ++ (match walks[ai]! with
      | .left => " off"
      | .dark => " in the dark"
      | .off => " off in the dark"
      | .to => " to a station in the dark"
      | _ => "")
    base ++ ((st?.map fun (_, n) => "@" ++ n.stationName.getD n.id).getD "")
      ++ ((((waits[li]?).bind id).map (" for " ++ ·)).getD "")
      ++ (match ways.getD ai .near with
        | .near | .within => ""
        | .fromFar => " from " ++ FAR_LINE
        | .toFar => " to " ++ FAR_LINE)

/-- The pair rule beside the base matrix: a wait at σ for a line is followed by
    a ride of that line boarding at σ and by nothing else (a pause inside a walk
    is the walk's); a dark walk by a ride or a wait at the station it is at or
    leads to, by none at a station when it is neither, and by no train when it
    leaves one (`Walk`), a change of trains by the line it is to (`Way`); other legs
    pair freely. -/
def pairOk (c : Assemble.ModelContext) (stations : Array Station) (legList : Array Leg)
    (walks : Array Journey.Walk) (ways : Array Way := #[]) : Array Bool := Id.run do
  let L := legList.size
  let waits := Assemble.waitsFor c
  let mut out := Array.replicate (L * L) true
  for ((la, lia, sa), ai) in legList.zipIdx do
    let kind := walks[ai]!
    if !isWaitLeg c la && (kind == .none || kind.lights) then continue
    let waitedFor := (waits[lia]?).bind id
    for ((lb, lib, sb), bi) in legList.zipIdx do
      let st := c.states[lb]!
      let toFar := (if isWaitLeg c lb then (waits[lib]?).bind id else st.lineName) == some FAR_LINE
      let ok := match kind with
        | .dark => sb.isNone
        | .off => sb.isNone && st.mode != .train
        | .to => sb.isSome && st.mode != .walking
        | .at => st.mode != .walking && (match ways.getD ai .near with
            | .near | .within => !toFar | .toFar => toFar | .fromFar => true) && match sa, sb with
          | some (x, _), some (y, n) => x == y
              || StationChain.placesDistM stations[x]!.places n.lat n.lon ≤ journeyReachM
          | _, _ => false
        | _ => st.mode == .train && waitedFor == st.lineName && match sa, sb with
          | some (x, _), some (y, _) => x == y
          | some _, none => (namedLine st).isNone
          | _, _ => false
      if !ok then out := out.set! (ai * L + bi) false
  return out

/-- A mode ridden: a change between two of them passes through a moment on
    foot (a platform is not a road). -/
def isVehicle : Emissions.Mode → Bool
  | .train | .driving | .cycling | .plane => true
  | _ => false

/-- The rule between base legs, `baseOk[a * B + b]`: `b` may follow `a` unless
    both are rides in different kinds of vehicle. A change of line is a ride
    into a ride of the same kind and stays. It binds inside a journey; two
    journeys back to back (`continueLog`) still meet at any pair of legs. -/
def baseOk (c : Assemble.ModelContext) (legs : Array Nat) : Array Bool := Id.run do
  let B := legs.size
  let mut out := Array.replicate (B * B) true
  for (la, a) in legs.zipIdx do
    for (lb, b) in legs.zipIdx do
      let ma := (c.states[la]!).mode
      let mb := (c.states[lb]!).mode
      if isVehicle ma && isVehicle mb && ma != mb then out := out.set! (a * B + b) false
  return out

/-- `trans` with the pairs `ok` forbids at `−∞`, so the sweep prices what the
    walk back may follow. -/
def transUnder (T : Nat) (ok : Array Bool) (B : Nat) (trans : FloatArray) : FloatArray := Id.run do
  let mut out := trans
  for a in [0:B] do
    for b in [0:B] do
      if !ok[a * B + b]! then
        for t in [0:T] do out := out.set! ((t * B + a) * B + b) negInf
  return out

/-! ## The dark -/

/-- The day's dark minutes. -/
structure Dark where
  /-- A walking minute's share of its gap (`gapShare`). -/
  share : FloatArray
  /-- `Journey.Tables.nextLit`. -/
  nextLit : Array Nat
  /-- Per minute, the minutes up to and with the last fix by then; 0 for none. -/
  litTo : Array Nat
  /-- Per minute with a fix, since when the phone has shown its last one. -/
  shownFrom : Array Int

/-- `Dark.shownFrom`: underground the phone repeats a position to the
    centimetre, and he was there when it was new. -/
def shownFrom (obs : Array Observation.ObsRow) (T : Nat) : Array Int := Id.run do
  let mut out := Array.replicate T 0
  let mut held : Option Observation.Fix := none
  for t in [0:T] do
    let some o := obs[t]? | continue
    for f in o.reported ++ (o.lastFix.map fun f => ({ ts := f.ts, lat := f.lat, lon := f.lon } : Observation.ReportedFix)).toList do
      let same := held.any fun h => FloatScore.haversineMeters h.lat h.lon f.lat f.lon ≤ Geo.GpsQuality.FROZEN_RADIUS_M
      if !same then held := some ⟨f.ts, f.lat, f.lon⟩
    if let some h := held then out := out.set! t h.ts
  return out

/-- Prefix sums over the minutes of a state's share of the gap a dark minute lies
    in, as `emitPrefix` holds it (floored alike). -/
def gapShare (c : Assemble.ModelContext) (T : Nat) (state? : Option Nat) : FloatArray := Id.run do
  let mut out := floats (T + 1) journeyZero
  let some s := state? | return out
  let floored := fun (v : Float) => if v < journeyEmitFloor then journeyEmitFloor else v
  let mut acc := journeyZero
  for t in [0:T] do
    if (c.obs[t]?).any (·.gps.isNone) then
      acc := acc + (floored (Assemble.emitAt c t s) - floored (Assemble.emitAt c t s false))
    out := out.set! (t + 1) acc
  return out

def darkOf (c : Assemble.ModelContext) (T : Nat) : Dark := Id.run do
  let lit := fun (t : Nat) => match c.obs[t]? with | some o => o.gps.isSome | none => false
  let mut nextLit := Array.replicate T T
  let mut n := T
  for k in [0:T] do
    let t := T - 1 - k
    if lit t then n := t
    nextLit := nextLit.set! t n
  let mut litTo := Array.replicate T 0
  let mut u := 0
  for t in [0:T] do
    if lit t then u := t + 1
    litTo := litTo.set! t u
  return { share := gapShare c T (c.states.findIdx? (·.mode == .walking)), nextLit, litTo, shownFrom := shownFrom c.obs T }

/-- `log P` of covering `dM` on foot in `minutes`, at the gap's weight. -/
def onFoot (c : Assemble.ModelContext) (dM : Float) (minutes : Nat) : Float :=
  c.weights.gap * Geometric.gapLogLikelihood (Emissions.priorOf c.priors ⟨.walking, none, none⟩) dM
    (natToFloat minutes * journeySecPerMin)

/-- `Journey.Tables.steps` and `uncounted`. -/
def stepsTo (c : Assemble.ModelContext) (T : Nat) : FloatArray × FloatArray :=
  (List.range T).foldl (fun (steps, no) t => match (c.obs[t]?).bind (·.cadence) with
      | some n => (steps.push (steps.get! t + n), no.push (no.get! t))
      | none => (steps.push (steps.get! t), no.push (no.get! t + journeyOne)))
    (FloatArray.empty.push journeyZero, FloatArray.empty.push journeyZero)

/-- How far (m) a walk has him from the stay he left, or still from the one he goes to, so
    many minutes from it, the fix's own among them: `WAY_M` a minute from `WAY_FROM` on, spread
    by `WAY_SD` a minute, and one in a hundred anywhere in `WAY_SPAN_M`. By likelihood on
    10,667 fixes of 1,071 such walks; either half of the days gives the same numbers, and
    leaving and arriving do. -/
def WAY_M : Float := 51
def WAY_FROM : Float := 1.3
def WAY_SD : Float := 17.5
def WAY_STRAY : Float := 0.01
def WAY_SPAN_M : Float := 1500
/-- Up to twenty minutes; a longer walk pays no more. -/
def WAY_MAX_MIN : Nat := 20

def wayLog (dM : Float) (minutes : Nat) : Float :=
  let m := natToFloat minutes
  let off := dM - max journeyZero (WAY_M * (m - WAY_FROM))
  let sd := WAY_SD * m
  Float.log ((1 - WAY_STRAY) * Float.exp (-(off * off / (sd * sd + sd * sd))) / (sd * Float.sqrt Journey.TWO_PI) + WAY_STRAY / WAY_SPAN_M)

/-- What a walk pays for having been so long on so short a way: by how much likelier fewer
    minutes would make it. Too short a time for the way is the gap's own affair (`onFoot`). -/
def tooLong (dM : Float) (minutes : Nat) : Float :=
  let own := wayLog dM minutes
  own - (List.range minutes).foldl (fun best m => max best (wayLog dM (m + 1))) own

/-- What a leg pays for the dark between it and the stay it comes from or goes to, which
    the stay does not (`Assemble.stayGapAt`). -/
structure Beside where
  /-- A walk with a fix, beside its share (`Dark.share`): the way across the gap in its own
      minutes, `[t]` from its start in minute `t` to its first fix, and `[T + e]` from its
      last one to its end in `e`, in not too many of them (`tooLong`). -/
  onFoot : FloatArray
  /-- Any other leg: what the stay would pay there, `[t]` from its last fix to `t`, and
      `[T + e]` from after `e` to its first one. -/
  other : FloatArray

def besideDark (c : Assemble.ModelContext) (T : Nat) (dark : Dark) : Beside := Id.run do
  let mut onFoot := floats (T + T) journeyZero
  let mut other := floats (T + T) journeyZero
  let isDark := fun (t : Nat) => (c.obs[t]?).any (·.gps.isNone)
  let stay := fun (a b : Nat) => if c.stayGaps.share.size ≤ b then journeyZero
    else c.stayGaps.share.get! b - c.stayGaps.share.get! a
  -- What a walk pays that has so many minutes for the way across the gap at `t`, `still` what
  -- a stay would for all of it: he made the way, or the phone was that far off. And that so
  -- many are not too many for it, of which a position repeated says nothing.
  let across := fun (t minutes : Nat) (still : Float) => ((c.obs[t]?).bind fun o => match o.prevGpsFix, o.nextGpsFix with
    | some p, some n =>
      let dM := FloatScore.haversineMeters p.lat p.lon n.lat n.lon
      let made := c.weights.gap * Geometric.gapLogLikelihood (Emissions.priorOf c.priors ⟨.walking, none, none⟩)
        dM (natToFloat minutes * journeySecPerMin) o.gapAcc2
      let slow := if dM ≤ Geo.GpsQuality.FROZEN_RADIUS_M then journeyZero else tooLong dM (min minutes WAY_MAX_MIN)
      some (max journeyEmitFloor (max made still) + slow)
    | _, _ => none).getD journeyZero
  for t in [0:T] do
    let a := dark.nextLit[t]!
    let from_ := if t == 0 then 0 else dark.litTo[t - 1]!
    if a < T && from_ > 0 && (isDark t || isDark (t - 1)) then
      onFoot := onFoot.set! t (across (if isDark t then t else t - 1) (a - t + 1) (stay from_ a) - (dark.share.get! a - dark.share.get! t))
      other := other.set! t (stay from_ t)
    let u := dark.litTo[t]!
    let to := dark.nextLit.getD (t + 1) T
    if to < T && u > 0 && (isDark t || isDark (t + 1)) then
      onFoot := onFoot.set! (T + t) (across (if isDark t then t else t + 1) (t + 2 - u) (stay u to) - (dark.share.get! (t + 1) - dark.share.get! u))
      other := other.set! (T + t) (stay (t + 1) to)
  return { onFoot, other }

/-- How far (s) a leg's true end may lie from the whole minute it is put at, and
    the spread of a fix's own time. -/
def journeyEdgeS : Float := 30
def journeyFixS : Float := 15

/-- The least seconds a train needs for `dM`, once up to speed or braking. -/
def leastSeconds (dM : Float) : Float :=
  dM / Assemble.TRAIN_TOP_MS + Assemble.TRAIN_TOP_MS / (TRAIN_GAIN_MS2 + TRAIN_GAIN_MS2)

/-- `log P` that a ride makes the way between a station and the last fix of
    minute `m` in so many seconds: nothing, until a train would have to beat
    its own top speed. -/
def rideWay (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (si m : Nat) (seconds : Int) : Float :=
  let dM := seen.last.get! (si * T + m)
  if dM ≤ journeyReachM then journeyZero else
  let off := ((((c.obs[m]?).bind (·.gps)).bind (·.accuracyM)).getD journeyZero) / Assemble.TRAIN_TOP_MS
  Geometric.logPhi ((Float.ofInt seconds + journeyEdgeS - leastSeconds dM) / Float.sqrt (journeyFixS * journeyFixS + off * off))

/-! ## Where a leg may start -/

/-- Per leg, the minutes it may start; empty for a leg with no station. A ride
    begins where the fixes leave its board station: a minute with its own fix
    at the station starts one only when the next minute is away; a carried fix
    (a dark platform) may start one. Reach alone misses two departures: within
    it he may be carried off to the next station (two of them 300 m apart), and
    the minute after he stood there may already lie past it; a train that runs
    through carries him in as well. A wait may begin in the dark before the fix
    that shows him there, a walk at a station where a ride may have ended there
    (`darkAlights`); both, and a ride, after one left in the dark (`onFrom`,
    `[s * T + t]`). -/
def reachStarts (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (onFrom : Array Bool)
    (legList : Array Leg) (after : Std.HashMap Nat (Array Nat)) : Array (Array Nat) :=
  legList.map fun (l, _, st?) =>
    match st? with
    | none => #[]
    | some (si, _) =>
      if isFoot c l then after.getD si #[] else
      let near := seen.nearHere si
      let left := fun (t : Nat) => onFrom.getD (si * T + t) false
      let own := fun (t : Nat) => match c.obs[t]? with | some o => o.gps.isSome | none => false
      -- Seen at the station as the minute ends (its own last fix): a slow
      -- pull-away leaves the first moving minute's median within reach,
      -- and the dark minute after the tunnel says nothing.
      let stillHere := fun (t : Nat) => t < T && own t
        && (if (fixBefore c t).isSome then seen.nearLast si t else near t)
      let carried := Assemble.carriedOn c
      if (c.states[l]!).mode == .train then
        (Array.range T).filter fun t => left t ||
          if near t then !own t || !stillHere t || !stillHere (t + 1) || carried t
          else t > 0 && near (t - 1) && (!own (t - 1) || (carried (t - 1) && !(t > 1 && carried (t - 2))))
      else (Array.range T).filter fun t => left t || near t || (!own t && seen.nearNext si t)

/-- Where each leg may begin, per leg and minute: a station leg at its
    `reachStarts`, any other anywhere. -/
def reachMask (T : Nat) (station : Array Bool) (starts : Array (Array Nat)) : Array Bool := Id.run do
  let mut out := Array.replicate (starts.size * T) true
  for (ts, li) in starts.zipIdx do
    if !station[li]! then continue
    for t in [0:T] do out := out.set! (li * T + t) false
    for t in ts do out := out.set! (li * T + t) true
  return out

/-- Per station and minute `[si * T + t]`, what he pays who comes on foot to begin a
    ride or a wait there in minute `t`: how well his last fix and the steps since suit
    the station (`suits`), against the one they suit best; `−∞` where they do not carry
    him there. -/
def cameTo (c : Assemble.ModelContext) (T : Nat) (seen : Seen) : FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (S * T) journeyZero
  for t in [1:T] do
    let lastFix := (fixBefore c (t - 1)).isSome
    let score := fun (si : Nat) =>
      if lastFix then (if seen.nearLast si (t - 1) then suits (seen.last.get! (si * T + (t - 1))) journeyZero else negInf)
      else if seen.nearHere si (t - 1) then suits (seen.here.get! (si * T + (t - 1))) (seen.hereSteps.get! (t - 1))
      else negInf
    let best := (List.range S).foldl (fun b si => max b (score si)) negInf
    for si in [0:S] do
      let v := score si
      out := out.set! (si * T + t) (if v == negInf then v else v - best)
  return out

/-- What a leg's start pays (`Journey.Tables.boardAt`). A named line's ride begins at
    no station only where none of its line is in reach. -/
def boardAt (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark)
    (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg) : FloatArray := Id.run do
  let mut out := floats (legList.size * T) journeyZero
  if seen.stations.isEmpty then return out
  -- His steps are the minute's, whatever leg begins in it.
  let arrives := (Array.range T).map (Assemble.arrivalStepsAt c)
  let boards := (Array.range T).map (Assemble.boardingStepsAt c)
  for ((l, _, st?), li) in legList.zipIdx do
    if isFoot c l then continue
    match st? with
    | some (si, _) =>
      for t in [0:T] do
        if isWaitLeg c l then
          out := out.set! (li * T + t) arrives[t]!
          continue
        let a := dark.nextLit[t]!
        let way := match (c.obs[a]?).bind (·.lastFix) with
          | some f => rideWay c T seen si a (f.ts - c.obs[t]!.ts)
          | none => journeyZero
        out := out.set! (li * T + t) (way + seen.edgeAt si t + boards[t]!)
    | none =>
      if let some line := namedLine c.states[l]! then
        let stops := onLine line
        for t in [0:T] do
          let near := stops.any fun (si, _) => seen.nearHere si t || seen.nearHere si (t - 1)
          out := out.set! (li * T + t) (if near then negInf else journeyAnchorClamp)
  return out

/-- The waits' new fixes against their stations (`Journey.Standing`). -/
def standingOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) (legList : Array Leg)
    (p : SegmentEmission.Platform) : Journey.Standing := Id.run do
  let ref := SegmentEmission.refOf c.obs
  let fresh := freshFixes c.obs T
  let spread := p.spreadM * p.spreadM
  let mut w := FloatArray.empty.push journeyZero
  let mut wx := w
  let mut wy := w
  for t in [0:T] do
    let (dw, dx, dy) := fresh[t]!.foldl (fun (dw, dx, dy) f =>
      let acc := f.accuracyM.getD Assemble.ACCURACY_DEFAULT_M
      let k := journeyOne / (spread + acc * acc)
      let (x, y) := SegmentEmission.localXY ref f.lat f.lon
      (dw + k, dx + k * x, dy + k * y)) (journeyZero, journeyZero, journeyZero)
    w := w.push (w.get! t + dw)
    wx := wx.push (wx.get! t + dx)
    wy := wy.push (wy.get! t + dy)
  let places := legList.map fun (l, _, st?) =>
    if !isWaitLeg c l then #[] else
    ((st?.bind fun (si, _) => seen.stations[si]?).map fun s =>
      s.places.map fun n => SegmentEmission.localXY ref n.lat n.lon).getD #[]
  return { w, wx, wy, places, spread, apart := p.apart, reach2 := journeyReachM * journeyReachM
           share := gapShare c T (c.states.findIdx? Assemble.isWait), litTo := dark.litTo }

/-! ## Where a ride ends -/

/-- Per minute, the station of a line the fixes put the minute's end at: of
    those within reach, the one that suits the next fix and the steps to it. -/
def alightsOnLine (T : Nat) (seen : Seen) (stops : Array (Nat × ChainNode)) :
    Array (Option (Nat × ChainNode)) :=
  (Array.range T).map fun m => nearestOn stops (fun si => seen.next.get! (si * T + m)) (seen.nextSteps.get! m)

/-- How many of the minutes from `first` to `e` show him farther along the line than
    `endM`; `alongM` is where each one's fixes put him (m), `none` without any. -/
def beyond (alongM : Nat → Option Float) (first e : Nat) (endM : Float) : Nat :=
  ((List.range (e + 1 - first)).filter fun i => (alongM (first + i)).any (· > endM)).length

/-- Per station leg and end minute, where the ride ends. -/
structure Alights where
  /-- Its expected minutes, and the variance about them; `−∞` where the fixes name no
      arrival. -/
  minutes : FloatArray
  var : FloatArray
  /-- The station it alights at, and whether that is a change no fix shows
      (`DarkChange`). -/
  at_ : Array (Option Nat)
  dark : Array Bool
  /-- The along-line path there (m; from stop to stop where the track has a gap) and the
      calls between the pair. -/
  pathM : FloatArray
  calls : FloatArray
  /-- How many of its minutes show him farther along than the station he is next at,
      which is why that is not where it ends. -/
  past : FloatArray

/-- Rides whose ends nothing names, `n` legs' minutes of them. -/
def Alights.none (n : Nat) : Alights :=
  { minutes := floats n negInf, var := floats n journeyZero, at_ := Array.replicate n Option.none, dark := Array.replicate n false
    pathM := floats n negInf, calls := floats n negInf, past := floats n journeyZero }

instance : Append Alights where
  append a b :=
    let join := fun (x y : FloatArray) => y.foldl (·.push ·) x
    { minutes := join a.minutes b.minutes, var := join a.var b.var, at_ := a.at_ ++ b.at_, dark := a.dark ++ b.dark
      pathM := join a.pathM b.pathM, calls := join a.calls b.calls, past := join a.past b.past }

/-- Each ride's `Alights`, and the changes no fix shows among them: the minute each ends in,
    the next fix's, and where. -/
def alightTables (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) (sv : Served)
    (seen : Seen) (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg) (offers : DarkChange.Offers) :
    Alights × Array (Nat × Nat × DarkChange.Meet) := Id.run do
  let L := legList.size
  let mut out := Alights.none (L * T)
  let mut left : Array (Nat × Nat × DarkChange.Meet) := #[]
  let some g := g? | return (out, left)
  let mut alightCache : Std.HashMap String (Array (Option (Nat × ChainNode))) := {}
  -- What lies between a pair, once per (line, board, alight).
  let mut betweenCache : Std.HashMap (String × String × String) (Option (Nat × Float)) := {}
  let mut footCache : Std.HashMap String (Std.HashSet String) := {}
  for (entry, li) in legList.zipIdx do
    let (l, _, st?) := entry
    let some (σi, σ) := st? | continue
    if isWaitLeg c l then continue
    let line := (c.states[l]!).lineName.getD ""
    let all := onLine line
    -- No ride goes to another branch of the line.
    let stops := all.filter fun (_, a) => !sv.apart line σ a
    let alights ← if stops.size != all.size then pure (alightsOnLine T seen stops) else
      match alightCache.get? line with
      | some a => pure a
      | none =>
        let a := alightsOnLine T seen all
        alightCache := alightCache.insert line a
        pure a
    let footOf := fun (cache : Std.HashMap String (Std.HashSet String)) (n : ChainNode) =>
      match cache.get? n.id with
      | some f => (f, cache)
      | none =>
        let f := StationChain.stationFootprintNodes g n
        (f, cache.insert n.id f)
    let (start, fc) := footOf footCache σ
    footCache := fc
    let dist := StationChain.ssspMap
      (StationChain.lineSssp g line (start.toArray.map (fun id => (id, journeyZero))))
    -- The path along the line from the board's footprint to each station's.
    let mut paths : Std.HashMap Nat Float := {}
    for (si, n) in stops ++ offers.stopsOn line do
      let (goal, fc) := footOf footCache n
      footCache := fc
      let d? := goal.fold (fun (acc : Option Float) id => match dist.get? id with
        | none => acc
        | some d => match acc with | none => some d | some bd => if d < bd then some d else acc) none
      if let some d := d? then paths := paths.insert si d
    for e in [0:T] do
      -- The arrival is the first minute after the leg ending away from
      -- the board station at a served station of the line, within the
      -- stale window, read from the minute's last fix. Underground the
      -- phone repeats the board station, so a straddling minute does
      -- not end the search. It also lies at or beyond the farthest
      -- station the ride's own fixes reached; the look-back stops at a
      -- fix at the board station, so a short hop skips the ride before.
      let mut passedM : Float := journeyZero
      let mut t := e
      while true do
        match alights[t]! with
        | some (ri, _) =>
          if ri == σi then break
          -- A dark minute's station is only the next fix's.
          if (c.obs[t]?).any (·.gps.isSome) then passedM := max passedM (paths.getD ri journeyZero)
        | none => pure ()
        if t == 0 || e - t ≥ journeyFixStaleMin then break
        t := t - 1
      let mut m := e + 1
      let mut found : Option (Nat × ChainNode) := none
      let mut back : Option Float := none
      while m < T && m ≤ e + journeyFixStaleMin do
        if let some (ai, a) := alights[m]! then
          -- The same station is no ride.
          if ai != σi && seen.next.get! (σi * T + m) > journeyReachM then
            let alongM := paths.getD ai passedM
            if alongM ≥ passedM then
              found := some (ai, a)
              break
            else if back.isNone then back := some alongM
        m := m + 1
      -- One the fixes name no arrival for may be left in the dark.
      if found.isNone then
        if let some (lit, meet) := offers.leftAt line (paths.get? ·) e then
          found := some meet.stop
          out := { out with dark := out.dark.set! (li * T + e) true }
          if !left.any fun (e2, _, x) => e2 == e && x.stop.1 == meet.stop.1 then left := left.push (e, lit, meet)
      let some (ai, a) := found
        | if let some endM := back then
            let alongM := fun (t : Nat) => if (c.obs[t]?).any (·.gps.isSome)
              then alights[t]!.bind fun (ri, _) => paths.get? ri else none
            out := { out with past := out.past.set! (li * T + e) (natToFloat (beyond alongM t e endM)) }
          continue
      out := { out with at_ := out.at_.set! (li * T + e) (some ai) }
      let between ← match betweenCache.get? (line, σ.id, a.id) with
        | some k => pure k
        | none =>
          let k := sv.between line σ a
          betweenCache := betweenCache.insert (line, σ.id, a.id) k
          pure k
      let some pathM := (paths.get? ai).orElse fun _ => between.map (·.2) | continue
      let calls := between.map (·.1)
      let law := StationChain.rideLaw line calls pathM
      out := { out with
        minutes := out.minutes.set! (li * T + e) law.1
        var := out.var.set! (li * T + e) law.2
        pathM := out.pathM.set! (li * T + e) pathM
        calls := out.calls.set! (li * T + e) (match calls with
          | some k => natToFloat k
          | none => negInf) }
  return (out, left)

/-- Per station, the minutes a walk there may begin at: straight after some ride may
    have ended there. Only the dark ones where a change of trains has no law of its
    own. -/
def darkAlights (c : Assemble.ModelContext) (T : Nat) (alightAt : Array (Option Nat)) :
    Std.HashMap Nat (Array Nat) := Id.run do
  let changes := (c.segEm.p.journey.bind (·.change)).isSome
  let mut out : Std.HashMap Nat (Array Nat) := {}
  for t in [1:T] do
    if !changes && (c.obs[t]?).any (·.gps.isSome) then continue
    let mut here : List Nat := []
    for li in [0:alightAt.size / T] do
      if let some si := alightAt[li * T + (t - 1)]! then
        if !here.contains si then here := si :: here
    for si in here do out := out.alter si fun ts => some ((ts.getD #[]).push t)
  return out

/-- Per leg and end minute, what the way from the ride's last fix to the station
    it ends at costs (`rideWay`), or `journeyAnchorClamp` where a named line's ride
    is seen to end at no station of its line; one that ends where it began is none, nor
    is one that began at none either: the map has them all. A train does not turn back:
    each minute `past` where it ends is a stray fix. -/
def endTable (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark)
    (onLine : String → Array (Nat × ChainNode))
    (legList : Array Leg) (alightAt : Array (Option Nat)) (past : FloatArray) : FloatArray := Id.run do
  if seen.stations.isEmpty then return FloatArray.empty
  let steps := stepsBefore c T
  let lit := (Array.range T).map fun m => (nextAt c steps m).isSome
  let mut out := floats (legList.size * T) journeyZero
  for ((l, _, st?), li) in legList.zipIdx do
    let some line := namedLine c.states[l]! | continue
    let stops := onLine line
    for e in [0:T] do
      let nowhere := match st? with
        | some _ => alightAt[li * T + e]!.isNone && lit.getD (e + 1) false
        | none =>
          let m := min (e + 1) (T - 1)
          lit[m]! && !stops.any fun (si, _) => seen.nearNext si m
      if nowhere then
        let left := match st? with
          | some (si, _) => seen.nearNext si (e + 1)
          | none => true
        out := out.set! (li * T + e) (if left then negInf
          else journeyAnchorClamp + past.get! (li * T + e) * Float.log STATION_STRAY)
      else if let (some to, some (si, _)) := (alightAt[li * T + e]!, st?) then
        -- Underground the phone goes on showing the station he left.
        let u := dark.litTo[e]!
        let way := if u > 0 && !seen.nearLast si (u - 1) then rideWay c T seen to (u - 1)
            (c.obs[e]!.ts + Observation.SECONDS_PER_MINUTE - dark.shownFrom[u - 1]!) else journeyZero
        out := out.set! (li * T + e) (way + seen.edgeAt to (e + 1))
  return out

/-- How each ride ends (`Journey.Tables.endKey`, `endKeys`) and each leg's line
    (`lineOf`): the station it alights at, and the lines its train may go on as:
    its own, and any whose track it is on there. A ride on no known line may go on
    as any. -/
structure RideEnds where
  key : Array Nat
  keys : Array (Nat × Nat)
  /-- Per way, whether no fix shows its station (`Journey.Tables.endDark`). -/
  dark : Array Bool
  lineOf : Array Nat

def rideEnds (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph)
    (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg)
    (ends : Alights) : RideEnds := Id.run do
  let lines := Assemble.namedLines c
  let any := (1 <<< (lines.size + 1)) - 1
  let waits := Assemble.waitsFor c
  let lineNo := fun (l : String) => ((lines.findIdx? (· == l)).map (· + 1)).getD 0
  let lineOf := legList.map fun (l, li, _) =>
    match namedLine c.states[l]!, (waits[li]?).bind id with
    | some line, _ => lineNo line
    | none, some line => lineNo line
    | none, none => 0
  let mut keys : Array (Nat × Nat × Bool) := #[(0, 0, false)]
  let mut key := Array.replicate (legList.size * T) 0
  let some g := g? | return { key, keys := #[(0, 0)], dark := #[false], lineOf }
  let mut shared : Std.HashMap (Nat × Nat) (Std.HashSet String) := {}
  let mut runs : Std.HashMap (Nat × Nat) Nat := {}
  for ((l, _, st?), ai) in legList.zipIdx do
    if (c.states[l]!).mode != .train then continue
    let me := lineOf[ai]!
    let line := lines.getD (me - 1) ""
    let own := if me == 0 then any else 1 <<< (me - 1)
    for e in [0:T] do
      let to := ends.at_[ai * T + e]!
      let mut same := own
      if let (true, some ti) := (st?.isSome, to) then
        match runs.get? (me, ti) with
        | some m => same := m
        | none =>
          if let some (_, τ) := (onLine line).find? (·.1 == ti) then
            let foot := StationChain.stationFootprintNodes g τ
            for (other, oi) in lines.zipIdx do
              if oi + 1 == me then continue
              let k := (min me (oi + 1), max me (oi + 1))
              if !shared.contains k then shared := shared.insert k (sharedTrack g line other)
              if foot.any (shared.getD k {}).contains then same := same ||| (1 <<< oi)
          runs := runs.insert (me, ti) same
      let k := ((to.map (· + 1)).getD 0, same, ends.dark[ai * T + e]!)
      let i ← match keys.findIdx? (· == k) with
        | some i => pure i
        | none => keys := keys.push k; pure (keys.size - 1)
      key := key.set! (ai * T + e) i
  return { key, keys := keys.map fun (to, same, _) => (to, same), dark := keys.map (·.2.2), lineOf }

/-- How far apart (m) two trains stand at most, by the map, at one platform. Where he
    changes trains it is 10 m at the one, 23 and more at the others, one line under
    another among them. -/
def PLATFORM_M : Float := 20

/-- `Journey.Tables.across`. -/
def across (sv : Served) (lines : Array String) (stations : Array Station) : Array Nat := Id.run do
  let mut out : Array Nat := #[]
  for s in stations do
    let stands := lines.map (sv.standsAt · s)
    for a in stands do
      out := out.push (stands.zipIdx.foldl (fun bits (b, i) =>
        if a.any fun p => b.any fun q => FloatScore.haversineMeters p.1 p.2 q.1 q.2 ≤ PLATFORM_M then bits ||| 1 <<< i else bits) 0)
  return out

/-! ## A walk beside a ride in the dark -/

/-- `Journey.Tables.leadBack`: over the dark minutes from `t` to the first fix,
    the walk's share against the way there from the station the ride ended at. -/
def leadBack (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark)
    (keys : Array (Nat × Nat)) : FloatArray := Id.run do
  let mut out := floats (keys.size * T) journeyZero
  for ((to, _), k) in keys.zipIdx do
    if to == 0 then continue
    for t in [0:T] do
      let a := dark.nextLit[t]!
      if a == t || a == T then continue
      let foot := onFoot c (seen.here.get! ((to - 1) * T + a)) (a - t + 1)
      out := out.set! (k * T + t) (max journeyZero (foot - (dark.share.get! a - dark.share.get! t)))
  return out

/-- `Journey.Tables.tailBack`: over the dark minutes since the last fix up to
    `e`, the walk's share against the way from it to the station; and how well it
    ends there (`cameTo`). -/
def tailBack (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) (came : FloatArray) : FloatArray := Id.run do
  let mut out := floats (seen.stations.size * T) journeyZero
  for s in [0:seen.stations.size] do
    for e in [0:T - 1] do
      let u := dark.litTo[e]!
      let back := if u == 0 || u == e + 1 then journeyZero else
        let foot := onFoot c (seen.last.get! (s * T + (u - 1))) (e + 2 - u)
        max journeyZero (foot - (dark.share.get! (e + 1) - dark.share.get! u))
      out := out.set! (s * T + e) (back + came.get! (s * T + (e + 1)))
  return out

/-- `Journey.Tables.toWay`: from the last fix by minute `e` to the station, in the
    time between, and how well it ends there (`cameTo`). -/
def toWay (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) (came : FloatArray) : FloatArray := Id.run do
  let mut out := floats (seen.stations.size * T) journeyZero
  for s in [0:seen.stations.size] do
    for e in [0:T - 1] do
      let u := dark.litTo[e]!
      let way := if u == 0 then journeyZero else onFoot c (seen.last.get! (s * T + (u - 1))) (e + 2 - u)
      out := out.set! (s * T + e) (way + came.get! (s * T + (e + 1)))
  return out

/-! ## The small tables -/

/-- Per station and minute `[si * T + t]`, what a train pays that sets out from the
    station straight after a stay in minute `t`, or ends there straight in one: the
    way between, which nobody walked. A stay's fixes lie within a place's radius of
    it, and the steps inside it lead nowhere. Past the stations, the nearest one's:
    a train of no known line has some station too. `dist` is the stay's distance
    from each (`Seen.here`, `Seen.next`), `∞` where he is not placed. -/
def besideStay (T S : Nat) (dist : FloatArray) (placed : Nat → Bool) : FloatArray := Id.run do
  let mut out := floats ((S + 1) * T) journeyZero
  for t in [0:T] do
    if !placed t then continue
    let mut nearest := journeyAnchorClamp
    for si in [0:S] do
      let z := dist.get! (si * T + t) / Emissions.PLACE_RADIUS_M
      let v := max journeyAnchorClamp (-(Journey.HALF * z * z))
      nearest := max nearest v
      out := out.set! (si * T + t) v
    out := out.set! (S * T + t) nearest
  return out

/-- The station a train sets out from or ends at, for `besideStay`; none for any
    other leg. -/
def trainStation (c : Assemble.ModelContext) (S l : Nat) (si? : Option Nat) : Option Nat :=
  if (c.states[l]!).mode == .train then some (si?.getD S) else none

/-- Which of `Beside` a leg pays; a wait has its station, and a walk in the dark to one
    its way there (`toWay`). -/
def Beside.of (b : Beside) (st : Emissions.State) (walk : Journey.Walk) : Option FloatArray :=
  if walk.lights then some b.onFoot
  else if st.mode == .stationary || walk == .to || walk == .at then none
  else some b.other

/-- Each leg's first-leg context: its base leg's, a train's `besideStay`, how well
    a ride's or a wait's station suits where he was (`cameTo`), and what it owes the dark
    it begins in (`besideDark`). -/
def firstCtxOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (legList : Array Leg) (walks : Array Journey.Walk)
    (firstCtx came : FloatArray) (beside : Beside) : FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (legList.size * T) journeyZero
  let stay := besideStay T S seen.here fun t => (c.obs[t]?).any fun o => o.gps.isSome || o.prevGpsFix.isSome
  for ((l, bi, st?), li) in legList.zipIdx do
    let from? := trainStation c S l (st?.map (·.1))
    let owed := beside.of c.states[l]! walks[li]!
    for t in [0:T] do
      let v := firstCtx.get! (bi * T + t) + (if isFoot c l then journeyZero else (st?.map fun (si, _) => came.get! (si * T + t)).getD journeyZero)
        + (owed.map (·.get! t)).getD journeyZero
      out := out.set! (li * T + t) (match from? with
        | some si => if t == 0 then v else v + stay.get! (si * T + (t - 1))
        | none => v)
  return out

/-- What a journey pays to end in a train (`besideStay`), by the station the train
    ends at (`alightTables`), and any other leg for the dark it ends in (`besideDark`);
    nothing where the day goes on. A train left in the dark leads to the next one. -/
def lastCtxOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (legList : Array Leg) (walks : Array Journey.Walk)
    (ends : Alights) (beside : Beside) : FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (legList.size * T) journeyZero
  let stay := besideStay T S seen.next fun t => (fixBefore c t).isSome || ((c.obs[t]?).bind (·.nextGpsFix)).isSome
  for ((l, _, _), li) in legList.zipIdx do
    let train := (c.states[l]!).mode == .train
    let owed := beside.of c.states[l]! walks[li]!
    if !train && owed.isNone then continue
    for e in [0:T - 1] do
      out := out.set! (li * T + e) ((if ends.dark[li * T + e]! then negInf
          else if train then stay.get! ((ends.at_[li * T + e]!).getD S * T + (e + 1)) else journeyZero)
        + (owed.map (·.get! (T + e))).getD journeyZero)
  return out

/-- Per duration slot and length, the duration prior's base by `prior`
    (`Assemble.durPriorBase`, or `durPriorOpen` for a leg still under way). -/
def durBase (prior : Nat → Nat → Float) (maxJ : Nat) (legSlots reps : Array Nat) : FloatArray := Id.run do
  let mut out := floats (legSlots.size * maxJ) journeyZero
  for (cls, slot) in legSlots.zipIdx do
    for d0 in [0:maxJ] do
      out := out.set! (slot * maxJ + d0) (prior reps[cls]! (d0 + 1))
  return out

/-- `Journey.Tables.ahead`, and what `endAt` gains, by where his rides end: per ride of a
    named line from a station, `RideAhead.underWay` by its length up to the day's last
    minute, in place of the generic prior, and `RideAhead.ended` per minute it may end in.
    The last station it came to is that of its last fix at another of the line's. -/
def aheadTables (c : Assemble.ModelContext) (T maxJ : Nat) (sv : Served) (seen : Seen)
    (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg) (alightAt : Array (Option Nat))
    (slot : Nat → Nat) (durOpen endAt : FloatArray) : FloatArray × FloatArray := Id.run do
  let mut out := floats (legList.size * maxJ) journeyZero
  let mut ends := endAt
  let mut ofLine : Std.HashMap String (Array RideAhead.Run × Array (Option (Nat × ChainNode))) := {}
  for ((l, _, st?), li) in legList.zipIdx do
    let (some line, some (si, σ)) := (namedLine c.states[l]!, st?) | continue
    let some (rels, some served) := sv.lines.get? line | continue
    let stop := fun (name : String) => (ServedStations.servedStop served name).map (·.1)
    let some board := σ.stationName.bind stop | continue
    let (runs, alights) := match ofLine.get? line with
      | some x => x
      | none => (RideAhead.runsOf rels, alightsOnLine T seen (onLine line))
    ofLine := ofLine.insert line (runs, alights)
    let came := (List.range T).reverse.findSome? fun m => do
      guard ((c.obs[m]?).any (·.gps.isSome))
      let (at_, n) ← alights[m]!
      guard (at_ != si)
      return (m, ← n.stationName.bind stop)
    let fromHere := c.rideEnds.filter (stop ·.1 == some board)
    let mine : RideAhead.Mine :=
      { ends := fromHere.filterMap fun (_, a, n) => (stop a).map (·, n)
        all := fromHere.foldl (· + ·.2.2) journeyZero }
    let all := RideAhead.stopsFrom line runs board
    let further := came.map fun (_, past) => RideAhead.stopsFrom line runs board (some past)
    for d0 in [0:min maxJ T] do
      let ahead := if came.any fun (m, _) => T ≤ m + (d0 + 1) then further.getD all else all
      out := out.set! (li * maxJ + d0)
        (RideAhead.underWay mine all.size ahead (d0 + 1) - durOpen.get! (slot l * maxJ + d0))
    if ends.size == 0 then continue
    for e in [0:T] do
      let some name := (alightAt[li * T + e]!).bind fun a => (seen.stations[a]?).bind fun s => stop s.name | continue
      ends := ends.set! (li * T + e) (ends.get! (li * T + e) + RideAhead.ended mine all.size name)
  return (out, ends)

/-- The train legs' calling evidence (`Journey.stopTerm`): each leg's row and the
    rows' sums, one for each named line and, before them, one for a train of no known
    one; empty without the graph. -/
def stopTables (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) (sv : Served)
    (legList : Array Leg) : Array Nat × FloatArray × FloatArray × FloatArray := Id.run do
  let some g := g? | return (#[], .empty, .empty, .empty)
  let ps := StationStops.passes g c.obs
  let lines := Assemble.namedLines c
  let row := legList.map fun (l, _, _) =>
    if (c.states[l]!).mode != .train then 0 else
    ((((namedLine c.states[l]!).bind fun line => lines.findIdx? (· == line)).map (· + 2)).getD 1)
  let rows : Array (Option String) := #[none] ++ lines.map some
  let mut begun := FloatArray.empty
  let mut over := FloatArray.empty
  let mut stood := FloatArray.empty
  for line? in rows do
    let stopOf? := (line?.bind sv.stations).map fun served st => ServedStations.servedStop served st
    let (b, o, s) := StationStops.sums (StationStops.linePays ps stopOf?) T
    begun := b.foldl (·.push ·) begun
    over := o.foldl (·.push ·) over
    stood := s.foldl (·.push ·) stood
  return (row, begun, over, stood)

/-- `Journey.Tables.lagged`: nobody walks to the station he changes trains at. A leap that
    ends there is the train's he came on, which the phone shows late. -/
def laggedOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (legList : Array Leg)
    (walks : Array Journey.Walk) : Array FloatArray :=
  let leaps := Leap.into c.obs
  legList.zipIdx.map fun ((_, _, st?), li) => match walks[li]!, st? with
    | .at, some (si, _) =>
      let here := (Array.range T).map fun t => leaps.getD t false && seen.last.get! (si * T + t) ≤ journeyReachM
      if !here.any id then FloatArray.empty else
        (here.foldl (fun (out, sum) b =>
          let sum := if b then sum - Assemble.NO_WALK + Leap.LAGS else sum
          (out.push sum, sum)) (FloatArray.empty.push journeyZero, journeyZero)).1
    | _, _ => FloatArray.empty

/-- The journey's tables over the day: `legs` the leg states, `trans` and
    `firstCtx` their transitions (`buildTransitions`), `legDur` their durations
    by slot, `g?` and `rels?` the rail graph and its stop relations. -/
def buildTables (c : Assemble.ModelContext) (T maxJ jI : Nat)
    (legs legSlots durClass reps : Array Nat) (slotOfCls : Nat → Option Nat)
    (legDur trans firstCtx : FloatArray)
    (g? : Option ChainGraph) (rels? : Option (Array RailStopRelation)) : Journey.Tables :=
  let jp := c.segEm.p.journey.get!
  let placed := placedOf c T
  let seen := seenOf c T g? placed
  let sv := Served.of c rels?
  let lineStops : Std.HashMap String (Array (Nat × ChainNode)) := match g? with
    | none => {}
    | some g => (Assemble.namedLines c).foldl (fun m line =>
        if m.contains line then m else m.insert line (stationsOn g sv seen.stations line)) {}
  let onLine := fun (line : String) => lineStops.getD line #[]
  let shown := allLegs c legs seen.stations onLine
  let offers := match g? with
    | some g => DarkChange.offersOf c T g sv seen onLine
    | none => {}
  let (ends, left) := alightTables c T g? sv seen onLine shown offers
  -- The changes no fix shows, and the rides and waits that begin there.
  let (unseen, place, onFrom) := DarkChange.unseen offers seen.stations.size T left
  let seen := seen.adding c placed (unseen.map (offers.stations[·]!))
  let unseenOn := fun (line : String) => (offers.onLine.getD line #[]).filterMap fun (si, n) =>
    if unseen.contains si then some (place si, n) else none
  let onLine := fun (line : String) => onLine line ++ unseenOn line
  let fromUnseen := stationLegs c legs unseenOn
  let ends := { ends with at_ := ends.at_.map (·.map place) } ++ (alightTables c T g? sv seen onLine fromUnseen {}).1
  let ridesAndWaits := shown ++ fromUnseen
  -- A walk at a station: a leg for each a ride may end at in the dark.
  let after := darkAlights c T ends.at_
  let foot := legs.findIdx? (isFoot c)
  let changes : Array (Leg × Way) := match foot with
    | none => #[]
    | some li => seen.stations.zipIdx.flatMap fun (s, si) =>
        if !after.contains si then #[] else
        changesAt (legs[li]!, li) si s (onLine FAR_LINE) ((Assemble.namedLines c).any (sv.changesWithin · s))
  let atStations := changes.map (·.1)
  let ways := Array.replicate ridesAndWaits.size Way.near ++ changes.map (·.2)
  let legList := ridesAndWaits ++ atStations
  let ends := ends ++ Alights.none (atStations.size * T)
  let legOuter := legList.map (·.1)
  let baseOf := legList.map (·.2.1)
  let starts := reachStarts c T seen onFrom legList after
  let station := legList.map fun (_, _, st?) => st?.isSome
  let okBase := baseOk c legs
  let alightName := ends.at_.map fun a? => a?.bind fun si => seen.stations[si]?.map (·.name)
  let rides := rideEnds c T g? onLine legList ends
  let walks := walksOf c legList
  let inPlace := fun (w : Journey.Walk) => w == .to || w == .at
  -- A journey ends in no wait, and in no walk that leads to a station.
  let mayEnd := fun (ai : Nat) => !isWaitLeg c legOuter[ai]! && !inPlace walks[ai]!
  let dark := darkOf c T
  let came := cameTo c T seen
  let beside := besideDark c T dark
  let (stopRow, stopBegun, stopOver, stopStood) := stopTables c T g? sv legList
  let (steps, uncounted) := stepsTo c T
  let slotOf := fun (l : Nat) => (slotOfCls durClass[l]!).getD 0
  let durOpen := if c.openEnd then durBase (Assemble.durPriorOpen c) maxJ legSlots reps else FloatArray.empty
  let endAt := endTable c T seen dark onLine legList ends.at_ ends.past
  let (ahead, endAt) := if c.openEnd then aheadTables c T maxJ sv seen onLine legList ends.at_ slotOf durOpen endAt
    else (FloatArray.empty, endAt)
  { T, maxJ, journey := jI, legs := legOuter, legName := legNames c legList walks ways, baseOf, nBase := legs.size
    stopRow, stopBegun, stopOver, stopStood
    legStation := legList.map fun (l, _, st?) => if isFoot c l then none else st?.bind (·.2.stationName)
    legNode := legList.map fun (_, _, st?) => st?.map fun (_, n) => (n.lat, n.lon)
    legSlot := legOuter.map slotOf
    nSlots := legSlots.size, emitPre := emitPrefix c T legs, entry := entryTable c T legs, legDur
    trans := transUnder T okBase legs.size trans
    emitRow := legList.zipIdx.map fun ((_, li, _), ai) => if inPlace walks[ai]! then legs.size else li
    first := legOuter.zipIdx.map fun (l, ai) => if [.at, .off, .left].contains walks[ai]! then negInf
      else legPrior c legs true jp.firstLeg l
    last := legOuter.zipIdx.map fun (l, ai) => if mayEnd ai then legPrior c legs false jp.lastLeg l else negInf
    firstCtx := firstCtxOf c T seen legList walks firstCtx came beside, lastCtx := lastCtxOf c T seen legList walks ends beside
    stationLeg := station, reachStarts := starts, reachMask := reachMask T station starts
    expectedMin := ends.minutes, expectedVar := ends.var, alightName, pairPathM := ends.pathM, pairCalls := ends.calls
    boardAt := boardAt c T seen dark onLine legList
    endAt
    stationKey := seen.stations.map fun s => (s.name, ((s.places[0]?).map fun n => (n.lat, n.lon)).getD (0, 0))
    boardOf := legList.map fun (_, _, st?) => (st?.map (·.1 + 1)).getD 0
    lineOf := rides.lineOf, endKey := rides.key, endKeys := rides.keys, endDark := rides.dark
    across := across sv (Assemble.namedLines c) seen.stations, lines := (Assemble.namedLines c).size, steps, uncounted
    changeTo := ways.map Way.leads
    changeFrom := ways.map (changeFrom (Assemble.namedLines c))
    durBaseF := durBase (Assemble.durPriorBase c) maxJ legSlots reps
    openEnd := c.openEnd
    durOpenF := durOpen
    ahead
    standing := jp.platform.map (standingOf c T seen dark legList)
    lagged := laggedOf c T seen legList walks
    changeDur := match jp.change with
      | none => FloatArray.empty
      | some near => [near, FAR_MIN, SAME_MIN].foldl (fun out (shape, rate) => (List.range maxJ).foldl (fun out d0 => out.push (c.weights.duration
          * Duration.logDurationProbWith (natToFloat (d0 + 1)) { alpha := shape, beta := rate, sampleCount := 0 } 1
            Duration.HARD_FLOOR_LOG_PROB)) out) FloatArray.empty
    walk := walks, nextLit := dark.nextLit
    leadBack := leadBack c T seen dark rides.keys, tailBack := tailBack c T seen dark came, toWay := toWay c T seen dark came
    pairOk := pairOk c seen.stations legList walks ways, mayEnd := (Array.range legList.size).map mayEnd, baseOk := okBase }

/-! ## Guards -/

-- A kilometre takes a train a good fifty seconds, two over a minute and a half.
#guard leastSeconds 1000 > 50 && leastSeconds 1000 < 55 && leastSeconds 2000 > 90

-- One stop too far for two minutes, a minute without a fix between them, and back.
#guard beyond (fun t => #[some 0, some 1500, none, some 1500, some 900][t]!) 0 4 1000 == 2

-- Two hundred metres across four dark minutes after a stay: a walk that leaves in the first
-- of them pays next to nothing, one that leaves in the last has a minute for them all and pays
-- what the stay would, had the phone been that far off; a drive pays the stay's part up to
-- where it leaves.
private def acrossDarkBy (lat : Float) : Beside :=
  let here : Observation.Fix := ⟨0, 51.5, 0⟩
  let there : Observation.Fix := ⟨300, lat, 0⟩
  let at_ := fun (i : Nat) (f : Option Observation.Fix) => { (default : Observation.ObsRow) with
    ts := 60 * Int.ofNat i, gps := f.map fun f => { lat := f.lat, lon := f.lon, speedKmh := 0 }
    prevGpsFix := some here, nextGpsFix := some there }
  let c := Assemble.buildContext #[at_ 0 (some here), at_ 1 none, at_ 2 none, at_ 3 none, at_ 4 none, at_ 5 (some there)]
    (RouteModel.buildRouteGraphModel #[]) [] {} {} none { sigmaW := 8, rho := 0.8, byMode := [] }
  let c := { c with stayGaps := Assemble.stayGapsOf c }
  besideDark c 6 (darkOf c 6)
private def acrossDark := acrossDarkBy 51.5018
#guard acrossDark.onFoot.get! 1 > -0.1 && acrossDark.onFoot.get! 5 < -1 && acrossDark.onFoot.get! 5 < acrossDark.onFoot.get! 3
#guard acrossDark.onFoot.get! 5 == acrossDark.other.get! 5 && (acrossDarkBy 51.509).onFoot.get! 5 < -15
#guard acrossDark.other.get! 1 == 0 && acrossDark.other.get! 4 < acrossDark.other.get! 2 && acrossDark.other.get! 2 < 0
-- And to a stay whose first fix comes after the dark: the way from the walk's last one.
#guard acrossDark.onFoot.get! (6 + 0) < -1 && acrossDark.onFoot.get! (6 + 4) > -0.1
-- Twenty metres across them: the walk leaves in the last minute or ends in the first.
#guard (acrossDarkBy 51.50018).onFoot.get! 1 < -2 && (acrossDarkBy 51.50018).onFoot.get! 5 > -0.1
#guard (acrossDarkBy 51.50018).onFoot.get! (6 + 4) < -2 && (acrossDarkBy 51.50018).onFoot.get! (6 + 0) > -0.1
-- Ten minutes for half a kilometre are a walker's, for thirty metres a hundredth as likely as one.
#guard tooLong 500 10 > -0.5 && tooLong 30 10 < -4 && tooLong 30 1 == 0

-- A position repeated to the centimetre dates from when it was new.
private def shows (m : Int) (lats : List Float) : Observation.ObsRow :=
  { (default : Observation.ObsRow) with ts := m * 60, reported := lats.zipIdx.map fun (la, i) => ⟨m * 60 + 20 * i, la, 0, none⟩ }
#guard shownFrom #[shows 0 [51.5, 51.501], shows 1 [51.501, 51.501], shows 2 [], shows 3 [51.501, 51.52]] 4 == #[20, 20, 20, 200]

-- What may follow a walk: a ride from Alpha, a ride from no station. One with a
-- fix leads to either, a dark one only where what is known of its ends allows.
private def withLines (lines : List String) : Assemble.ModelContext :=
  let edge : RouteModel.RouteEdge :=
    { id := "1", geometry := [⟨51.5, 0⟩, ⟨51.52, 0⟩], lineMemberships := lines, startNode := "a", endNode := "b" }
  Assemble.buildContext #[] (RouteModel.buildRouteGraphModel #[edge]) [] {} {} none { sigmaW := 8, rho := 0.8, byMode := [] }
private def line := withLines ["Jubilee Line"]
private def stateOf (p : Emissions.State → Bool) (c := line) : Nat := (c.states.findIdx? p).getD 0
private def alpha : ChainNode := ⟨"a", 51.5, 0, some "Alpha", ["1"]⟩
private def bravo : ChainNode := ⟨"b", 51.52, 0, some "Bravo", ["1"]⟩
private def after (kind : Journey.Walk) (at_ : Option (Nat × ChainNode)) : List Bool :=
  let ride := stateOf (·.lineName == some "Jubilee Line")
  let legs : Array Leg := #[(stateOf (·.mode == .walking), 0, at_), (ride, 1, some (0, alpha)), (ride, 1, none)]
  let ok := pairOk line #[⟨"Alpha", #[alpha]⟩, ⟨"Bravo", #[bravo]⟩] legs #[kind, .none, .none]
  [ok[1]!, ok[2]!]
#guard after .lit none == [true, true] && after .left none == [true, true]
#guard after .dark none == [false, true] && after .off none == [false, false] && after .to none == [true, false]
#guard after .at (some (0, alpha)) == [true, false] && after .at (some (1, bravo)) == [false, false]
-- A change to the far line leads to that one alone, one between others to any but it; and
-- where the far line does not call there is one kind.
private def leadsTo (way : Way) (to : String) : Bool :=
  let c := withLines ["Jubilee Line", FAR_LINE]
  let legs : Array Leg := #[(stateOf (·.mode == .walking) c, 0, some (0, alpha)), (stateOf (·.lineName == some to) c, 1, some (0, alpha))]
  (pairOk c #[⟨"Alpha", #[alpha]⟩] legs #[.at, .none] #[way, .near])[1]!
#guard [Way.near, .fromFar, .toFar].map (leadsTo · "Jubilee Line") == [true, true, false]
#guard [Way.near, .fromFar, .toFar].map (leadsTo · FAR_LINE) == [false, true, true]
#guard (changesAt (0, 0) 0 ⟨"Alpha", #[alpha]⟩ #[(1, bravo)] false).map (·.2) == #[.near]
#guard (changesAt (0, 0) 0 ⟨"Alpha", #[alpha]⟩ #[(0, alpha)] true).map (·.2) == #[.within, .fromFar, .toFar]
#guard [Way.near, .fromFar, .toFar].map (changeFrom #["Jubilee Line", FAR_LINE]) == [5, 2, 5]

-- A train straight after a stay 60 m from its station pays next to nothing, 700 m
-- from it what one at no station does; of no known line, by the nearest.
private def beside := besideStay 2 2 ⟨#[60, 700, 700, 700]⟩ (fun _ => true)
#guard beside.toList.map (fun v => decide (v > -0.1)) == [true, false, false, false, true, false]
#guard beside.get! 1 == journeyAnchorClamp && beside.get! 5 == journeyAnchorClamp
#guard (besideStay 1 1 ⟨#[700]⟩ (fun _ => false)).toList == [0, 0]
-- A train of no known line is waited for at the station no known one calls at.
private def waitsAt : List (String × String) :=
  let c := { line with states := line.states.push ⟨.stationary, none, some Assemble.WAIT_MARK⟩ }
  let legs := Assemble.legIdxs c
  let off : ChainNode := ⟨"c", 51.54, 0, some "Charlie", []⟩
  let all := allLegs c legs #[⟨"Alpha", #[alpha]⟩, ⟨"Charlie", #[off]⟩] fun _ => #[(0, alpha)]
  (all.filter fun (l, _, _) => isWaitLeg c l).toList.filterMap fun (_, li, st?) =>
    st?.map fun (_, n) => ((((Assemble.waitsFor c)[li]?).bind id).getD "", n.stationName.getD "")
#guard waitsAt == [("Jubilee Line", "Alpha"), (Emissions.UNKNOWN_METRO, "Charlie")]

end Verified.Hsmm.JourneyBuild
