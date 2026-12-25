import Verified.Hsmm.Journey
import Verified.Hsmm.JourneyStations
import Verified.Hsmm.StopCalls
import Verified.Hsmm.StationStops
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
def journeyKmPerM : Float := 0.001
def journeyMinPerHour : Float := 60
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

/-- S2: beside each base leg, a named line's leg per board station (sharing its
    base's tables, priced by the along-line path to the station the fixes end
    at), and a wait per station of the line it is for. A train of no known line is
    waited for where no known one calls; its ride has no station. The walk's base
    leg is the one
    with a fix, and the dark ones at no station follow (`walksOf`). -/
def allLegs (c : Assemble.ModelContext) (legs : Array Nat) (stations : Array Station)
    (onLine : String → Array (Nat × ChainNode)) : Array Leg := Id.run do
  let mut out : Array Leg := legs.zipIdx.map fun (l, li) => (l, li, none)
  for (l, li) in legs.zipIdx do
    if isFoot c l then out := out ++ #[(l, li, none), (l, li, none), (l, li, none)]
  let waits := Assemble.waitsFor c
  let named := (Assemble.namedLines c).flatMap fun line => (onLine line).map (·.1)
  let unnamed := stations.zipIdx.filterMap fun (s, si) =>
    if named.contains si then none else s.places[0]?.map fun n => (si, n)
  for (l, li) in legs.zipIdx do
    match namedLine c.states[l]!, (waits[li]?).bind id with
    | some line, _ => for x in onLine line do out := out.push (l, li, some x)
    | none, some line =>
      for x in (if Emissions.isPlaceholderLine line then unnamed else onLine line) do
        out := out.push (l, li, some x)
    | none, none => pure ()
  return out

