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
/-- The spread of `Assemble.STEP_NET_M` over the recorded walks, and what 95 of 100
    stay under. -/
def STEP_NET_SD_M : Float := 0.13
def STEP_REACH_M : Float := 0.82
/-- How far (m) his station lies from the last fix before a ride or a wait, and the
    share of those fixes that lie anywhere within reach of it. By likelihood on 825 ends
    of rides, where the fix's own accuracy adds nothing: a coarse one underground is as
    near. -/
def STATION_SD_M : Float := 35
def STATION_STRAY : Float := 0.07
/-- How fast the lines' trains gain their top speed (`Assemble.TRAIN_TOP_MS`) or lose
    it (m/s²). -/
def TRAIN_GAIN_MS2 : Float := 1.1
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
    if n ≥ Assemble.WALKED_SPM then sum := sum + n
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

/-- How far (m) a station `dM` from a fix lies from where so many steps between
    them carry him. -/
@[inline] def offBy (dM steps : Float) : Float := Float.abs (dM - Assemble.STEP_NET_M * steps)

/-- Of a line's stations within reach of a fix, so far from it each (m) and so many steps,
    the one that suits both best. -/
def nearestOn (stops : Array (Nat × ChainNode)) (dM : Nat → Float) (steps : Float) : Option (Nat × ChainNode) :=
  (stops.foldl (fun (best : Option ((Nat × ChainNode) × Float)) x =>
    let off := offBy (dM x.1) steps
    if !reaches (dM x.1) steps then best else
    match best with
    | some (_, b) => if off < b then some (x, off) else best
    | none => some (x, off)) none).map (·.1)

/-- How a station `dM` from a fix suits so many steps between them (nats, next to
    nothing at best): a station's own size and the steps' in the spread, against a
    stray fix, anywhere within reach. -/
def suits (dM steps : Float) : Float :=
  let off := offBy dM steps
  let sd := STEP_NET_SD_M * steps
  let v := STATION_SD_M * STATION_SD_M + sd * sd
  Float.log (Float.exp (-(off * off / (v + v))) + STATION_STRAY / (1 - STATION_STRAY) * (v + v) / (journeyReachM * journeyReachM))

/-- The map's stations at the nodes `at_` takes, a name once per town. -/
def stationsWhere (g : ChainGraph) (at_ : ChainNode → Bool) : Array Station := Id.run do
  let mut out : Array Station := #[]
  for n in g.nodes do
    let some name := n.stationName | continue
    if out.any fun s => s.name == name && s.places.any (·.id == n.id) then continue
    if at_ n then out := out.push { name, places := StationChain.stationPlaces g n }
  return out

/-- The stations within reach of some fix. -/
def stationsSeen (g : ChainGraph) (fixes : Array Reach) : Array Station :=
  stationsWhere g fun n => fixes.any fun ((la, lo), steps) =>
    reaches (Float.abs (la - n.lat) * LAT_DEG_MIN_M) steps
      && reaches (FloatScore.haversineMeters la lo n.lat n.lon) steps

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
  let nearest := fun (s : Station) (best : Float) (f : Observation.ReportedFix) =>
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
      let there := b.foldl (nearest s) (a.foldl (nearest s) 0)
      if there < 1 then out := out.set! (si * T + t) (max journeyAnchorClamp (Float.log there))
  return out

/-- A ride's edge at station `s` as minute `t` begins; 0 past the day. -/
@[inline] def Seen.edgeAt (s : Seen) (si t : Nat) : Float :=
  if t < s.T && si * s.T + t < s.edge.size then s.edge.get! (si * s.T + t) else 0

/-- Per minute, his position by its end, its last raw fix, and the next one. -/
structure Placed where
  here : Array (Option Reach)
  last : Array (Option Reach)
  next : Array (Option Reach)

def placedOf (c : Assemble.ModelContext) (T : Nat) : Placed :=
  let steps := stepsBefore c T
  { here := (Array.range T).map (hereAt c steps)
    last := (Array.range T).map fun t => (fixBefore c t).map (·, (0 : Float))
    next := (Array.range T).map (nextAt c steps) }

/-- `Seen` with more stations after its own. -/
def Seen.adding (seen : Seen) (c : Assemble.ModelContext) (placed : Placed) (more : Array Station) : Seen := Id.run do
  let T := seen.T
  let table := fun (rows : FloatArray) (xs : Array (Option Reach)) => Id.run do
    let mut out := rows
    for s in more do
      for f? in xs do
        out := out.push (match f? with
          | some ((la, lo), _) => StationChain.placesDistM s.places la lo
          | none => Verified.FloatConst.posInf)
    return out
  return { seen with
    stations := seen.stations ++ more, here := table seen.here placed.here, last := table seen.last placed.last
    next := table seen.next placed.next, edge := (edgeTable c T more).foldl (·.push ·) seen.edge }

