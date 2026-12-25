import Verified.Hsmm.Assemble
import Verified.Hsmm.StationChain
import Verified.Hsmm.ServedStations
import Verified.Geo.GpsQuality

/-!
# The stations of a journey

What the journey's legs ask of the map: which stations he came near and how far
he was from each at a minute, which of them a line calls at, and which lines
run on one track. A station is a place, every node that bears its name there:
each line through it has a node on its own track, and a distance or a path read
off one line's node is that line's, not the station's.
-/

namespace Verified.Hsmm.JourneyStations

open Verified.Hsmm
open Verified.Hsmm.StationChain (ChainNode ChainGraph)
open Verified.Hsmm.ServedStations (RailStopRelation)
open Verified.FloatConst (floats)

/-- How near a fix must be to a station for a leg to board or alight there. -/
def journeyReachM : Float := 400
/-- How far (m) a step carries him as the crow flies: the mean and the spread
    over the recorded walks, and what 95 of 100 stay under. -/
def STEP_NET_M : Float := 0.6
def STEP_NET_SD_M : Float := 0.13
def STEP_REACH_M : Float := 0.82
/-- Steps a minute at or above which a minute is walked, not pottered through. -/
def WALKED_SPM : Float := 60
/-- How many minutes the phone may go on showing the station he left. -/
def journeyFixStaleMin : Nat := 6
/-- The most a station far from the fixes costs a leg (nats), and what a named
    line's ride costs that begins or ends at none: with every station on the
    graph, a ride from nowhere is a wrong reading more often than a lost fix. -/
def journeyAnchorClamp : Float := -6
/-- A degree of latitude is at least this long (m): a cheap lower bound on a
    distance, asked before the haversine. -/
def LAT_DEG_MIN_M : Float := 111000

/-- A position, `(lat, lon)`. -/
abbrev Coord := Float × Float

/-! ## Where he was at a minute -/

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

/-- Per minute, the steps before it in the minutes he walks. Pottering goes
    nowhere. -/
def stepsBefore (c : Assemble.ModelContext) (T : Nat) : FloatArray := Id.run do
  let mut out := floats (T + 1) 0
  let mut sum : Float := 0
  for t in [0:T] do
    let n := ((c.obs[t]?).bind (·.cadence)).getD 0
    if n ≥ WALKED_SPM then sum := sum + n
    out := out.set! (t + 1) sum
  return out

/-- A position, and the steps from it or to it. -/
abbrev Reach := Coord × Float

/-- A fix's minute in the day. -/
def minuteOf (c : Assemble.ModelContext) (f : Observation.Fix) : Nat :=
  ((f.ts - ((c.obs[0]?).map (·.ts)).getD 0) / Observation.SECONDS_PER_MINUTE).toNat

/-- Where he is in a minute: its fix, else the last one and the steps since. -/
def hereAt (c : Assemble.ModelContext) (steps : FloatArray) (t : Nat) : Option Reach := do
  let o ← c.obs[t]?
  if let some g := o.gps then return ((g.lat, g.lon), 0)
  let f ← o.prevGpsFix
  return ((f.lat, f.lon), steps.get! (t + 1) - steps.get! (minuteOf c f + 1))

/-- Where he is by the end of a minute: its last raw fix, else the next one and
    the steps still to it. -/
def nextAt (c : Assemble.ModelContext) (steps : FloatArray) (t : Nat) : Option Reach :=
  match fixBefore c t with
  | some f => some (f, 0)
  | none => do
    let f ← (← c.obs[t]?).nextGpsFix
    return ((f.lat, f.lon), steps.get! (minuteOf c f) - steps.get! t)

/-! ## The stations he came near -/

/-- A station within reach of the day's fixes: its name, and every node that
    bears it there (`StationChain.stationPlaces`). -/
structure Station where
  name : String
  places : Array ChainNode
  deriving Inhabited

/-- Within reach of a station `dM` from a fix and so many steps. -/
@[inline] def reaches (dM steps : Float) : Bool := dM ≤ journeyReachM + STEP_REACH_M * steps

