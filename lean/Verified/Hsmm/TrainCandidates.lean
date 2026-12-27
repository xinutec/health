import Verified.Hsmm.TrainWindows
import Verified.Hsmm.RouteModel
/-!
# Train (board, line, alight) candidate generator

Each `findTrainWindows` window is matched to the stations near its GPS bookends,
and a candidate emitted for every line whose two stations connect on that line's
edges. The output feeds the coverage map gating the train factors.

Takes a station-annotated `StationGraph` built by the caller; reuses
`edgesNearIdx` and `haversine`. Membership is exact (thresholds far from
boundaries in the tested case). UNPROVEN; pinned by the `#guard`.
-/

namespace Verified.Hsmm.TrainCandidates

open Verified.Hsmm.Observation (ObsRow)
open Verified.Hsmm.FloatScore (haversineMeters)
open Verified.Hsmm.RouteGraph (LatLon)
open Verified.Hsmm.RouteModel (RouteGraphModel RouteEdge edgesNearIdx)
open Verified.Hsmm.TrainWindows (findTrainWindows)

def R_STATION_M : Float := 250
def STATION_LINE_RADIUS_M : Float := 250
def STATION_FOOTPRINT_M : Float := 200
/-- How far apart one station's nodes lie at most: a name can recur in another town. -/
def STATION_PARTS_M : Float := 800
def MAX_EXPAND : Nat := 10000

/-- A station-annotated graph node: id, coords, optional station name, incident edges. -/
structure StationNode where
  id : String
  lat : Float
  lon : Float
  stationName : Option String
  edgeIds : List String
  deriving Inhabited

/-- The candidate generator's view: the spatial model + node/edge lookups. -/
structure StationGraph where
  model : RouteGraphModel
  nodeById : Std.HashMap String StationNode
  edgeById : Std.HashMap String RouteEdge

structure Candidate where
  startMin : Nat
  endMin : Nat
  line : String
  boardStationId : String
  alightStationId : String
  boardStationName : Option String
  alightStationName : Option String

private def appendDistinct (xs : List String) (x : String) : List String :=
  if xs.contains x then xs else xs ++ [x]

/-- The nearest observed fix to minute `t` at distance `≥ d`, the earlier side
    first; `none` once `d` reaches the tensor's size, by which point both sides
    have run out. -/
def scanOutward (obs : Array ObsRow) (t d : Nat) : Option (Float × Float) :=
  if h : d < obs.size then
    let leftHit := if hl : d ≤ t ∧ t - d < obs.size then
      obs[t - d].gps.map (fun g => (g.lat, g.lon)) else none
    match leftHit with
    | some r => some r
    | none =>
      if hr : t + d < obs.size then
        match obs[t + d].gps with
        | some g => some (g.lat, g.lon)
        | none => scanOutward obs t (d + 1)
      else scanOutward obs t (d + 1)
  else none
termination_by obs.size - d

def gpsContextAt (obs : Array ObsRow) (t : Int) : Option (Float × Float) :=
  if decide (t < 0) || decide (t ≥ (obs.size : Int)) then none
  else
    let tn := t.toNat
    match obs[tn]? with
    | none => none
    | some row =>
    match row.gps with
    | some g => some (g.lat, g.lon)
    | none => match scanOutward obs tn 1 with
      | some r => some r
      | none => match row.prevGpsFix with
        | some f => some (f.lat, f.lon)
        | none => row.nextGpsFix.map (fun f => (f.lat, f.lon))

private def oneStation (a b : StationNode) : Bool :=
  a.stationName == b.stationName && haversineMeters a.lat a.lon b.lat b.lon ≤ STATION_PARTS_M

/-- A station's nodes. A large one has a node for each of its parts, and a line's track
    may join only one of them. -/
def partsOf (g : StationGraph) (station : StationNode) : List StationNode :=
  g.nodeById.fold (fun acc _ n => if oneStation station n then n :: acc else acc) []

/-- Lines with an edge within `STATION_LINE_RADIUS_M` of a node. -/
def stationLineMemberships (g : StationGraph) (lat lon : Float) : List String :=
  (edgesNearIdx g.model lat lon STATION_LINE_RADIUS_M).foldl (fun acc i =>
    g.model.edges[i].lineMemberships.foldl appendDistinct acc) []

/-- The stations with a node within `radiusM` of `(lat, lon)`, each by its nearest. -/
def stationsNear (g : StationGraph) (lat lon radiusM : Float) : List StationNode :=
  (g.nodeById.fold (fun (acc : List (StationNode × Float)) _ node =>
    let d := haversineMeters lat lon node.lat node.lon
    if node.stationName.isNone || d > radiusM then acc else
    match acc.find? (·.1.stationName == node.stationName) with
    | none => acc ++ [(node, d)]
    | some (_, best) => if d < best
        then acc.map fun x => if x.1.stationName == node.stationName then (node, d) else x
        else acc) []).map (·.1)

/-- Every node id within `STATION_FOOTPRINT_M` of a station (incl. its own),
    for starting/ending the connectivity BFS. -/
