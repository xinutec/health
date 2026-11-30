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
def journeyKmPerM : Float := 0.001
def journeyMinPerHour : Float := 60

/-- The journey's tables over the day: `legs` the leg states, `trans` and
    `firstCtx` their transitions (`buildTransitions`), `legDur` their durations
    by slot, `g?` and `rels?` the rail graph and its stop relations. -/
def buildTables (c : Verified.Hsmm.Assemble.ModelContext) (T maxJ jI : Nat)
    (legs legSlots durClass reps : Array Nat) (slotOfCls : Nat → Option Nat)
    (legDur trans firstCtx : FloatArray)
    (g? : Option Verified.Hsmm.StationChain.ChainGraph)
    (rels? : Option (Array Verified.Hsmm.ServedStations.RailStopRelation)) :
    Verified.Hsmm.Journey.Tables := Id.run do
  let L := legs.size
  let emitPre : FloatArray := Id.run do
    let mut out := Verified.FloatConst.floats (L * (T + 1)) journeyZero
    -- A minute a leg cannot emit is −∞ per cell in the outer trellis; in a
    -- prefix sum it would poison every later minute, so it is floored
    -- here: still far beyond any leg that spans it.
    for (l, li) in legs.zipIdx do
      let mut acc := journeyZero
      for t in [0:T] do
        let v := Verified.Hsmm.Assemble.emitAt c t l
        acc := acc + (if v < journeyEmitFloor then journeyEmitFloor else v)
        out := out.set! (li * (T + 1) + t + 1) acc
    return out
  let entryF : FloatArray := Id.run do
    let mut out := Verified.FloatConst.floats (L * T) journeyZero
    for (l, li) in legs.zipIdx do
      for t in [0:T] do
        out := out.set! (li * T + t) (Verified.Hsmm.Assemble.entryAt c t l)
    return out
  -- The first leg's prior is spread over the lines of its mode (which line),
  -- as the fitted transition weight is; the last leg's is the leg's own.
  let prior := fun (spread : Bool) (xs : List (Verified.Hsmm.Emissions.Mode × Float)) (l : Nat) =>
    let st := c.states[l]!
    match xs.find? (·.1 == st.mode) with
    | some (_, lp) =>
      if !spread then lp else
      let n := (legs.foldl (fun (acc : List (Option String)) l2 =>
        let s2 := c.states[l2]!
        if s2.mode == st.mode && !acc.contains s2.lineName then s2.lineName :: acc else acc) []).length
      lp - Float.log (Verified.FloatConst.natToFloat (max n 1))
    | none => Verified.FloatConst.negInf
  let jp := c.segEm.p.journey.get!
  -- S2: a named line's leg per board station within reach of the fixes,
  -- sharing its base's tables and priced by the along-line path to the
  -- station the fixes end at.
  let fixAt := fun (t : Nat) => match c.obs[t]? with
    | none => none
    | some o => match o.gps with
      | some gp => some (gp.lat, gp.lon)
      | none => match o.prevGpsFix with
        | some f => if o.ts - f.ts ≤ journeyFixStaleS then some (f.lat, f.lon) else none
        | none => none
  -- The last raw fix of the minute, not its median: where he was when the
  -- next minute began. A minute straddling an arrival puts its median between
  -- the two stations and its first fix at the one before.
  let fixBefore := fun (t : Nat) => match c.obs[t]? with
    | none => none
    | some o => match o.lastFix with
      | some f => some (f.lat, f.lon)
      | none => match o.gps with
        | some gp => some (gp.lat, gp.lon)
        | none => none
  -- The same, or the next fix within the stale window for a dark minute.
  let fixAfter := fun (t : Nat) => match fixBefore t with
    | some f => some f
    | none => match c.obs[t]? with
      | none => none
      | some o => match o.nextGpsFix with
        | some f => if f.ts - o.ts ≤ journeyFixStaleS then some (f.lat, f.lon) else none
        | none => none
  let nearFix := fun (f : Option (Float × Float)) (n : Verified.Hsmm.StationChain.ChainNode) =>
    match f with
    | some (la, lo) => Verified.Hsmm.FloatScore.haversineMeters la lo n.lat n.lon ≤ journeyReachM
    | none => false
  let fixes : Array (Option (Float × Float)) := (Array.range T).map fixAt
  -- Each line's served stations, once: matching a line to its relations
  -- parses every relation's name, and the legs' tables ask per station.
  let servedSets : Std.HashMap String (Option (Std.HashSet String)) := match rels? with
    | none => {}
    | some rels => c.states.foldl (fun m st => match st.lineName with
      | some line => if m.contains line then m
        else m.insert line (Verified.Hsmm.ServedStations.servedStationSet rels line)
      | none => m) {}
  let servedSet : String → Option (Std.HashSet String) := fun line => match rels? with
    | none => none
    | some rels => match servedSets.get? line with
      | some s => s
      | none => Verified.Hsmm.ServedStations.servedStationSet rels line
  -- A station is a line's only where the relations have the line calling
  -- there; without relations, where the line's track passes it.
  let servedOn := fun (line : String) (n : Verified.Hsmm.StationChain.ChainNode) =>
    match rels?, n.stationName with
    | some _, some name =>
      match servedSet line with
      | some served => Verified.Hsmm.ServedStations.stationNameServed served name
      | none => true
    | _, _ => true
  let legListAll : Array (Nat × Nat × Option Verified.Hsmm.StationChain.ChainNode) := Id.run do
    let mut out := legs.zipIdx.map fun (l, li) => (l, li, none)
    match g? with
    | none => return out
    | some g =>
      -- Within reach of some fix of the day, once per node: the cheap test
      -- first, the track geometry only for the stations it keeps.
      let nearAny : Array Bool := g.nodes.map fun n =>
        n.stationName.isSome && fixes.any (fun f => nearFix f n)
      for (l, li) in legs.zipIdx do
        let st := c.states[l]!
        match st.mode, st.lineName with
        | .train, some line =>
          if Verified.Hsmm.Emissions.isPlaceholderLine line then continue
          for (n, ni) in g.nodes.zipIdx do
            if !nearAny[ni]! then continue
            if !Verified.Hsmm.StationChain.stationOnLine g line n then continue
            if !servedOn line n then continue
            out := out.push (l, li, some n)
        | .stationary, some _ =>
          -- The wait: a leg per station within reach of the fixes.
          for (n, ni) in g.nodes.zipIdx do
            if nearAny[ni]! then out := out.push (l, li, some n)
        | _, _ => pure ()
      return out
  -- A wait continues only into a ride boarding at its node (`pairOk`) and
  -- never ends a journey, so a wait where no ride leg boards lies on no
  -- path: it is not built. It still counts in `boardAt`'s best station.
  let boards : Std.HashSet String := legListAll.foldl (fun acc (l, _, st?) =>
    match (c.states[l]!).mode, st? with
    | .train, some n => acc.insert n.id
    | _, _ => acc) {}
  let keptIdx : Array Nat := (Array.range legListAll.size).filter fun i =>
    match legListAll[i]! with
    | (l, _, some n) => (c.states[l]!).lineName != some Verified.Hsmm.Assemble.WAIT_MARK || boards.contains n.id
    | _ => true
  let legList := keptIdx.map (legListAll[·]!)
  let L := legList.size
  let legOuter := legList.map (·.1)
  let baseOf := legList.map (·.2.1)
  -- A ride begins where the fixes leave its board station. A minute with
  -- its own fix at the station starts one only when the next minute is
  -- away; a carried fix (a dark platform) may start one.
  let reachStarts : Array (Array Nat) := legList.map fun (l, _, st?) =>
    match st? with
    | none => #[]
    | some n =>
      let near := fun (t : Nat) => nearFix fixes[t]! n
      let seen := fun (t : Nat) => match c.obs[t]? with | some o => o.gps.isSome | none => false
      -- Seen at the station as the minute ends (its own last fix): a slow
      -- pull-away leaves the first moving minute's median within reach,
      -- and the dark minute after the tunnel says nothing.
      let stillHere := fun (t : Nat) => t < T && seen t
        && nearFix (match fixBefore t with | some f => some f | none => fixes[t]!) n
      if (c.states[l]!).mode == .train then
        (Array.range T).filter fun t => near t && (!seen t || !stillHere t || !stillHere (t + 1))
      else (Array.range T).filter near
  -- The board station against the fix of the minute before the leg — where
  -- he stood when the ride began (the leg's own first minute already moves):
  -- the chain's anchor form, relative to the best station at that minute.
  let boardAt : FloatArray := Id.run do
    let LA := legListAll.size
    let mut raw := Verified.FloatConst.floats (LA * T) journeyZero
    let mut has := Array.replicate (LA * T) false
    -- A station is a complex of nodes (one per line's platforms); the leg's
    -- distance is its name's nearest node, so two lines boarded at the same
    -- station tie here and their pairs decide.
    let stationNodes : Std.HashMap String (Array Verified.Hsmm.StationChain.ChainNode) :=
      match g? with
      | none => {}
      | some g => g.nodes.foldl (fun m n => match n.stationName with
          | some name => m.insert name ((m.getD name #[]).push n)
          | none => m) {}
    for (entry, li) in legListAll.zipIdx do
      let (_, _, st?) := entry
      let some n := st? | continue
      let nodes := match n.stationName with
        | some name => stationNodes.getD name #[n]
        | none => #[n]
      for t in [0:T] do
        let f := if t == 0 then fixes[t]! else match fixBefore (t - 1) with
          | some f => some f | none => fixes[t]!
        match f with
        | none => pure ()
        | some (la, lo) =>
          let dM := nodes.foldl (fun acc x =>
            min acc (Verified.Hsmm.FloatScore.haversineMeters la lo x.lat x.lon))
            (Verified.Hsmm.FloatScore.haversineMeters la lo n.lat n.lon)
          let z := dM / Verified.Hsmm.StationChain.STATION_SIGMA_M
          raw := raw.set! (li * T + t) (max Verified.Hsmm.StationChain.ANCHOR_CLAMP (-(Verified.Hsmm.Journey.HALF * z * z)))
          has := has.set! (li * T + t) true
    let mut out := Verified.FloatConst.floats (L * T) journeyZero
    for t in [0:T] do
      let mut mx := Verified.FloatConst.negInf
      for ai in [0:LA] do
        if has[ai * T + t]! then mx := max mx (raw.get! (ai * T + t))
      if mx == Verified.FloatConst.negInf then continue
      for (ai, li) in keptIdx.zipIdx do
        if has[ai * T + t]! then out := out.set! (li * T + t) (raw.get! (ai * T + t) - mx)
    return out
  let reachMask : Array Bool := Id.run do
    let mut out := Array.replicate (L * T) true
    for (starts, li) in reachStarts.zipIdx do
      if starts.isEmpty then continue
      for t in [0:T] do out := out.set! (li * T + t) false
      for t in starts do out := out.set! (li * T + t) true
    return out
  let (expectedMin, alightName, pairPathM, pairCalls) :
      FloatArray × Array (Option String) × FloatArray × FloatArray := Id.run do
    let mut out := Verified.FloatConst.floats (L * T) Verified.FloatConst.negInf
    -- The station each paired leg alights at, per end minute (`stopAlight`).
    let mut names : Array (Option String) := Array.replicate (L * T) none
    let mut pathOut := Verified.FloatConst.floats (L * T) Verified.FloatConst.negInf
    let mut callsOut := Verified.FloatConst.floats (L * T) Verified.FloatConst.negInf
    match g? with
    | none => return (out, names, pathOut, callsOut)
    | some g =>
      -- The stations within reach of each minute's next fix, once for every
      -- line (each line then keeps those on its track).
      let nearE : Array (Option (Array (Verified.Hsmm.StationChain.ChainNode × Float))) :=
        (Array.range T).map fun e => (fixAfter e).map fun (la, lo) =>
          Verified.Hsmm.StationChain.stationsNear g la lo journeyReachM
      let mut alightCache : Std.HashMap String (Array (Option Verified.Hsmm.StationChain.ChainNode)) := {}
      -- The calls between a pair, once per (line, board, alight).
      let mut stopsCache : Std.HashMap (String × String × String) (Option Nat) := {}
      let mut footCache : Std.HashMap String (Std.HashSet String) := {}
      for (entry, li) in legList.zipIdx do
        let (l, _, st?) := entry
        let some σ := st? | continue
        let line := (c.states[l]!).lineName.getD ""
        -- Per line, the station the fixes put each minute's end at, once.
        let alights := match alightCache.get? line with
          | some a => a
          | none =>
            -- The track test once per station that comes within reach.
            let onLine : Std.HashMap String Bool := nearE.foldl (fun m ns? =>
              (ns?.getD #[]).foldl (fun m (n, _) => if m.contains n.id then m
                else m.insert n.id (Verified.Hsmm.StationChain.stationOnLine g line n && servedOn line n)) m) {}
            nearE.map fun ns? => match ns? with
            | none => none
            | some ns =>
              let near := ns.filter fun (n, _) => onLine.getD n.id false
              (near.foldl (fun (bestN : Option (Verified.Hsmm.StationChain.ChainNode × Float)) (n, d) =>
                match bestN with
                | none => some (n, d)
                | some (_, bd) => if d < bd then some (n, d) else bestN) none).map (·.1)
        alightCache := alightCache.insert line alights
        let footOf := fun (cache : Std.HashMap String (Std.HashSet String)) (n : Verified.Hsmm.StationChain.ChainNode) =>
          match cache.get? n.id with
          | some f => (f, cache)
          | none =>
            let f := Verified.Hsmm.StationChain.stationFootprintNodes g n
            (f, cache.insert n.id f)
        let (start, fc) := footOf footCache σ
        footCache := fc
        let dist := Verified.Hsmm.StationChain.ssspMap
          (Verified.Hsmm.StationChain.lineSssp g line (start.toArray.map (fun id => (id, journeyZero))))
        -- The path along the line from the board's footprint to a station's.
        let pathTo := fun (fc : Std.HashMap String (Std.HashSet String)) (n : Verified.Hsmm.StationChain.ChainNode) =>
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
          let mut found : Option (Verified.Hsmm.StationChain.ChainNode × Option Float) := none
          while m < T && m ≤ e + journeyFixStaleMin do
            match fixAfter m, alights[m]! with
            | some (la, lo), some a =>
              -- The same station is no ride: a station is several nodes,
              -- and a node of the board station within reach would price a
              -- ride to itself.
              if Verified.Hsmm.FloatScore.haversineMeters la lo σ.lat σ.lon > journeyReachM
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
            -- The chain's ride-time form: with the calls between the pair
            -- known, running time plus a stop each; else the all-stations
            -- average.
            let calls ← match rels?, σ.stationName, a.stationName with
              | some rels, some sa, some sb =>
                match stopsCache.get? (line, sa, sb) with
                | some k => pure k
                | none =>
                  let k := Verified.Hsmm.ServedStations.intermediateStops rels line sa sb
                  stopsCache := stopsCache.insert (line, sa, sb) k
                  pure k
              | _, _, _ => pure none
            let expected := match calls with
              | some k => (pathM * journeyKmPerM / Verified.Hsmm.StationChain.RIDE_RUN_KMH) * journeyMinPerHour
                  + Verified.Hsmm.StationChain.RIDE_STOP_MIN * Verified.FloatConst.natToFloat k
                  + Verified.Hsmm.StationChain.RIDE_FIXED_MIN
              | none => (pathM * journeyKmPerM / Verified.Hsmm.StationChain.TUBE_SPEED_KMH) * journeyMinPerHour
                  + Verified.Hsmm.StationChain.STOP_OVERHEAD_MIN
            out := out.set! (li * T + e) expected
            pathOut := pathOut.set! (li * T + e) pathM
            callsOut := callsOut.set! (li * T + e) (match calls with
              | some k => Verified.FloatConst.natToFloat k
              | none => Verified.FloatConst.negInf)
          | none => pure ()
      return (out, names, pathOut, callsOut)
  let firstCtxL : FloatArray := Id.run do
    let mut out := Verified.FloatConst.floats (L * T) journeyZero
    for (bi, li) in baseOf.zipIdx do
      for t in [0:T] do
        out := out.set! (li * T + t) (firstCtx.get! (bi * T + t))
    return out
  let durBaseF : FloatArray := Id.run do
    let mut out := Verified.FloatConst.floats (legSlots.size * maxJ) journeyZero
    for (cls, slot) in legSlots.zipIdx do
      for d0 in [0:maxJ] do
        out := out.set! (slot * maxJ + d0) (Verified.Hsmm.Assemble.durPriorBase c reps[cls]! (d0 + 1))
    return out
  -- The pair rule beside the base matrix: a wait at σ is followed by a ride
  -- boarding at σ and by nothing else (a pause inside a walk is the walk's);
  -- other legs pair freely. The wait never ends a journey (`last` below).
  let isWaitLeg := fun (l : Nat) => (c.states[l]!).lineName == some Verified.Hsmm.Assemble.WAIT_MARK
  let pairOk : Array Bool := Id.run do
    let mut out := Array.replicate (L * L) true
    for (ea, ai) in legList.zipIdx do
      let (la, _, sa) := ea
      if !isWaitLeg la then continue
      for (eb, bi) in legList.zipIdx do
        let (lb, _, sb) := eb
        let ok := match (c.states[lb]!).mode, sa, sb with
          | .train, some x, some y => x.id == y.id
          | _, _, _ => false
        if !ok then out := out.set! (ai * L + bi) false
    return out
  let legName : Array String := legList.map fun (l, _, st?) =>
    let base := Verified.Hsmm.StateSpace.stateKey c.states[l]!
    match st? with
    | some n => base ++ "@" ++ (n.stationName.getD n.id)
    | none => base
  -- The train legs' calling evidence (`StationStops`), with the record's `stops`.
  let (stopPre, stopAlight, stopAlightPre, stopActive, stopActiveFirst, stopAlightKey) :
      FloatArray × Array (Option Nat) × Array FloatArray × FloatArray × Array Nat
        × Array (String × String) :=
    match jp.stops, g? with
    | some sp, some g => Id.run do
      let ps := Verified.Hsmm.StationStops.passes g c.obs
      let calls := fun (line : String) (st : String) => match servedSet line with
        | some served => Verified.Hsmm.ServedStations.stationNameServed served st
        | none => false
      let lineOf := fun (l : Nat) =>
        let st := c.states[l]!
        if st.mode != .train then none else
        st.lineName.filter fun n => !Verified.Hsmm.Emissions.isPlaceholderLine n
      let mut pre := Verified.FloatConst.floats (L * (T + 1)) journeyZero
      let mut active := Verified.FloatConst.floats (L * T) journeyZero
      let mut activeFirst : Array Nat := Array.replicate (L * T) T
      let mut alightIdx : Array (Option Nat) := Array.replicate (L * T) none
      let mut alightPre : Array FloatArray := #[]
      let mut alightKey : Std.HashMap (String × String) Nat := {}
      let mut alightKeys : Array (String × String) := #[]
      for (entry, li) in legList.zipIdx do
        let (l, _, st?) := entry
        let some line := lineOf l | continue
        let row := Verified.Hsmm.StationStops.prefixSum
          (Verified.Hsmm.StationStops.lineEvidence sp ps T (calls line) (st?.bind (·.stationName)))
        for t in [0:T + 1] do pre := pre.set! (li * (T + 1) + t) (row.get! t)
        let (act, actFirst) := Verified.Hsmm.StationStops.activeEvidence sp ps T (calls line)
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
              alightPre := alightPre.push (Verified.Hsmm.StationStops.prefixSum
                (Verified.Hsmm.StationStops.lineEvidence sp ps T (fun x => x == a && calls line x)))
              alightKey := alightKey.insert (line, a) k
              alightKeys := alightKeys.push (line, a)
              pure k
          alightIdx := alightIdx.set! (li * T + e) (some k)
      return (pre, alightIdx, alightPre, active, activeFirst, alightKeys)
    | _, _ => (FloatArray.empty, #[], #[], FloatArray.empty, #[], #[])
  let r : Verified.Hsmm.Journey.Tables :=
    { T, maxJ, journey := jI, legs := legOuter, legName, baseOf, nBase := legs.size
      stopPre, stopAlight, stopAlightPre, stopActive, stopActiveFirst, stopAlightKey
      legStation := legList.map fun (_, _, st?) => st?.bind (·.stationName)
      legNode := legList.map fun (_, _, st?) => st?.map fun n => (n.lat, n.lon)
      legSlot := legOuter.map (fun l => (slotOfCls durClass[l]!).getD 0)
      nSlots := legSlots.size, emitPre, entry := entryF, legDur, trans
      first := legOuter.map (prior true jp.firstLeg)
      last := legOuter.map fun l => if isWaitLeg l then Verified.FloatConst.negInf else prior false jp.lastLeg l
      firstCtx := firstCtxL, reachStarts, reachMask, expectedMin, alightName, pairPathM, pairCalls, boardAt, durBaseF, pairOk }
  return r

end Verified.Hsmm.JourneyBuild