/-- How ill a station `dM` from a fix suits so many steps between them: the
    squared deviation from the way they carry him, a station's own size in the
    spread (`StationChain.STATION_SIGMA_M`). -/
def misfit (dM steps : Float) : Float :=
  let off := dM - STEP_NET_M * steps
  let sd := STEP_NET_SD_M * steps
  off * off / (StationChain.STATION_SIGMA_M * StationChain.STATION_SIGMA_M + sd * sd)

/-- The stations within reach of some fix, a name once per town. -/
def stationsSeen (g : ChainGraph) (fixes : Array Reach) : Array Station := Id.run do
  let near := fun (n : ChainNode) => fixes.any fun ((la, lo), steps) =>
    reaches (Float.abs (la - n.lat) * LAT_DEG_MIN_M) steps
      && reaches (FloatScore.haversineMeters la lo n.lat n.lon) steps
  let mut out : Array Station := #[]
  for n in g.nodes do
    let some name := n.stationName | continue
    if out.any fun s => s.name == name && s.places.any (·.id == n.id) then continue
    if near n then out := out.push { name, places := StationChain.stationPlaces g n }
  return out

/-- Metres from station `s` at minute `t`, `[s * T + t]`, `∞` without a position. -/
structure Seen where
  T : Nat
  stations : Array Station
  /-- The minute's position (`hereAt`), and the steps since. -/
  here : FloatArray
  hereSteps : FloatArray
  /-- Its last raw fix (`fixBefore`). -/
  last : FloatArray
  /-- Its last raw fix, or the next one (`nextAt`), and the steps still to it. -/
  next : FloatArray
  nextSteps : FloatArray
  /-- How the fixes about the start of minute `t` suit a train at the station
      then (`edgeTable`). -/
  edge : FloatArray := FloatArray.empty

/-- Per minute, its reported fixes that show a new position: underground the
    phone goes on repeating the last one. -/
def freshFixes (obs : Array Observation.ObsRow) (T : Nat) : Array (List Observation.ReportedFix) := Id.run do
  let mut out := Array.replicate T []
  let mut held : Option Observation.ReportedFix := none
  for t in [0:T] do
    for f in ((obs[t]?).map (·.reported)).getD [] do
      if !(held.any fun h => FloatScore.haversineMeters h.lat h.lon f.lat f.lon ≤ Geo.GpsQuality.FROZEN_RADIUS_M) then
        held := some f
        out := out.modify t (f :: ·)
  return out

/-- Per station and minute, `[s * T + t]`: what a ride pays to begin or end at the
    station as minute `t` begins. Of the new fixes either side one lies there,
    within `edgeM` and its own accuracy; it pays by how much less likely that
    makes them than a train anywhere within reach, at most what one at no station
    pays. A match earns nothing, since a train that runs through is there too. 0
    where a side has no new fix. -/
def edgeTable (c : Assemble.ModelContext) (T : Nat) (stations : Array Station) : FloatArray := Id.run do
  let mut out := floats (stations.size * T) 0
  let some width := c.segEm.p.journey.bind (·.edgeM) | return out
  let fresh := freshFixes c.obs T
  let suits := fun (s : Station) (best : Float) (f : Observation.ReportedFix) =>
    let acc := f.accuracyM.getD Assemble.ACCURACY_DEFAULT_M
    let v := width * width + acc * acc
    s.places.foldl (fun best n =>
      if Float.abs (f.lat - n.lat) * LAT_DEG_MIN_M > journeyReachM then best else
      let d := FloatScore.haversineMeters f.lat f.lon n.lat n.lon
      if d > journeyReachM then best else
      max best (journeyReachM * journeyReachM / (v + v) * Float.exp (-0.5 * d * d / v))) best
  for t in [1:T] do
    let a := fresh[t - 1]!
    let b := fresh[t]!
    if a.isEmpty || b.isEmpty then continue
    for (s, si) in stations.zipIdx do
      let there := b.foldl (suits s) (a.foldl (suits s) 0)
      if there < 1 then out := out.set! (si * T + t) (max journeyAnchorClamp (Float.log there))
  return out