/-- `Journey.Tables.walk`, by the order of the walk's legs (`allLegs`). -/
def walksOf (c : Assemble.ModelContext) (legList : Array Leg) : Array Journey.Walk :=
  (legList.foldl (fun (acc : Array Journey.Walk × List Journey.Walk) (l, _, st?) =>
    if !isFoot c l then (acc.1.push .none, acc.2)
    else if st?.isSome then (acc.1.push .at, acc.2)
    else (acc.1.push (acc.2.headD .none), acc.2.tail)) (#[], [.lit, .dark, .off, .to])).1

/-- A leg's key, a station leg's with `@<station>`, a wait's with its line. -/
def legNames (c : Assemble.ModelContext) (legList : Array Leg) (walks : Array Journey.Walk) :
    Array String :=
  let waits := Assemble.waitsFor c
  legList.zipIdx.map fun ((l, li, st?), ai) =>
    let base := StateSpace.stateKey c.states[l]! ++ (match walks[ai]! with
      | .dark => " in the dark"
      | .off => " off in the dark"
      | .to => " to a station in the dark"
      | _ => "")
    base ++ ((st?.map fun (_, n) => "@" ++ n.stationName.getD n.id).getD "")
      ++ ((((waits[li]?).bind id).map (" for " ++ ·)).getD "")

/-- The pair rule beside the base matrix: a wait at σ for a line is followed by
    a ride of that line boarding at σ and by nothing else (a pause inside a walk
    is the walk's); a dark walk by a ride or a wait at the station it is at or
    leads to, by none at a station when it is neither, and by no train when it
    leaves one (`Walk`); other legs pair freely. -/
def pairOk (c : Assemble.ModelContext) (stations : Array Station) (legList : Array Leg)
    (walks : Array Journey.Walk) : Array Bool := Id.run do
  let L := legList.size
  let waits := Assemble.waitsFor c
  let mut out := Array.replicate (L * L) true
  for ((la, lia, sa), ai) in legList.zipIdx do
    let kind := walks[ai]!
    if !isWaitLeg c la && (kind == .none || kind == .lit) then continue
    let waitedFor := (waits[lia]?).bind id
    for ((lb, _, sb), bi) in legList.zipIdx do
      let st := c.states[lb]!
      let ok := match kind with
        | .dark => sb.isNone
        | .off => sb.isNone && st.mode != .train
        | .to => sb.isSome && st.mode != .walking
        | .at => st.mode != .walking && match sa, sb with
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

/-- How far (s) a leg's true end may lie from the whole minute it is put at, and
    the spread of a fix's own time. -/
def journeyEdgeS : Float := 30
def journeyFixS : Float := 15
/-- What the lines' trains can do: their top speed (m/s) and how fast they gain
    or lose it (m/s²). -/
def TRAIN_TOP_MS : Float := 25
def TRAIN_GAIN_MS2 : Float := 1.1

/-- The least seconds a train needs for `dM`, once up to speed or braking. -/
def leastSeconds (dM : Float) : Float := dM / TRAIN_TOP_MS + TRAIN_TOP_MS / (TRAIN_GAIN_MS2 + TRAIN_GAIN_MS2)

/-- `log P` that a ride makes the way between a station and the last fix of
    minute `m` in so many seconds: nothing, until a train would have to beat
    its own top speed. -/
def rideWay (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (si m : Nat) (seconds : Int) : Float :=
  let dM := seen.last.get! (si * T + m)
  if dM ≤ journeyReachM then journeyZero else
  let off := ((((c.obs[m]?).bind (·.gps)).bind (·.accuracyM)).getD journeyZero) / TRAIN_TOP_MS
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
    (`darkAlights`). -/
def reachStarts (c : Assemble.ModelContext) (T : Nat) (seen : Seen)
    (legList : Array Leg) (after : Std.HashMap Nat (Array Nat)) : Array (Array Nat) :=
  legList.map fun (l, _, st?) =>
    match st? with
    | none => #[]
    | some (si, _) =>
      if isFoot c l then after.getD si #[] else
      let near := seen.nearHere si
      let own := fun (t : Nat) => match c.obs[t]? with | some o => o.gps.isSome | none => false
      -- Seen at the station as the minute ends (its own last fix): a slow
      -- pull-away leaves the first moving minute's median within reach,
      -- and the dark minute after the tunnel says nothing.
      let stillHere := fun (t : Nat) => t < T && own t
        && (if (fixBefore c t).isSome then seen.nearLast si t else near t)
      let carried := Assemble.carriedOn c
      if (c.states[l]!).mode == .train then
        (Array.range T).filter fun t =>
          if near t then !own t || !stillHere t || !stillHere (t + 1) || carried t
          else t > 0 && near (t - 1) && (!own (t - 1) || (carried (t - 1) && !(t > 1 && carried (t - 2))))
      else (Array.range T).filter fun t => near t || (!own t && seen.nearNext si t)

/-- Where each leg may begin, per leg and minute: a station leg at its
    `reachStarts`, any other anywhere. -/
def reachMask (T : Nat) (station : Array Bool) (starts : Array (Array Nat)) : Array Bool := Id.run do
  let mut out := Array.replicate (starts.size * T) true
  for (ts, li) in starts.zipIdx do
    if !station[li]! then continue
    for t in [0:T] do out := out.set! (li * T + t) false
    for t in ts do out := out.set! (li * T + t) true
  return out

/-- A station's distance from a fix, and the steps between them, as the chain
    prices the one. -/
def stationAnchor (dM steps : Float) : Float :=
  max journeyAnchorClamp (-(Journey.HALF * misfit dM steps))

/-- The board station against the fix of the minute before the leg, where he
    stood when the ride began (the leg's own first minute already moves), or
    the last one and the steps since: the chain's anchor form, relative to the
    station that suits it best. A ride must also get from there to its first
    fix. A named line's from no station pays the clamp. -/
def boardAt (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) (legList : Array Leg) :
    FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (legList.size * T) journeyZero
  if S == 0 then return out
  for t in [0:T] do
    let lastFix := t > 0 && (fixBefore c (t - 1)).isSome
    let score := fun (si : Nat) => if lastFix then stationAnchor (seen.last.get! (si * T + (t - 1))) journeyZero
      else
        -- The first minute seen again may already lie past the station.
        let k := if seen.nearHere si t then t else t - 1
        stationAnchor (seen.here.get! (si * T + k)) (seen.hereSteps.get! k)
    -- A wait may lie before the fix that shows him there.
    let waiting := fun (si : Nat) => if !lastFix && !seen.nearHere si t && seen.nearNext si t
      then stationAnchor (seen.next.get! (si * T + t)) (seen.nextSteps.get! t) else score si
    let mut best := negInf
    let mut bestWait := negInf
    for si in [0:S] do
      best := max best (score si)
      bestWait := max bestWait (waiting si)
    for ((l, _, st?), li) in legList.zipIdx do
      if isFoot c l then continue
      match st? with
      | some (si, _) =>
        if isWaitLeg c l then
          out := out.set! (li * T + t) (waiting si - bestWait + Assemble.arrivalStepsAt c t)
          continue
        let a := dark.nextLit[t]!
        let way := match (c.obs[a]?).bind (·.lastFix) with
          | some f => rideWay c T seen si a (f.ts - c.obs[t]!.ts)
          | none => journeyZero
        out := out.set! (li * T + t) (score si - best + way + seen.edgeAt si t + Assemble.boardingStepsAt c t)
      | none => if (namedLine c.states[l]!).isSome then out := out.set! (li * T + t) journeyAnchorClamp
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

/-- A ride's minutes over `pathM` of track, the chain's ride-time form: with
    the calls between the pair known, running time plus a stop each; else the
    all-stations average. -/
def rideMinutes (calls : Option Nat) (pathM : Float) : Float := match calls with
  | some k => (pathM * journeyKmPerM / StationChain.RIDE_RUN_KMH) * journeyMinPerHour
      + StationChain.RIDE_STOP_MIN * natToFloat k
      + StationChain.RIDE_FIXED_MIN
  | none => (pathM * journeyKmPerM / StationChain.TUBE_SPEED_KMH) * journeyMinPerHour
      + StationChain.STOP_OVERHEAD_MIN

/-- Per minute, the station of a line the fixes put the minute's end at: of
    those within reach, the one that suits the next fix and the steps to it. -/
def alightsOnLine (T : Nat) (seen : Seen) (stops : Array (Nat × ChainNode)) :
    Array (Option (Nat × ChainNode)) :=
  (Array.range T).map fun m =>
    (stops.foldl (fun (best : Option ((Nat × ChainNode) × Float)) x =>
      let d := misfit (seen.next.get! (x.1 * T + m)) (seen.nextSteps.get! m)
      if !seen.nearNext x.1 m then best else
      match best with
      | some (_, bd) => if d < bd then some (x, d) else best
      | none => some (x, d)) none).map (·.1)

/-- Per station leg and end minute: the ride's expected minutes, the station
    it alights at, the along-line path there (m) and the calls between the
    pair; `−∞` and `none` where the fixes name no arrival. -/
def alightTables (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) (sv : Served)
    (seen : Seen) (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg) :
    FloatArray × Array (Option Nat) × FloatArray × FloatArray := Id.run do
  let L := legList.size
  let mut out := floats (L * T) negInf
  let mut ends : Array (Option Nat) := Array.replicate (L * T) none
  let mut pathOut := floats (L * T) negInf
  let mut callsOut := floats (L * T) negInf
  let some g := g? | return (out, ends, pathOut, callsOut)
  let mut alightCache : Std.HashMap String (Array (Option (Nat × ChainNode))) := {}
  -- The calls between a pair, once per (line, board, alight).
  let mut stopsCache : Std.HashMap (String × String × String) (Option Nat) := {}
  let mut footCache : Std.HashMap String (Std.HashSet String) := {}
  for (entry, li) in legList.zipIdx do
    let (l, _, st?) := entry
    let some (σi, σ) := st? | continue
    if isWaitLeg c l then continue
    let line := (c.states[l]!).lineName.getD ""
    let stops := onLine line
    let alights := match alightCache.get? line with
      | some a => a
      | none => alightsOnLine T seen stops
    alightCache := alightCache.insert line alights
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
    for (si, n) in stops do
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
          passedM := max passedM (paths.getD ri journeyZero)
        | none => pure ()
        if t == 0 || e - t ≥ journeyFixStaleMin then break
        t := t - 1
      let mut m := e + 1
      let mut found : Option (Nat × ChainNode) := none
      while m < T && m ≤ e + journeyFixStaleMin do
        if let some (ai, a) := alights[m]! then
          -- The same station is no ride.
          if ai != σi && seen.next.get! (σi * T + m) > journeyReachM
              && paths.getD ai passedM ≥ passedM then
            found := some (ai, a)
            break
        m := m + 1
      let some (ai, a) := found | continue
      ends := ends.set! (li * T + e) (some ai)
      let some pathM := paths.get? ai | continue
      let calls ← match σ.stationName, a.stationName with
        | some sa, some sb =>
          match stopsCache.get? (line, sa, sb) with
          | some k => pure k
          | none =>
            let k := sv.callsBetween line sa sb
            stopsCache := stopsCache.insert (line, sa, sb) k
            pure k
        | _, _ => pure none
      out := out.set! (li * T + e) (rideMinutes calls pathM)
      pathOut := pathOut.set! (li * T + e) pathM
      callsOut := callsOut.set! (li * T + e) (match calls with
        | some k => natToFloat k
        | none => negInf)
  return (out, ends, pathOut, callsOut)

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
    is seen to end at no station of its line, or at the one it left. -/
def endTable (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark)
    (onLine : String → Array (Nat × ChainNode))
    (legList : Array Leg) (alightAt : Array (Option Nat)) : FloatArray := Id.run do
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
      if nowhere then out := out.set! (li * T + e) journeyAnchorClamp
      else if let (some to, some (si, _)) := (alightAt[li * T + e]!, st?) then
        -- Underground the phone goes on showing the station he left.
        let u := dark.litTo[e]!
        let way := if u > 0 && !seen.nearLast si (u - 1) then rideWay c T seen to (u - 1)
            (c.obs[e]!.ts + Observation.SECONDS_PER_MINUTE - dark.shownFrom[u - 1]!) else journeyZero
        out := out.set! (li * T + e) (way + seen.edgeAt to (e + 1))
  return out

/-- How each ride ends (`Journey.Tables.endKey`, `endKeys`) and each leg's line
    (`lineOf`): the station it alights at, and the lines its train may have
    been: its own, and any whose shared track leads from its board station to
    its alight. A ride on no known line may have been any. -/
structure RideEnds where
  key : Array Nat
  keys : Array (Nat × Nat)
  lineOf : Array Nat

def rideEnds (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph)
    (onLine : String → Array (Nat × ChainNode)) (legList : Array Leg)
    (alightAt : Array (Option Nat)) : RideEnds := Id.run do
  let lines := Assemble.namedLines c
  let any := (1 <<< (lines.size + 1)) - 1
  let waits := Assemble.waitsFor c
  let lineNo := fun (l : String) => ((lines.findIdx? (· == l)).map (· + 1)).getD 0
  let lineOf := legList.map fun (l, li, _) =>
    match namedLine c.states[l]!, (waits[li]?).bind id with
    | some line, _ => lineNo line
    | none, some line => lineNo line
    | none, none => 0
  let mut keys : Array (Nat × Nat) := #[(0, 0)]
  let mut key := Array.replicate (legList.size * T) 0
  let some g := g? | return { key, keys, lineOf }
  let mut foot : Std.HashMap String (Std.HashSet String) := {}
  let mut shared : Std.HashMap (Nat × Nat) (Std.HashMap String Nat) := {}
  let mut runs : Std.HashMap (Nat × Nat × Nat) Nat := {}
  for ((l, _, st?), ai) in legList.zipIdx do
    if (c.states[l]!).mode != .train then continue
    let me := lineOf[ai]!
    let line := lines.getD (me - 1) ""
    let own := if me == 0 then any else 1 <<< (me - 1)
    for e in [0:T] do
      let to := alightAt[ai * T + e]!
      let mut same := own
      if let (some (si, σ), some ti) := (st?, to) then
        match runs.get? (me, si, ti) with
        | some m => same := m
        | none =>
          if let some (_, τ) := (onLine line).find? (·.1 == ti) then
            for n in [σ, τ] do
              if !foot.contains n.id then foot := foot.insert n.id (StationChain.stationFootprintNodes g n)
            for (other, oi) in lines.zipIdx do
              if oi + 1 == me then continue
              let k := (min me (oi + 1), max me (oi + 1))
              if !shared.contains k then shared := shared.insert k (sharedTrack g line other)
              if joins (shared.getD k {}) (foot.getD σ.id {}) (foot.getD τ.id {}) then same := same ||| (1 <<< oi)
          runs := runs.insert (me, si, ti) same
      let k := ((to.map (· + 1)).getD 0, same)
      let i ← match keys.findIdx? (· == k) with
        | some i => pure i
        | none => keys := keys.push k; pure (keys.size - 1)
      key := key.set! (ai * T + e) i
  return { key, keys, lineOf }

/-- `Journey.Tables.linesAt`. -/
def linesAt (lines : Array String) (stations : Nat) (onLine : String → Array (Nat × ChainNode)) : Array Nat :=
  lines.zipIdx.foldl (fun out (line, i) => (onLine line).foldl (fun out (si, _) => out.modify si (· ||| 1 <<< i)) out)
    (Array.replicate stations (1 <<< lines.size))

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
    `e`, the walk's share against the way from it to the station. -/
def tailBack (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) : FloatArray := Id.run do
  let mut out := floats (seen.stations.size * T) journeyZero
  for s in [0:seen.stations.size] do
    for e in [0:T] do
      let u := dark.litTo[e]!
      if u == 0 || u == e + 1 then continue
      let foot := onFoot c (seen.last.get! (s * T + (u - 1))) (e + 2 - u)
      out := out.set! (s * T + e) (max journeyZero (foot - (dark.share.get! (e + 1) - dark.share.get! u)))
  return out

/-- `Journey.Tables.toWay`: from the last fix by minute `e` to the station, in the
    time between. -/
def toWay (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (dark : Dark) : FloatArray := Id.run do
  let mut out := floats (seen.stations.size * T) journeyZero
  for s in [0:seen.stations.size] do
    for e in [0:T] do
      let u := dark.litTo[e]!
      if u != 0 then out := out.set! (s * T + e) (onFoot c (seen.last.get! (s * T + (u - 1))) (e + 2 - u))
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

/-- Each leg's first-leg context: its base leg's, and a train's `besideStay`. -/
def firstCtxOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (legList : Array Leg) (firstCtx : FloatArray) :
    FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (legList.size * T) journeyZero
  let stay := besideStay T S seen.here fun t => (c.obs[t]?).any fun o => o.gps.isSome || o.prevGpsFix.isSome
  for ((l, bi, st?), li) in legList.zipIdx do
    let from? := trainStation c S l (st?.map (·.1))
    for t in [0:T] do
      let v := firstCtx.get! (bi * T + t)
      out := out.set! (li * T + t) (match from? with
        | some si => if t == 0 then v else v + stay.get! (si * T + (t - 1))
        | none => v)
  return out

/-- What a journey pays to end in a train (`besideStay`), by the station the train
    ends at (`alightTables`); nothing where the day goes on. -/
def lastCtxOf (c : Assemble.ModelContext) (T : Nat) (seen : Seen) (legList : Array Leg)
    (alightAt : Array (Option Nat)) : FloatArray := Id.run do
  let S := seen.stations.size
  let mut out := floats (legList.size * T) journeyZero
  let stay := besideStay T S seen.next fun t => (fixBefore c t).isSome || ((c.obs[t]?).bind (·.nextGpsFix)).isSome
  for ((l, _, _), li) in legList.zipIdx do
    if (c.states[l]!).mode != .train then continue
    for e in [0:T - 1] do
      out := out.set! (li * T + e) (stay.get! ((alightAt[li * T + e]!).getD S * T + (e + 1)))
  return out

/-- Per duration slot and length, the duration prior's base by `prior`
    (`Assemble.durPriorBase`, or `durPriorOpen` for a leg still under way). -/
def durBase (prior : Nat → Nat → Float) (maxJ : Nat) (legSlots reps : Array Nat) : FloatArray := Id.run do
  let mut out := floats (legSlots.size * maxJ) journeyZero
  for (cls, slot) in legSlots.zipIdx do
    for d0 in [0:maxJ] do
      out := out.set! (slot * maxJ + d0) (prior reps[cls]! (d0 + 1))
  return out

/-- The train legs' calling evidence (`Journey.stopTerm`'s tables). -/
structure StopTables where
  pre : FloatArray := FloatArray.empty
  alight : Array (Option Nat) := #[]
  alightPre : Array FloatArray := #[]
  alightActive : Array (FloatArray × Array Nat) := #[]
  active : FloatArray := FloatArray.empty
  activeFirst : Array Nat := #[]
  alightKey : Array (String × String) := #[]

/-- The calling evidence (`StationStops`) under the record's `stops`; empty
    without them or the graph. -/
def stopTables (c : Assemble.ModelContext) (T : Nat) (stops? : Option StopCalls.Params)
    (g? : Option ChainGraph) (sv : Served) (legList : Array Leg)
    (alightName : Array (Option String)) : StopTables :=
  match stops?, g? with
  | some sp, some g => Id.run do
    let L := legList.size
    let ps := StationStops.passes g c.obs
    let stopOf := fun (line st : String) => (sv.stations line).bind (ServedStations.servedStop · st)
    let lineOf := fun (l : Nat) =>
      let st := c.states[l]!
      if st.mode != .train then none else
      st.lineName.filter fun n => !Emissions.isPlaceholderLine n
    let mut passesOf : Std.HashMap String (Array (StationStops.Pass × String)) := {}
    let mut pre := floats (L * (T + 1)) journeyZero
    let mut active := floats (L * T) journeyZero
    let mut activeFirst : Array Nat := Array.replicate (L * T) T
    let mut alightIdx : Array (Option Nat) := Array.replicate (L * T) none
    let mut alightPre : Array FloatArray := #[]
    let mut alightActive : Array (FloatArray × Array Nat) := #[]
    let mut alightKey : Std.HashMap (String × String) Nat := {}
    let mut alightKeys : Array (String × String) := #[]
    for (entry, li) in legList.zipIdx do
      let (l, _, st?) := entry
      let some line := lineOf l | continue
      let mine := (passesOf.get? line).getD (StationStops.atStops ps (stopOf line))
      passesOf := passesOf.insert line mine
      let board := (st?.bind (·.2.stationName)).bind fun n => (stopOf line n).map (·.1)
      let row := StationStops.prefixSum (StationStops.lineEvidence sp mine T board)
      for t in [0:T + 1] do pre := pre.set! (li * (T + 1) + t) (row.get! t)
      let (act, actFirst) := StationStops.activeEvidence sp mine T board
      for t in [0:T] do
        active := active.set! (li * T + t) (act.get! t)
        activeFirst := activeFirst.set! (li * T + t) actFirst[t]!
      for e in [0:T] do
        let some a := alightName[li * T + e]! | continue
        let some (stop, _) := stopOf line a | continue
        let k ← match alightKey.get? (line, stop) with
          | some k => pure k
          | none =>
            let k := alightPre.size
            let there := mine.filter (·.2 == stop)
            alightPre := alightPre.push (StationStops.prefixSum (StationStops.lineEvidence sp there T))
            alightActive := alightActive.push (StationStops.activeEvidence sp there T)
            alightKey := alightKey.insert (line, stop) k
            alightKeys := alightKeys.push (line, stop)
            pure k
        alightIdx := alightIdx.set! (li * T + e) (some k)
    return { pre, alight := alightIdx, alightPre, alightActive, active, activeFirst, alightKey := alightKeys }
  | _, _ => {}

/-- The journey's tables over the day: `legs` the leg states, `trans` and
    `firstCtx` their transitions (`buildTransitions`), `legDur` their durations
    by slot, `g?` and `rels?` the rail graph and its stop relations. -/
def buildTables (c : Assemble.ModelContext) (T maxJ jI : Nat)
    (legs legSlots durClass reps : Array Nat) (slotOfCls : Nat → Option Nat)
    (legDur trans firstCtx : FloatArray)
    (g? : Option ChainGraph) (rels? : Option (Array RailStopRelation)) : Journey.Tables :=
  let jp := c.segEm.p.journey.get!
  let seen := seenOf c T g?
  let sv := Served.of c rels?
  let lineStops : Std.HashMap String (Array (Nat × ChainNode)) := match g? with
    | none => {}
    | some g => (Assemble.namedLines c).foldl (fun m line =>
        if m.contains line then m else m.insert line (stationsOn g sv seen.stations line)) {}
  let onLine := fun (line : String) => lineStops.getD line #[]
  let ridesAndWaits := allLegs c legs seen.stations onLine
  let (expectedMin, alightAt, pairPathM, pairCalls) := alightTables c T g? sv seen onLine ridesAndWaits
  -- A walk at a station: a leg for each a ride may end at in the dark.
  let after := darkAlights c T alightAt
  let foot := legs.findIdx? (isFoot c)
  let atStations : Array Leg := (Array.range seen.stations.size).filterMap fun si => do
    let li ← foot
    guard (after.contains si)
    return (legs[li]!, li, some (si, ← (← seen.stations[si]?).places[0]?))
  let legList := ridesAndWaits ++ atStations
  let alightAt := alightAt ++ Array.replicate (atStations.size * T) none
  let expectedMin := (List.range (atStations.size * T)).foldl (fun xs _ => xs.push negInf) expectedMin
  let legOuter := legList.map (·.1)
  let baseOf := legList.map (·.2.1)
  let starts := reachStarts c T seen legList after
  let station := legList.map fun (_, _, st?) => st?.isSome
  let okBase := baseOk c legs
  let alightName := alightAt.map fun a? => a?.bind fun si => seen.stations[si]?.map (·.name)
  let rides := rideEnds c T g? onLine legList alightAt
  let walks := walksOf c legList
  let inPlace := fun (w : Journey.Walk) => w == .to || w == .at
  -- A journey ends in no wait, and in no walk that leads to a station.
  let ends := fun (ai : Nat) => !isWaitLeg c legOuter[ai]! && !inPlace walks[ai]!
  let dark := darkOf c T
  let st := stopTables c T jp.stops g? sv legList alightName
  { T, maxJ, journey := jI, legs := legOuter, legName := legNames c legList walks, baseOf, nBase := legs.size
    stopPre := st.pre, stopAlight := st.alight, stopAlightPre := st.alightPre, stopAlightActive := st.alightActive
    stopActive := st.active, stopActiveFirst := st.activeFirst, stopAlightKey := st.alightKey
    legStation := legList.map fun (l, _, st?) => if isFoot c l then none else st?.bind (·.2.stationName)
    legNode := legList.map fun (_, _, st?) => st?.map fun (_, n) => (n.lat, n.lon)
    legSlot := legOuter.map (fun l => (slotOfCls durClass[l]!).getD 0)
    nSlots := legSlots.size, emitPre := emitPrefix c T legs, entry := entryTable c T legs, legDur
    trans := transUnder T okBase legs.size trans
    emitRow := legList.zipIdx.map fun ((_, li, _), ai) => if inPlace walks[ai]! then legs.size else li
    first := legOuter.zipIdx.map fun (l, ai) => if walks[ai]! == .at || walks[ai]! == .off then negInf
      else legPrior c legs true jp.firstLeg l
    last := legOuter.zipIdx.map fun (l, ai) => if ends ai then legPrior c legs false jp.lastLeg l else negInf
    firstCtx := firstCtxOf c T seen legList firstCtx, lastCtx := lastCtxOf c T seen legList alightAt
    stationLeg := station, reachStarts := starts, reachMask := reachMask T station starts
    expectedMin, alightName, pairPathM, pairCalls
    boardAt := boardAt c T seen dark legList
    endAt := endTable c T seen dark onLine legList alightAt
    stationKey := seen.stations.map fun s => (s.name, ((s.places[0]?).map fun n => (n.lat, n.lon)).getD (0, 0))
    boardOf := legList.map fun (_, _, st?) => (st?.map (·.1 + 1)).getD 0
    lineOf := rides.lineOf, endKey := rides.key, endKeys := rides.keys
    linesAt := linesAt (Assemble.namedLines c) seen.stations.size onLine
    durBaseF := durBase (Assemble.durPriorBase c) maxJ legSlots reps
    openEnd := c.openEnd
    durOpenF := if c.openEnd then durBase (Assemble.durPriorOpen c) maxJ legSlots reps else FloatArray.empty
    standing := jp.platform.map (standingOf c T seen dark legList)
    changeDur := match jp.change with
      | none => FloatArray.empty
      | some (shape, rate) => (List.range maxJ).foldl (fun out d0 => out.push (c.weights.duration
          * Duration.logDurationProbWith (natToFloat (d0 + 1)) { alpha := shape, beta := rate, sampleCount := 0 } 1
            Duration.HARD_FLOOR_LOG_PROB)) FloatArray.empty
    walk := walks, nextLit := dark.nextLit
    leadBack := leadBack c T seen dark rides.keys, tailBack := tailBack c T seen dark, toWay := toWay c T seen dark
    pairOk := pairOk c seen.stations legList walks, mayEnd := (Array.range legList.size).map ends, baseOk := okBase }

/-! ## Guards -/

-- A kilometre takes a train a good fifty seconds, two over a minute and a half.
#guard leastSeconds 1000 > 50 && leastSeconds 1000 < 55 && leastSeconds 2000 > 90

-- A position repeated to the centimetre dates from when it was new.
private def shows (m : Int) (lats : List Float) : Observation.ObsRow :=
  { (default : Observation.ObsRow) with ts := m * 60, reported := lats.zipIdx.map fun (la, i) => ⟨m * 60 + 20 * i, la, 0, none⟩ }
#guard shownFrom #[shows 0 [51.5, 51.501], shows 1 [51.501, 51.501], shows 2 [], shows 3 [51.501, 51.52]] 4 == #[20, 20, 20, 200]

-- What may follow a walk: a ride from Alpha, a ride from no station. One with a
-- fix leads to either, a dark one only where what is known of its ends allows.
private def line : Assemble.ModelContext :=
  let edge : RouteModel.RouteEdge :=
    { id := "1", geometry := [⟨51.5, 0⟩, ⟨51.52, 0⟩], lineMemberships := ["Jubilee Line"], startNode := "a", endNode := "b" }
  Assemble.buildContext #[] (RouteModel.buildRouteGraphModel #[edge]) [] {} {} none { sigmaW := 8, rho := 0.8, byMode := [] }
private def stateOf (p : Emissions.State → Bool) : Nat := (line.states.findIdx? p).getD 0
private def alpha : ChainNode := ⟨"a", 51.5, 0, some "Alpha", ["1"]⟩
private def bravo : ChainNode := ⟨"b", 51.52, 0, some "Bravo", ["1"]⟩
private def after (kind : Journey.Walk) (at_ : Option (Nat × ChainNode)) : List Bool :=
  let ride := stateOf (·.lineName == some "Jubilee Line")
  let legs : Array Leg := #[(stateOf (·.mode == .walking), 0, at_), (ride, 1, some (0, alpha)), (ride, 1, none)]
  let ok := pairOk line #[⟨"Alpha", #[alpha]⟩, ⟨"Bravo", #[bravo]⟩] legs #[kind, .none, .none]
  [ok[1]!, ok[2]!]
#guard after .lit none == [true, true]
#guard after .dark none == [false, true] && after .off none == [false, false] && after .to none == [true, false]
#guard after .at (some (0, alpha)) == [true, false] && after .at (some (1, bravo)) == [false, false]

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