def stationFootprintNodes (g : StationGraph) (station : StationNode) : List String :=
  (edgesNearIdx g.model station.lat station.lon STATION_FOOTPRINT_M).foldl (fun acc i =>
    let e := g.model.edges[i]
    let acc := match e.geometry.head? with
      | some p => if decide (haversineMeters station.lat station.lon p.lat p.lon ≤ STATION_FOOTPRINT_M)
                  then appendDistinct acc e.startNode else acc
      | none => acc
    match e.geometry.getLast? with
    | some p => if decide (haversineMeters station.lat station.lon p.lat p.lon ≤ STATION_FOOTPRINT_M)
                then appendDistinct acc e.endNode else acc
    | none => acc) [station.id]

/-- BFS on `line`'s node subgraph: any path from a `start` node to a `goal` node.
    `fuel` is the dequeue budget (`MAX_EXPAND` from `nodesConnectedOnLine`); a
    spent budget answers `false`, and is the termination argument. -/
def bfsNodes (g : StationGraph) (line : String) (goal : Std.HashSet String) :
    Nat → List String → Std.HashSet String → Bool
  | _, [], _ => false
  | 0, _ :: _, _ => false
  | fuel + 1, nodeId :: rest, visited =>
    match g.nodeById.get? nodeId with
    | none => bfsNodes g line goal fuel rest visited
    | some node =>
      let step := node.edgeIds.foldl (fun (acc : Bool × List String × Std.HashSet String) eid =>
        if acc.1 then acc
        else match g.edgeById.get? eid with
          | none => acc
          | some e =>
            if !e.lineMemberships.contains line then acc
            else [e.startNode, e.endNode].foldl (fun (a : Bool × List String × Std.HashSet String) nid =>
              if a.1 then a
              else if a.2.2.contains nid then a
              else if goal.contains nid then (true, a.2.1, a.2.2)
              else (false, a.2.1 ++ [nid], a.2.2.insert nid)) acc) (false, [], visited)
      if step.1 then true else bfsNodes g line goal fuel (rest ++ step.2.1) step.2.2

def nodesConnectedOnLine (g : StationGraph) (line : String) (startIds goalIds : List String) : Bool :=
  if startIds.isEmpty || goalIds.isEmpty then false
  else
    let goal : Std.HashSet String := goalIds.foldl (·.insert ·) {}
    if startIds.any (goal.contains ·) then true
    else bfsNodes g line goal MAX_EXPAND startIds (startIds.foldl (·.insert ·) {})

/-- A station at a window's end: its nearest node, the lines that pass it, and the nodes
    its trains stand at. -/
private structure End where
  node : StationNode
  lines : List String
  foot : List String

private def endsNear (g : StationGraph) (lat lon : Float) : List End :=
  (stationsNear g lat lon R_STATION_M).map fun node =>
    let parts := partsOf g node
    { node
      lines := parts.foldl (fun acc p => (stationLineMemberships g p.lat p.lon).foldl appendDistinct acc) []
      foot := parts.foldl (fun acc p => (stationFootprintNodes g p).foldl appendDistinct acc) [] }

/-- Enumerate valid `(board, line, alight)` train candidates over the windows. A ride
    from a station to itself is none. -/
def enumerateTrainCandidates (g : StationGraph) (obs : Array ObsRow) (knownLines : List String) :
    List Candidate := Id.run do
  let mut out : List Candidate := []
  for window in findTrainWindows obs do
    let (s, e) := window
    let startCtx := (gpsContextAt obs ((s : Int) - 1)).orElse (fun _ => gpsContextAt obs (s : Int))
    let endCtx := (gpsContextAt obs ((e : Int) + 1)).orElse (fun _ => gpsContextAt obs (e : Int))
    match startCtx, endCtx with
    | some (slat, slon), some (elat, elon) =>
      let boards := endsNear g slat slon
      let alights := endsNear g elat elon
      for line in knownLines do
        for b in boards do
          for a in alights do
            if !oneStation b.node a.node && b.lines.contains line && a.lines.contains line
                && nodesConnectedOnLine g line b.foot a.foot then
              out := out ++ [(⟨s, e, line, b.node.id, a.node.id, b.node.stationName, a.node.stationName⟩ : Candidate)]
    | _, _ => pure ()
  return out

/-- The candidate with its window reaching back over the wait at its boarding
    station: earlier minutes whose fix is within `R_STATION_M` of it, or dark,
    back to the first fix elsewhere. Coverage only lets a train segment begin
    there; the minutes' evidence decides where. -/
def boardingWait (g : StationGraph) (obs : Array ObsRow) (c : Candidate) : Candidate := Id.run do
  let some station := g.nodeById.get? c.boardStationId | return c
  let parts := partsOf g station
  let mut s := c.startMin
  while s > 0 do
    match obs[s - 1]? with
    | none => break
    | some row =>
      match row.gps with
      | some p =>
        if parts.any fun n => haversineMeters p.lat p.lon n.lat n.lon ≤ R_STATION_M then s := s - 1
        else break
      | none => s := s - 1
  return { c with startMin := s }