/-- A ride's edge at station `s` as minute `t` begins; 0 past the day. -/
@[inline] def Seen.edgeAt (s : Seen) (si t : Nat) : Float :=
  if t < s.T && si * s.T + t < s.edge.size then s.edge.get! (si * s.T + t) else 0

def seenOf (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) : Seen := Id.run do
  let some g := g? | return ⟨T, #[], .empty, .empty, .empty, .empty, .empty, .empty⟩
  let steps := stepsBefore c T
  let atT := (Array.range T).map (hereAt c steps)
  let lastT := (Array.range T).map fun t => (fixBefore c t).map (·, (0 : Float))
  let nextT := (Array.range T).map (nextAt c steps)
  -- The widest reach from each position: a run of dark minutes shares its fix.
  let mut fixes : Array Reach := #[]
  for xs in [atT, lastT, nextT] do
    for f? in xs do
      if let some (f, n) := f? then
        match fixes.back? with
        | some (b, most) => if b == f then fixes := fixes.set! (fixes.size - 1) (f, max most n) else fixes := fixes.push (f, n)
        | none => fixes := fixes.push (f, n)
  let stations := stationsSeen g fixes
  let table := fun (xs : Array (Option Reach)) => Id.run do
    let mut out := floats (stations.size * T) Verified.FloatConst.posInf
    for (s, si) in stations.zipIdx do
      for (f?, t) in xs.zipIdx do
        if let some ((la, lo), _) := f? then out := out.set! (si * T + t) (StationChain.placesDistM s.places la lo)
    return out
  let between := fun (xs : Array (Option Reach)) =>
    xs.foldl (fun (out : FloatArray) f? => out.push ((f?.map (·.2)).getD 0)) FloatArray.empty
  return { T, stations, here := table atT, hereSteps := between atT, last := table lastT
           next := table nextT, nextSteps := between nextT, edge := edgeTable c T stations }

/-- Whether he may be at the station in minute `t`, by where he was last. -/
@[inline] def Seen.nearHere (s : Seen) (si t : Nat) : Bool :=
  reaches (s.here.get! (si * s.T + t)) (s.hereSteps.get! t)

/-- Whether his last raw fix in minute `t` is at the station. -/
@[inline] def Seen.nearLast (s : Seen) (si t : Nat) : Bool :=
  reaches (s.last.get! (si * s.T + t)) 0

/-- Whether he may be at the station by the end of minute `t`, by where he is next. -/
@[inline] def Seen.nearNext (s : Seen) (si t : Nat) : Bool :=
  reaches (s.next.get! (si * s.T + t)) (s.nextSteps.get! t)

/-! ## Which of them a line calls at -/

/-- Each line's relations and the stations they serve, once: matching a line to
    its relations parses every relation's name, and the legs' tables ask per
    station and pair. -/
structure Served where
  lines : Std.HashMap String (Array RailStopRelation × Option (Std.HashSet String))

def Served.of (c : Assemble.ModelContext) (rels? : Option (Array RailStopRelation)) : Served :=
  { lines := match rels? with
      | none => {}
      | some rels => (Assemble.namedLines c).foldl (fun m line =>
          if m.contains line then m else
          let own := ServedStations.railRelationsForLine rels line
          m.insert line (own, ServedStations.servedOf own)) {} }

/-- A line's served stations; `none` without relations or for a line they do
    not name. -/
def Served.stations (s : Served) (line : String) : Option (Std.HashSet String) :=
  (s.lines.get? line).bind (·.2)

/-- How many stations a line calls at between two (`ServedStations.callsBetween`). -/
def Served.callsBetween (s : Served) (line a b : String) : Option Nat :=
  (s.lines.get? line).bind fun x => (ServedStations.callsBetween x.1 a b).map (·.size)

/-- The stop of a line a station's name stands for, and whether the name is its
    own; without relations every name stands for itself. `none`: the line does
    not call there. -/
def Served.stopOf (s : Served) (line name : String) : Option (String × Bool) :=
  match s.stations line with
  | some served => ServedStations.servedStop served name
  | none => some (name, true)

/-- The stations of a line among those he came near, each with its node on the
    line's own track: the line's track passes them and its relations call
    there. Two names for one stop of the line (Liverpool Street and London
    Liverpool Street) are one station of it, under the stop's own name. -/