def seenOf (c : Assemble.ModelContext) (T : Nat) (g? : Option ChainGraph) (placed : Placed) : Seen := Id.run do
  let some g := g? | return ⟨T, #[], .empty, .empty, .empty, .empty, .empty, .empty⟩
  -- The widest reach from each position: a run of dark minutes shares its fix.
  let mut fixes : Array Reach := #[]
  for xs in [placed.here, placed.last, placed.next] do
    for f? in xs do
      if let some (f, n) := f? then
        match fixes.back? with
        | some (b, most) => if b == f then fixes := fixes.set! (fixes.size - 1) (f, max most n) else fixes := fixes.push (f, n)
        | none => fixes := fixes.push (f, n)
  let between := fun (xs : Array (Option Reach)) =>
    xs.foldl (fun (out : FloatArray) f? => out.push ((f?.map (·.2)).getD 0)) FloatArray.empty
  let none_ : Seen := { T, stations := #[], here := .empty, hereSteps := between placed.here, last := .empty
                        next := .empty, nextSteps := between placed.next }
  return none_.adding c placed (stationsSeen g fixes)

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
  /-- Of a line whose stations are known, those each of its services calls at. -/
  services : Std.HashMap String (Array (Std.HashSet String)) := {}

/-- A line's own relations read once. -/
def Served.with (s : Served) (line : String) (own : Array RailStopRelation) : Served :=
  let served := ServedStations.servedOf own
  { lines := s.lines.insert line (own, served)
    services := if served.isNone then s.services else s.services.insert line (own.map fun r =>
      r.stops.foldl (fun out x => (x.name.map fun n => out.insert (Geo.LineStoppingPattern.normalizeStationName n)).getD out) ∅) }

def Served.of (c : Assemble.ModelContext) (rels? : Option (Array RailStopRelation)) : Served :=
  match rels? with
  | none => { lines := {} }
  | some rels => (Assemble.namedLines c).foldl (fun s line =>
      if s.lines.contains line then s else s.with line (ServedStations.railRelationsForLine rels line)) { lines := {} }

/-- A line's served stations; `none` without relations or for a line they do
    not name. -/
def Served.stations (s : Served) (line : String) : Option (Std.HashSet String) :=
  (s.lines.get? line).bind (·.2)

private def ZERO : Float := 0

/-- How many stations a line calls at between two (`ServedStations.callsBetween`), and
    the way by them, straight from stop to stop (m): the ride's where the map lacks
    some of the track. -/
def Served.between (s : Served) (line : String) (a b : ChainNode) : Option (Nat × Float) := do
  let calls ← ServedStations.callsBetween (← s.lines.get? line).1 (← a.stationName) (← b.stationName)
  let stops : Array Coord := calls.filterMap fun x => do return (← x.lat, ← x.lon)
  let way := fun (stops : Array Coord) =>
    let (m, la, lo) := stops.foldl (fun (m, la, lo) (x, y) => (m + FloatScore.haversineMeters la lo x y, x, y)) (ZERO, a.lat, a.lon)
    m + FloatScore.haversineMeters la lo b.lat b.lon
  -- The relation may run from the other one.
  return (calls.size, min (way stops) (way stops.reverse))

/-- The stop of a line a station's name stands for, and whether the name is its
    own; without relations every name stands for itself. `none`: the line does
    not call there. -/
def Served.stopOf (s : Served) (line name : String) : Option (String × Bool) :=
  match s.stations line with
  | some served => ServedStations.servedStop served name
  | none => some (name, true)

/-- Whether a line calls at two stations and no train of it at both: they lie on two of its
    branches, and from one to the other he changes. -/
def Served.apart (s : Served) (line : String) (a b : ChainNode) : Bool :=
  match s.services.get? line, a.stationName.bind (s.stopOf line), b.stationName.bind (s.stopOf line) with
  | some services, some (x, _), some (y, _) => !services.any fun calls => calls.contains x && calls.contains y
  | _, _, _ => false

/-- A ride's way along its line between two stations (m), `track?` by the track and where
    that has a gap from stop to stop, and the minutes it takes (`StationChain.rideLaw`). -/
def Served.rideOf (s : Served) (line : String) (a b : ChainNode) (track? : Option Float) : Option (Float × Float × Float) :=
  if s.apart line a b then none else
  let between := s.between line a b
  (track?.orElse fun _ => between.map (·.2)).map fun m => (m, StationChain.rideLaw line (between.map (·.1)) m)

/-- Where a line's trains stand at a station: its relations' stops of that name
    there. -/
def Served.standsAt (sv : Served) (line : String) (s : Station) : Array Coord :=
  match sv.lines.get? line with
  | some (rels, some served) =>
    let stop := (ServedStations.servedStop served s.name).map (·.1)
    rels.flatMap fun r => r.stops.filterMap fun x => do
      let name ← x.name
      guard (some (Geo.LineStoppingPattern.normalizeStationName name) == stop)
      let p : Coord := (← x.lat, ← x.lon)
      guard (StationChain.placesDistM s.places p.1 p.2 ≤ StationChain.CAND_BASE_RADIUS_M)
      return p
  | _ => #[]