/-- Coverage map `ts → lines vouched there`. Feeds `isCovered`/`linesAt`, i.e. the `covered`/`lineValid` facts the
    train-entry prior and per-minute route factors consume. -/
def buildCoverage (candidates : List Candidate) (obs : Array ObsRow) : Std.HashMap Int (List String) := Id.run do
  let mut cov : Std.HashMap Int (List String) := {}
  for c in candidates do
    for m in [c.startMin:c.endMin + 1] do
      if hm : m < obs.size then
        let ts := obs[m].ts
        cov := cov.insert ts (appendDistinct (cov.getD ts []) c.line)
  return cov

/-- The train generator vouches a ride at `ts`. -/
def isCovered (cov : Std.HashMap Int (List String)) (ts : Int) : Bool := cov.contains ts
/-- Lines the generator vouches at `ts`. -/
def linesAt (cov : Std.HashMap Int (List String)) (ts : Int) : List String := cov.getD ts []

-- `enumerateTrainCandidates`' reference answer: Alpha—Beta on Test Line.
private def mkMap {α : Type} (ps : List (String × α)) : Std.HashMap String α :=
  ps.foldl (fun m (k, v) => m.insert k v) {}
private def way1 : RouteEdge := ⟨"way:1", [⟨51.50, -0.10⟩, ⟨51.525, -0.075⟩], ["Test Line"], "nA", "nM"⟩
private def way2 : RouteEdge := ⟨"way:2", [⟨51.525, -0.075⟩, ⟨51.55, -0.05⟩], ["Test Line"], "nM", "nB"⟩
private def sg : StationGraph := {
  model := RouteModel.buildRouteGraphModel #[way1, way2],
  nodeById := mkMap [("nA", ⟨"nA", 51.50, -0.10, some "Alpha", ["way:1"]⟩),
                     ("nM", ⟨"nM", 51.525, -0.075, none, ["way:1", "way:2"]⟩),
                     ("nB", ⟨"nB", 51.55, -0.05, some "Beta", ["way:2"]⟩)],
  edgeById := mkMap [("way:1", way1), ("way:2", way2)] }

private def mk (i : Nat) (lat lon : Float) (spd : Option Float) : ObsRow :=
  { ts := 1000 + (i : Int) * 60, gps := spd.map (fun s => ⟨lat, lon, s, none⟩), hr := none, cadence := none,
    hourLocal := 0, dayOfWeekLocal := 0, inBed := false, roadDistM := none, railDistM := none,
    prevGpsFix := none, nextGpsFix := none }
private def obs : Array ObsRow := #[
  mk 0 51.50 (-0.10) (some 2), mk 1 0 0 none, mk 2 0 0 none, mk 3 0 0 none, mk 4 0 0 none,
  mk 5 51.55 (-0.05) (some 2), mk 6 51.55 (-0.05) (some 3)]

private def named (g : StationGraph) (obs : Array ObsRow) := (enumerateTrainCandidates g obs ["Test Line"]).map
  (fun c => (c.startMin, c.endMin, c.line, c.boardStationName, c.alightStationName))
#guard named sg obs == [(0, 5, "Test Line", some "Alpha", some "Beta")]
-- He is seen by a part of Beta that no track of the line joins: the station's other does.
private def parted : StationGraph :=
  { sg with nodeById := sg.nodeById.insert "nC" ⟨"nC", 51.5535, -0.05, some "Beta", []⟩ }
private def seenAt (lat lon : Float) : Array ObsRow := (obs.set! 5 (mk 5 lat lon (some 2))).set! 6 (mk 6 lat lon (some 3))
#guard named parted (seenAt 51.5535 (-0.05)) == [(0, 5, "Test Line", some "Alpha", some "Beta")]
#guard named sg (seenAt 51.5535 (-0.05)) == []
-- From one part of a station to another is no ride.
private def crossed : Array ObsRow := #[mk 0 51.50 (-0.10) (some 2), mk 1 0 0 none, mk 2 51.505 (-0.095) (some 30), mk 3 51.505 (-0.095) (some 2)]
private def halfway (name : String) : StationGraph :=
  { sg with nodeById := sg.nodeById.insert "nM" ⟨"nM", 51.505, -0.095, some name, ["way:1", "way:2"]⟩ }
#guard named (halfway "Gamma") crossed != [] && named (halfway "Alpha") crossed == []

-- Coverage: minutes 0–5 (ts 1000..1300) vouch "Test Line"; minute 6 (ts 1360) is uncovered.
private def cov : Std.HashMap Int (List String) := buildCoverage (enumerateTrainCandidates sg obs ["Test Line"]) obs
#guard isCovered cov 1000 == true
#guard isCovered cov 1300 == true
#guard isCovered cov 1360 == false
#guard linesAt cov 1000 == ["Test Line"]

end Verified.Hsmm.TrainCandidates