def stationsOn (g : ChainGraph) (sv : Served) (stations : Array Station) (line : String) :
    Array (Nat × ChainNode) := Id.run do
  let mut out : Array ((Nat × ChainNode) × String × Bool) := #[]
  for (s, si) in stations.zipIdx do
    let some (stop, own) := sv.stopOf line s.name | continue
    let on := s.places.filter (StationChain.stationOnLine g line ·)
    let some n := (on.find? (StationChain.nodeOnLine g line ·)).orElse fun _ => on[0]? | continue
    match out.findIdx? fun ((sj, _), stop2, _) => stop2 == stop
        && StationChain.placesDistM stations[sj]!.places n.lat n.lon ≤ StationChain.SAME_STATION_M with
    | some i => if own && !out[i]!.2.2 then out := out.set! i ((si, n), stop, own)
    | none => out := out.push ((si, n), stop, own)
  return out.map (·.1)

/-! ## Lines on one track -/

/-- The stretches of track two lines share: a stretch's number for each node of
    the edges that carry both. -/
def sharedTrack (g : ChainGraph) (a b : String) : Std.HashMap String Nat := Id.run do
  let edges := g.model.edges.filter fun e => e.lineMemberships.contains a && e.lineMemberships.contains b
  let mut next : Std.HashMap String (List String) := {}
  for e in edges do
    next := next.alter e.startNode fun o => some (e.endNode :: o.getD [])
    next := next.alter e.endNode fun o => some (e.startNode :: o.getD [])
  let mut out : Std.HashMap String Nat := {}
  let mut n := 0
  for e in edges do
    if out.contains e.startNode then continue
    let mut todo := [e.startNode]
    out := out.insert e.startNode n
    while true do
      let x :: rest := todo | break
      todo := rest
      for y in next.getD x [] do
        if !out.contains y then
          out := out.insert y n
          todo := y :: todo
    n := n + 1
  return out

/-- Whether one stretch of `track` (`sharedTrack`) reaches both stations, given
    by their footprints' nodes. -/
def joins (track : Std.HashMap String Nat) (a b : Std.HashSet String) : Bool :=
  let at_ := fun (f : Std.HashSet String) => f.toList.filterMap (track.get? ·)
  let ends := at_ b
  !track.isEmpty && (at_ a).any ends.contains

/-! ## Guards -/

-- A fix, three dark minutes of which he walks two, a fix.
private def there : Observation.Fix := ⟨1000, 51.517, 0⟩
private def arrived : Observation.Fix := ⟨1240, 51.52, 0⟩
private def row (m : Int) (gps : Option Observation.GpsAgg) (steps : Float) (prev next : Observation.Fix) :
    Observation.ObsRow :=
  { (default : Observation.ObsRow) with ts := 1000 + m * 60, gps, cadence := some steps, prevGpsFix := some prev, nextGpsFix := some next }
