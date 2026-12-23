import Verified.Hsmm.Journey
import Verified.Hsmm.Assemble
import Verified.Hsmm.StationChain
import Verified.Hsmm.ServedStations
import Verified.Hsmm.StopCalls
import Verified.Hsmm.StationStops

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
open Verified.FloatConst (floats natToFloat negInf)

/-- The floor under one minute's emission in the journey's leg prefix sums:
    a leg over 240 such minutes stays inside the packed envelope. -/
def journeyEmitFloor : Float := -10000
/-- A Float zero for the journey builders' loops (a literal there is a GMP call). -/
def journeyZero : Float := 0
/-- How near a fix must be to a station for a leg to board or alight there. -/
def journeyReachM : Float := 400
/-- How stale a neighbouring fix may be to stand for a dark minute's position. -/
def journeyFixStaleS : Int := 360
/-- The same window in whole minutes, for the alight's search forward. -/
def journeyFixStaleMin : Nat := (journeyFixStaleS / 60).toNat
/-- The most a board station far from the fixes costs a leg (nats), as the
    journey's record was fitted with it. -/
def journeyAnchorClamp : Float := -6
def journeyKmPerM : Float := 0.001
def journeyMinPerHour : Float := 60

/-- A position, `(lat, lon)`. -/
abbrev Coord := Float × Float

/-- A leg: its outer state, its base leg's index, and the station a named
    line's leg or a wait boards at. -/
abbrev Leg := Nat × Nat × Option ChainNode

/-- Per leg, the prefix sums of its minutes' emissions. A minute a leg cannot
    emit is −∞ per cell in the outer trellis; in a prefix sum it would poison
    every later minute, so it is floored: still far beyond any leg that spans
    it. -/
def emitPrefix (c : Assemble.ModelContext) (T : Nat) (legs : Array Nat) : FloatArray := Id.run do
  let mut out := floats (legs.size * (T + 1)) journeyZero
  for (l, li) in legs.zipIdx do
    let mut acc := journeyZero
    for t in [0:T] do
      let v := Assemble.emitAt c t l
      acc := acc + (if v < journeyEmitFloor then journeyEmitFloor else v)
      out := out.set! (li * (T + 1) + t + 1) acc
  return out

/-- Per leg and minute, the entry prior of starting there. -/
def entryTable (c : Assemble.ModelContext) (T : Nat) (legs : Array Nat) : FloatArray := Id.run do
  let mut out := floats (legs.size * T) journeyZero
  for (l, li) in legs.zipIdx do
    for t in [0:T] do
      out := out.set! (li * T + t) (Assemble.entryAt c t l)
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

/-! ## Where he was at a minute -/

/-- A minute's position: its fix, else the one before within the stale window. -/
def fixAt (c : Assemble.ModelContext) (t : Nat) : Option Coord := match c.obs[t]? with
  | none => none
  | some o => match o.gps with
    | some gp => some (gp.lat, gp.lon)
    | none => match o.prevGpsFix with
      | some f => if o.ts - f.ts ≤ journeyFixStaleS then some (f.lat, f.lon) else none
      | none => none

/-- The last raw fix of the minute, not its median: where he was when the next
    minute began. A minute straddling an arrival puts its median between the
    two stations and its first fix at the one before. -/
def fixBefore (c : Assemble.ModelContext) (t : Nat) : Option Coord := match c.obs[t]? with
  | none => none
  | some o => match o.lastFix with
    | some f => some (f.lat, f.lon)
    | none => match o.gps with
      | some gp => some (gp.lat, gp.lon)
      | none => none

/-- `fixBefore`, or the next fix within the stale window for a dark minute. -/
def fixAfter (c : Assemble.ModelContext) (t : Nat) : Option Coord := match fixBefore c t with
  | some f => some f
  | none => match c.obs[t]? with
    | none => none
    | some o => match o.nextGpsFix with
      | some f => if f.ts - o.ts ≤ journeyFixStaleS then some (f.lat, f.lon) else none
      | none => none