/-- Whether another train of the line may stand at a station when he leaves one: some
    end there, or it has more than one platform a direction. Elsewhere the next one
    comes minutes later to where this one stood. -/
def Served.changesWithin (sv : Served) (line : String) (s : Station) : Bool :=
  match sv.lines.get? line with
  | some (rels, some served) => match ServedStations.servedStop served s.name with
    | some (stop, _) =>
      let here := fun (x : ServedStations.RailStop) => (x.name.map Geo.LineStoppingPattern.normalizeStationName) == some stop
      let stands := (sv.standsAt line s).foldl (fun out p => if out.contains p then out else out.push p) #[]
      stands.size > 2 || rels.any fun r => r.stops[0]?.any here || r.stops.back?.any here
    | none => false
  | _ => false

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

/-- The nodes of the track two lines share. -/
def sharedTrack (g : ChainGraph) (a b : String) : Std.HashSet String :=
  g.model.edges.foldl (fun out e =>
    if e.lineMemberships.contains a && e.lineMemberships.contains b then (out.insert e.startNode).insert e.endNode else out) ∅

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
#guard offBy 700 1200 < offBy 100 1200 && offBy 700 1200 < offBy 1100 1200
#guard suits 700 1200 > suits 100 1200 && suits 700 1200 > suits 1100 1200
-- Without a step: 35 m from his station is half a nat, 250 m as good as a stray fix.
#guard Float.abs (suits 35 0 + 0.5) < 0.01 && suits 250 0 < -6 && suits 250 0 > -7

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
-- Every node of the two stretches they share, A to B and C to D; of two that share
-- none, none.
#guard ["a", "b", "c", "d"].map (sharedTrack fork "Circle Line" "Metropolitan Line").contains == [true, true, true, true]
#guard (sharedTrack fork "Circle Line" "Jubilee Line").isEmpty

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

-- From Alpha to Delta by a stop off to the side, either way round: longer than straight.
private def bent : Served :=
  let own : Array RailStopRelation :=
    #[⟨some "Metropolitan", none, #[⟨some "Alpha", some 51.50, some 0⟩, ⟨some "Echo", some 51.52, some 0.03⟩, ⟨some "Delta", some 51.54, some 0⟩]⟩]
  { lines := ({} : Std.HashMap _ _).insert "Metropolitan Line" (own, none) }
private def alpha : ChainNode := ⟨"a", 51.50, 0, some "Alpha", []⟩
private def delta : ChainNode := ⟨"d", 51.54, 0, some "Delta", []⟩
#guard [(alpha, delta), (delta, alpha)].all fun (a, b) =>
  (bent.between "Metropolitan Line" a b).any fun (calls, m) => calls == 1 && m > 6000 && m < 6200
#guard (bent.between "Jubilee Line" alpha delta).isNone
-- Trains of the line go from Alpha by Bravo to Delta or to Echo: from Delta to Echo none
-- does. Of a line whose stations nobody knows nothing is said.
private def forked : Served :=
  let run := fun (names : List String) => (⟨some "Metropolitan", none, (names.map fun n => ({ name := some n } : ServedStations.RailStop)).toArray⟩ : RailStopRelation)
  Served.with { lines := {} } "Metropolitan Line" #[run ["Alpha", "Bravo", "Delta"], run ["Echo", "Bravo", "Alpha", "Golf"]]
private def named (n : String) : ChainNode := { alpha with stationName := some n }
#guard forked.apart "Metropolitan Line" (named "Delta") (named "Echo") && !forked.apart "Metropolitan Line" (named "Delta") (named "Alpha")
#guard !forked.apart "Metropolitan Line" (named "Delta") (named "Foxtrot") && !forked.apart "Jubilee Line" (named "Delta") (named "Echo")
#guard !(Served.with { lines := {} } "Metropolitan Line" #[]).apart "Metropolitan Line" alpha delta
-- Trains of the line end at Alpha and Foxtrot; at Delta they stand at three places.
private def ending : Served :=
  let stop := fun (name : String) (m : Float) => (⟨some name, some (51.54 + m / 111000), some 0⟩ : ServedStations.RailStop)
  let run := fun (m : Float) => (⟨some "Metropolitan", none, #[stop "Alpha" 0, stop "Delta" m, stop "Echo" 0, stop "Golf" 0, stop "Foxtrot" 0]⟩ : RailStopRelation)
  let own := #[run 0, run 10, run 20]
  { lines := ({} : Std.HashMap _ _).insert "Metropolitan Line" (own, ServedStations.servedOf own) }
#guard ["Alpha", "Delta", "Echo", "Foxtrot"].map (fun n => ending.changesWithin "Metropolitan Line" ⟨n, #[delta]⟩) == [true, true, false, true]

end Verified.Hsmm.JourneyStations