private def walked : Assemble.ModelContext :=
  Assemble.buildContext #[row 0 (some ⟨51.517, 0, 0, none⟩) 0 there there, row 1 none 100 there arrived,
      row 2 none 100 there arrived, row 3 none 10 there arrived, row 4 (some ⟨51.52, 0, 0, none⟩) 0 arrived arrived]
    (RouteModel.buildRouteGraphModel #[]) [] {} {} none { sigmaW := 8, rho := 0.8, byMode := [] }
private def sums := stepsBefore walked 5
#guard sums.toList == [0, 0, 100, 200, 200, 200]
#guard hereAt walked sums 0 == some ((51.517, 0), 0) && hereAt walked sums 3 == some ((51.517, 0), 200)
#guard nextAt walked sums 1 == some ((51.52, 0), 200) && nextAt walked sums 3 == some ((51.52, 0), 0)
-- Half a kilometre is out of reach of a fix, and within it after 200 steps.
#guard !reaches 500 0 && reaches 500 200 && !reaches 600 200
-- After 1,200 steps the station 700 m off suits better than the one at 100 m
-- and the one at 1,100 m; without a step the nearest does.
#guard misfit 700 1200 < misfit 100 1200 && misfit 700 1200 < misfit 1100 1200
#guard misfit 100 0 < misfit 700 0

-- A train stands at its station as a minute begins: a new fix there on either
-- side suits it, a coarse one 100 m off too, sharp ones 300 m off do not, and of a
-- side that only repeats the last position nothing is asked.
private def shown (acc : Float) (lats : List Float) : Observation.ObsRow :=
  { (default : Observation.ObsRow) with reported := lats.map fun la => ⟨0, la, 0, some acc⟩ }
private def edgeOf (before after : List Float) (acc : Float := 5) : Float :=
  let p : SegmentEmission.Params := { sigmaW := 1, rho := 0, byMode := []
                                      journey := some { maxJ := 60, firstLeg := [], lastLeg := [], edgeM := some 15 } }
  let c := { walked with obs := #[shown acc before, shown acc after], segEm := SegmentEmission.prepare p 1 }
  (edgeTable c 2 #[⟨"Alpha", #[⟨"a", 51.50, 0, some "Alpha", ["1"]⟩]⟩]).get! 1
#guard edgeOf [51.49, 51.50] [51.51] == 0 && edgeOf [51.49] [51.501] 40 == 0
#guard edgeOf [51.49] [51.503] == journeyAnchorClamp
#guard edgeOf [51.503] [51.503] == 0

-- Two lines on one track from A to B; from B on each has its own.
private def edge (id a b : String) (lines : List String) (la lb : Float) : RouteModel.RouteEdge :=
  { id, geometry := [⟨la, 0⟩, ⟨lb, 0⟩], lineMemberships := lines, startNode := a, endNode := b }
private def fork : ChainGraph := StationChain.mkChainGraph
  #[edge "1" "a" "m" ["Circle Line", "Metropolitan Line"] 51.50 51.51, edge "2" "m" "b" ["Circle Line", "Metropolitan Line"] 51.51 51.52,
    edge "3" "b" "c" ["Metropolitan Line"] 51.52 51.53, edge "4" "c" "d" ["Circle Line", "Metropolitan Line"] 51.53 51.54]
  #[⟨"a", 51.50, 0, some "Alpha", ["1"]⟩, ⟨"b", 51.52, 0, some "Bravo", ["2", "3"]⟩, ⟨"d", 51.54, 0, some "Delta", ["4"]⟩,
    ⟨"b2", 51.5201, 0, some "Bravo Mainline Station", []⟩]
private def foot (xs : List String) : Std.HashSet String := xs.foldl (·.insert ·) ∅
private def both := sharedTrack fork "Circle Line" "Metropolitan Line"
#guard joins both (foot ["a"]) (foot ["b"])
-- The shared track breaks off between B and C: past it the train is told apart.
#guard !joins both (foot ["a"]) (foot ["d"])
#guard !joins (sharedTrack fork "Circle Line" "Jubilee Line") (foot ["a"]) (foot ["b"])

-- A fix at B is near B and its mainline neighbour; a line that calls at both
-- names is given the stop once, under its own name.
private def seenHere := stationsSeen fork #[((51.52, 0), 0)]
#guard seenHere.map (·.name) == #["Bravo", "Bravo Mainline Station"]
private def stopsAt (names : List String) : Served :=
  let own : Array RailStopRelation :=
    #[⟨some "Metropolitan", none, (names.map fun n => ({ name := some n } : ServedStations.RailStop)).toArray⟩]
  { lines := ({} : Std.HashMap _ _).insert "Metropolitan Line" (own, ServedStations.servedOf own) }
private def five := ["Alpha", "Delta", "Echo", "Foxtrot"]
#guard (stationsOn fork (stopsAt ("Bravo" :: five)) seenHere "Metropolitan Line").map (·.1) == #[0]
#guard (stationsOn fork (stopsAt ("Bravo Mainline" :: five)) seenHere "Metropolitan Line").map (·.1) == #[1]
#guard (stationsOn fork (stopsAt ("Golf" :: five)) seenHere "Metropolitan Line").isEmpty

end Verified.Hsmm.JourneyStations