/-- Within reach of a station (`journeyReachM`). -/
def nearFix (f : Option Coord) (n : ChainNode) : Bool :=
  match f with
  | some (la, lo) => FloatScore.haversineMeters la lo n.lat n.lon ≤ journeyReachM
  | none => false

/-! ## Which stations a line serves -/

/-- Each line's served stations, once: matching a line to its relations parses
    every relation's name, and the legs' tables ask per station. -/
structure Served where
  rels? : Option (Array RailStopRelation)
  sets : Std.HashMap String (Option (Std.HashSet String))

def Served.of (c : Assemble.ModelContext) (rels? : Option (Array RailStopRelation)) : Served :=
  { rels?, sets := match rels? with
      | none => {}
      | some rels => c.states.foldl (fun m st => match st.lineName with
        | some line => if m.contains line then m
          else m.insert line (ServedStations.servedStationSet rels line)
        | none => m) {} }

/-- A line's served stations; `none` without relations or for a line they do
    not name. -/
def Served.stations (s : Served) (line : String) : Option (Std.HashSet String) := match s.rels? with
  | none => none
  | some rels => match s.sets.get? line with
    | some x => x
    | none => ServedStations.servedStationSet rels line

/-- A station is a line's only where the relations have the line calling
    there; without relations, where the line's track passes it. -/
def Served.on (s : Served) (line : String) (n : ChainNode) : Bool :=
  match s.rels?, n.stationName with
  | some _, some name =>
    match s.stations line with
    | some served => ServedStations.stationNameServed served name
    | none => true
  | _, _ => true

/-! ## The legs -/

/-- S2: beside each base leg, a named line's leg per board station within reach
    of the fixes (sharing its base's tables, priced by the along-line path to
    the station the fixes end at), and a wait per station within reach. -/
def allLegs (c : Assemble.ModelContext) (legs : Array Nat) (g? : Option ChainGraph)
    (fixes : Array (Option Coord)) (sv : Served) : Array Leg := Id.run do
  let mut out : Array Leg := legs.zipIdx.map fun (l, li) => (l, li, none)
  let some g := g? | return out
  -- Within reach of some fix of the day, once per node: the cheap test
  -- first, the track geometry only for the stations it keeps.
  let nearAny : Array Bool := g.nodes.map fun n =>
    n.stationName.isSome && fixes.any (fun f => nearFix f n)
  for (l, li) in legs.zipIdx do
    let st := c.states[l]!
    match st.mode, st.lineName with
    | .train, some line =>
      if Emissions.isPlaceholderLine line then continue
      for (n, ni) in g.nodes.zipIdx do
        if !nearAny[ni]! then continue
        if !StationChain.stationOnLine g line n then continue
        if !sv.on line n then continue
        out := out.push (l, li, some n)
    | .stationary, some _ =>
      -- The wait: a leg per station within reach of the fixes.
      for (n, ni) in g.nodes.zipIdx do
        if nearAny[ni]! then out := out.push (l, li, some n)
    | _, _ => pure ()
  return out

/-- The legs that lie on a path, as indices into `allLegs`. A wait continues
    only into a ride boarding at its node (`pairOk`) and never ends a journey,
    so a wait where no ride leg boards is not built. It still counts in
    `boardAt`'s best station. -/
def keptLegs (c : Assemble.ModelContext) (all : Array Leg) : Array Nat :=
  let boards : Std.HashSet String := all.foldl (fun acc (l, _, st?) =>
    match (c.states[l]!).mode, st? with
    | .train, some n => acc.insert n.id
    | _, _ => acc) {}
  (Array.range all.size).filter fun i =>
    match all[i]! with
    | (l, _, some n) => (c.states[l]!).lineName != some Assemble.WAIT_MARK || boards.contains n.id
    | _ => true

/-- A leg's key, a station leg's with `@<station>`. -/
def legNames (c : Assemble.ModelContext) (legList : Array Leg) : Array String :=
  legList.map fun (l, _, st?) =>
    let base := StateSpace.stateKey c.states[l]!
    match st? with
    | some n => base ++ "@" ++ (n.stationName.getD n.id)
    | none => base

def isWaitLeg (c : Assemble.ModelContext) (l : Nat) : Bool :=
  (c.states[l]!).lineName == some Assemble.WAIT_MARK

/-- The pair rule beside the base matrix: a wait at σ is followed by a ride
    boarding at σ and by nothing else (a pause inside a walk is the walk's);
    other legs pair freely. The wait never ends a journey (`Tables.last`). -/
def pairOk (c : Assemble.ModelContext) (legList : Array Leg) : Array Bool := Id.run do
  let L := legList.size
  let mut out := Array.replicate (L * L) true
  for (ea, ai) in legList.zipIdx do
    let (la, _, sa) := ea
    if !isWaitLeg c la then continue
    for (eb, bi) in legList.zipIdx do
      let (lb, _, sb) := eb
      let ok := match (c.states[lb]!).mode, sa, sb with
        | .train, some x, some y => x.id == y.id
        | _, _, _ => false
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

/-! ## Where a leg may start -/

/-- Per leg, the minutes it may start; empty for a leg with no station. A ride
    begins where the fixes leave its board station. A minute with its own fix
    at the station starts one only when the next minute is away; a carried fix
    (a dark platform) may start one. -/
def reachStarts (c : Assemble.ModelContext) (T : Nat) (fixes : Array (Option Coord))
    (legList : Array Leg) : Array (Array Nat) :=
  legList.map fun (l, _, st?) =>
    match st? with
    | none => #[]
    | some n =>
      let near := fun (t : Nat) => nearFix fixes[t]! n
      let seen := fun (t : Nat) => match c.obs[t]? with | some o => o.gps.isSome | none => false
      -- Seen at the station as the minute ends (its own last fix): a slow
      -- pull-away leaves the first moving minute's median within reach,
      -- and the dark minute after the tunnel says nothing.
      let stillHere := fun (t : Nat) => t < T && seen t
        && nearFix (match fixBefore c t with | some f => some f | none => fixes[t]!) n
      if (c.states[l]!).mode == .train then
        (Array.range T).filter fun t => near t && (!seen t || !stillHere t || !stillHere (t + 1))
      else (Array.range T).filter near

/-- Where each leg may begin, per leg and minute: a station leg at its
    `reachStarts`, any other anywhere. -/
def reachMask (T : Nat) (station : Array Bool) (starts : Array (Array Nat)) : Array Bool := Id.run do
  let mut out := Array.replicate (starts.size * T) true
  for (ts, li) in starts.zipIdx do
    if !station[li]! then continue
    for t in [0:T] do out := out.set! (li * T + t) false
    for t in ts do out := out.set! (li * T + t) true
  return out

/-- The board station against the fix of the minute before the leg — where he
    stood when the ride began (the leg's own first minute already moves): the
    chain's anchor form, relative to the best station at that minute, over
    every leg of `all` and kept for `keptIdx`. -/
def boardAt (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph)
    (fixes : Array (Option Coord)) (all : Array Leg) (keptIdx : Array Nat) : FloatArray := Id.run do
  let LA := all.size
  let mut raw := floats (LA * T) journeyZero
  let mut has := Array.replicate (LA * T) false
  -- A station is a complex of nodes (one per line's platforms); the leg's
  -- distance is its name's nearest node, so two lines boarded at the same
  -- station tie here and their pairs decide.
  let stationNodes : Std.HashMap String (Array ChainNode) :=
    match g? with
    | none => {}
    | some g => g.nodes.foldl (fun m n => match n.stationName with
        | some name => m.insert name ((m.getD name #[]).push n)
        | none => m) {}
  for (entry, li) in all.zipIdx do
    let (_, _, st?) := entry
    let some n := st? | continue
    let nodes := match n.stationName with
      | some name => stationNodes.getD name #[n]
      | none => #[n]
    for t in [0:T] do
      let f := if t == 0 then fixes[t]! else match fixBefore c (t - 1) with
        | some f => some f | none => fixes[t]!
      match f with
      | none => pure ()
      | some (la, lo) =>
        let dM := nodes.foldl (fun acc x =>
          min acc (FloatScore.haversineMeters la lo x.lat x.lon))
          (FloatScore.haversineMeters la lo n.lat n.lon)
        let z := dM / StationChain.STATION_SIGMA_M
        raw := raw.set! (li * T + t) (max journeyAnchorClamp (-(Journey.HALF * z * z)))
        has := has.set! (li * T + t) true
  let mut out := floats (keptIdx.size * T) journeyZero
  for t in [0:T] do
    let mut mx := negInf
    for ai in [0:LA] do
      if has[ai * T + t]! then mx := max mx (raw.get! (ai * T + t))
    if mx == negInf then continue
    for (ai, li) in keptIdx.zipIdx do
      if has[ai * T + t]! then out := out.set! (li * T + t) (raw.get! (ai * T + t) - mx)
  return out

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

/-- Per minute, the station of `line` the fixes put the minute's end at: the
    nearest of `nearE`'s that the line's track passes and its relations serve.
    The track test runs once per station that comes within reach. -/
def alightsOnLine (g : ChainGraph) (sv : Served) (line : String)
    (nearE : Array (Option (Array (ChainNode × Float)))) : Array (Option ChainNode) :=
  let onLine : Std.HashMap String Bool := nearE.foldl (fun m ns? =>
    (ns?.getD #[]).foldl (fun m (n, _) => if m.contains n.id then m
      else m.insert n.id (StationChain.stationOnLine g line n && sv.on line n)) m) {}
  nearE.map fun ns? => match ns? with
  | none => none
  | some ns =>
    let near := ns.filter fun (n, _) => onLine.getD n.id false
    (near.foldl (fun (bestN : Option (ChainNode × Float)) (n, d) =>
      match bestN with
      | none => some (n, d)
      | some (_, bd) => if d < bd then some (n, d) else bestN) none).map (·.1)

/-- Per station leg and end minute: the ride's expected minutes, the station
    it alights at (`stopAlight`), the along-line path there (m) and the calls
    between the pair; `−∞` and `none` where the fixes name no arrival. -/
def alightTables (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) (sv : Served)
    (legList : Array Leg) :
    FloatArray × Array (Option String) × FloatArray × FloatArray := Id.run do
  let L := legList.size
  let mut out := floats (L * T) negInf
  let mut names : Array (Option String) := Array.replicate (L * T) none
  let mut pathOut := floats (L * T) negInf
  let mut callsOut := floats (L * T) negInf
  let some g := g? | return (out, names, pathOut, callsOut)
  -- The stations within reach of each minute's next fix, once for every
  -- line (each line then keeps those on its track).
  let nearE : Array (Option (Array (ChainNode × Float))) :=
    (Array.range T).map fun e => (fixAfter c e).map fun (la, lo) =>
      StationChain.stationsNear g la lo journeyReachM
  let mut alightCache : Std.HashMap String (Array (Option ChainNode)) := {}
  -- The calls between a pair, once per (line, board, alight).
  let mut stopsCache : Std.HashMap (String × String × String) (Option Nat) := {}
  let mut footCache : Std.HashMap String (Std.HashSet String) := {}
  for (entry, li) in legList.zipIdx do
    let (l, _, st?) := entry
    let some σ := st? | continue
    let line := (c.states[l]!).lineName.getD ""
    let alights := match alightCache.get? line with
      | some a => a
      | none => alightsOnLine g sv line nearE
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
    -- The path along the line from the board's footprint to a station's.
    let pathTo := fun (fc : Std.HashMap String (Std.HashSet String)) (n : ChainNode) =>
      let (goal, fc2) := footOf fc n
      (goal.fold (fun (acc : Option Float) id => match dist.get? id with
        | none => acc
        | some d => match acc with | none => some d | some bd => if d < bd then some d else acc) none, fc2)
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
        | some r =>
          if r.stationName == σ.stationName then break
          let (pm, fc2) := pathTo footCache r
          footCache := fc2
          passedM := max passedM (pm.getD journeyZero)
        | none => pure ()
        if t == 0 || e - t ≥ journeyFixStaleMin then break
        t := t - 1
      let mut m := e + 1
      let mut found : Option (ChainNode × Option Float) := none
      while m < T && m ≤ e + journeyFixStaleMin do
        match fixAfter c m, alights[m]! with
        | some (la, lo), some a =>
          -- The same station is no ride: a station is several nodes,
          -- and a node of the board station within reach would price a
          -- ride to itself.
          if FloatScore.haversineMeters la lo σ.lat σ.lon > journeyReachM
              && a.stationName != σ.stationName then
            let (pm, fc2) := pathTo footCache a
            footCache := fc2
            if pm.getD passedM ≥ passedM then
              found := some (a, pm)
              break
        | _, _ => pure ()
        m := m + 1
      let some (a, pm) := found | continue
      names := names.set! (li * T + e) a.stationName
      match pm with
      | some pathM =>
        let calls ← match sv.rels?, σ.stationName, a.stationName with
          | some rels, some sa, some sb =>
            match stopsCache.get? (line, sa, sb) with
            | some k => pure k
            | none =>
              let k := ServedStations.intermediateStops rels line sa sb
              stopsCache := stopsCache.insert (line, sa, sb) k
              pure k
          | _, _, _ => pure none
        out := out.set! (li * T + e) (rideMinutes calls pathM)
        pathOut := pathOut.set! (li * T + e) pathM
        callsOut := callsOut.set! (li * T + e) (match calls with
          | some k => natToFloat k
          | none => negInf)
      | none => pure ()
  return (out, names, pathOut, callsOut)

/-! ## The small tables -/

/-- Each leg's first-leg context, its base leg's. -/
def firstCtxOf (T : Nat) (baseOf : Array Nat) (firstCtx : FloatArray) : FloatArray := Id.run do
  let mut out := floats (baseOf.size * T) journeyZero
  for (bi, li) in baseOf.zipIdx do
    for t in [0:T] do
      out := out.set! (li * T + t) (firstCtx.get! (bi * T + t))
  return out

/-- Per duration slot and length, the duration prior's base by `prior`
    (`Assemble.durPriorBase`, or `durPriorOpen` for a leg still under way). -/
def durBase (prior : Nat → Nat → Float) (maxJ : Nat) (legSlots reps : Array Nat) : FloatArray := Id.run do
  let mut out := floats (legSlots.size * maxJ) journeyZero
  for (cls, slot) in legSlots.zipIdx do
    for d0 in [0:maxJ] do
      out := out.set! (slot * maxJ + d0) (prior reps[cls]! (d0 + 1))
  return out

/-- The train legs' calling evidence (`StationStops`) under the record's
    `stops`: `(stopPre, stopAlight, stopAlightPre, stopActive, stopActiveFirst,
    stopAlightKey)`, empty without the record's `stops` or the graph. -/
def stopTables (c : Assemble.ModelContext) (T : Nat) (stops? : Option StopCalls.Params)
    (g? : Option ChainGraph) (sv : Served) (legList : Array Leg)
    (alightName : Array (Option String)) :
    FloatArray × Array (Option Nat) × Array FloatArray × FloatArray × Array Nat
      × Array (String × String) :=
  match stops?, g? with
  | some sp, some g => Id.run do
    let L := legList.size
    let ps := StationStops.passes g c.obs
    let calls := fun (line : String) (st : String) => match sv.stations line with
      | some served => ServedStations.stationNameServed served st
      | none => false
    let lineOf := fun (l : Nat) =>
      let st := c.states[l]!
      if st.mode != .train then none else
      st.lineName.filter fun n => !Emissions.isPlaceholderLine n
    let mut pre := floats (L * (T + 1)) journeyZero
    let mut active := floats (L * T) journeyZero
    let mut activeFirst : Array Nat := Array.replicate (L * T) T
    let mut alightIdx : Array (Option Nat) := Array.replicate (L * T) none
    let mut alightPre : Array FloatArray := #[]
    let mut alightKey : Std.HashMap (String × String) Nat := {}
    let mut alightKeys : Array (String × String) := #[]
    for (entry, li) in legList.zipIdx do
      let (l, _, st?) := entry
      let some line := lineOf l | continue
      let row := StationStops.prefixSum
        (StationStops.lineEvidence sp ps T (calls line) (st?.bind (·.stationName)))
      for t in [0:T + 1] do pre := pre.set! (li * (T + 1) + t) (row.get! t)
      let (act, actFirst) := StationStops.activeEvidence sp ps T (calls line)
        (st?.bind (·.stationName))
      for t in [0:T] do
        active := active.set! (li * T + t) (act.get! t)
        activeFirst := activeFirst.set! (li * T + t) actFirst[t]!
      for e in [0:T] do
        let some a := alightName[li * T + e]! | continue
        let k ← match alightKey.get? (line, a) with
          | some k => pure k
          | none =>
            let k := alightPre.size
            alightPre := alightPre.push (StationStops.prefixSum
              (StationStops.lineEvidence sp ps T (fun x => x == a && calls line x)))
            alightKey := alightKey.insert (line, a) k
            alightKeys := alightKeys.push (line, a)
            pure k
        alightIdx := alightIdx.set! (li * T + e) (some k)
    return (pre, alightIdx, alightPre, active, activeFirst, alightKeys)
  | _, _ => (FloatArray.empty, #[], #[], FloatArray.empty, #[], #[])

/-- The journey's tables over the day: `legs` the leg states, `trans` and
    `firstCtx` their transitions (`buildTransitions`), `legDur` their durations
    by slot, `g?` and `rels?` the rail graph and its stop relations. -/
def buildTables (c : Assemble.ModelContext) (T maxJ jI : Nat)
    (legs legSlots durClass reps : Array Nat) (slotOfCls : Nat → Option Nat)
    (legDur trans firstCtx : FloatArray)
    (g? : Option ChainGraph) (rels? : Option (Array RailStopRelation)) : Journey.Tables :=
  let jp := c.segEm.p.journey.get!
  let fixes : Array (Option Coord) := (Array.range T).map (fixAt c)
  let sv := Served.of c rels?
  let all := allLegs c legs g? fixes sv
  let keptIdx := keptLegs c all
  let legList := keptIdx.map (all[·]!)
  let legOuter := legList.map (·.1)
  let baseOf := legList.map (·.2.1)
  let starts := reachStarts c T fixes legList
  let station := legList.map fun (_, _, st?) => st?.isSome
  let okBase := baseOk c legs
  let (expectedMin, alightName, pairPathM, pairCalls) := alightTables c T g? sv legList
  let (stopPre, stopAlight, stopAlightPre, stopActive, stopActiveFirst, stopAlightKey) :=
    stopTables c T jp.stops g? sv legList alightName
  { T, maxJ, journey := jI, legs := legOuter, legName := legNames c legList, baseOf, nBase := legs.size
    stopPre, stopAlight, stopAlightPre, stopActive, stopActiveFirst, stopAlightKey
    legStation := legList.map fun (_, _, st?) => st?.bind (·.stationName)
    legNode := legList.map fun (_, _, st?) => st?.map fun n => (n.lat, n.lon)
    legSlot := legOuter.map (fun l => (slotOfCls durClass[l]!).getD 0)
    nSlots := legSlots.size, emitPre := emitPrefix c T legs, entry := entryTable c T legs, legDur
    trans := transUnder T okBase legs.size trans
    first := legOuter.map (legPrior c legs true jp.firstLeg)
    last := legOuter.map fun l => if isWaitLeg c l then negInf else legPrior c legs false jp.lastLeg l
    firstCtx := firstCtxOf T baseOf firstCtx, stationLeg := station, reachStarts := starts, reachMask := reachMask T station starts
    expectedMin, alightName, pairPathM, pairCalls
    boardAt := boardAt c T g? fixes all keptIdx
    durBaseF := durBase (Assemble.durPriorBase c) maxJ legSlots reps
    openEnd := c.openEnd
    durOpenF := if c.openEnd then durBase (Assemble.durPriorOpen c) maxJ legSlots reps else FloatArray.empty
    pairOk := pairOk c legList, mayEnd := legOuter.map fun l => !isWaitLeg c l, baseOk := okBase }

end Verified.Hsmm.JourneyBuild
