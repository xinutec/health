import Verified.Hsmm.RouteModel
import Verified.Hsmm.RouteGraph
import Verified.Hsmm.Observation
import Verified.Hsmm.ServedStations
import Verified.Geo.WalkableRoute
import Verified.Hsmm.Journey
/-!
# Chained train triples: the graph layer

`resolveStationChain` gives each named-line train leg a (board, alight) station
pair, scored jointly along the journey chain, on the served decode path. This
file is the graph half (candidates and along-line distances); the scoring
terms, the pair Viterbi and the emission gates follow.

Node order is load-bearing: `sideCandidates` dedupes by name keeping the first
best, sorts stably and cuts at `MAX_CANDIDATES_PER_SIDE`, so ties are decided by
insertion order. Hence `ChainGraph.nodes` is an ordered array, and
`TrainCandidates.stationsNear` (hash order) is not reused.

`nodeKey`'s `toFixed` rounding stays in the shell: a node's coordinates are its
rounded key parsed back (~0.3 m), while edge geometry keeps full precision.

UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Hsmm.StationChain

open Verified.Hsmm.FloatScore (haversineMeters)
open Verified.Hsmm.RouteGraph (LatLon geometryLengthM)
open Verified.Hsmm.RouteModel (RouteGraphModel RouteEdge buildRouteGraphModel edgesNearIdx)
open Verified.Hsmm.Observation (ObsRow)
open Verified.Hsmm.ServedStations (RailStopRelation servedStationSet stationNameServed)

/-- Station-footprint radius (m). -/
def STATION_FOOTPRINT_M : Float := 200
/-- Lines are read from edges within this radius of a station node. -/
def STATION_LINE_RADIUS_M : Float := 250

/-- A station-annotated graph node. `lat`/`lon` are the `nodeKey` string parsed
    back to numbers, as `RouteGraph.buildWireGraph` builds them. -/
structure ChainNode where
  id : String
  lat : Float
  lon : Float
  stationName : Option String
  edgeIds : List String
  deriving Inhabited, Repr

/-- An edge with the box its geometry fills, to pass over the far ones. -/
structure BoxedEdge where
  edge : RouteEdge
  minLat : Float
  maxLat : Float
  minLon : Float
  maxLon : Float
  deriving Inhabited

/-- The resolver's view of the route graph. `nodes` is ordered — see the module
    docstring; the maps are lookups only and no iteration reads them. -/
structure ChainGraph where
  model : RouteGraphModel
  nodes : Array ChainNode
  nodeById : Std.HashMap String ChainNode
  edgeById : Std.HashMap String RouteEdge
  /-- Each line's own edges, in builder order, for a fix's place on its track. -/
  lineEdges : Std.HashMap String (Array BoxedEdge)
  /-- The map's own points of its stations: where a line's trains stand, and the
      station's one. The nodes are the track's, up to 150 m from either. -/
  points : Array ChainNode := #[]
  /-- The nodes and after them the points that bear each station name
      (`stationPlaces`). -/
  nodesNamed : Std.HashMap String (Array ChainNode)

private def boxed (e : RouteEdge) : BoxedEdge :=
  match e.geometry with
  | [] => { edge := e, minLat := 0, maxLat := 0, minLon := 0, maxLon := 0 }
  | p0 :: ps =>
    let (la0, la1, lo0, lo1) := ps.foldl (fun (la0, la1, lo0, lo1) p =>
      (min la0 p.lat, max la1 p.lat, min lo0 p.lon, max lo1 p.lon)) (p0.lat, p0.lat, p0.lon, p0.lon)
    { edge := e, minLat := la0, maxLat := la1, minLon := lo0, maxLon := lo1 }

/-- The resolver's graph over a built model. -/
def chainGraphOf (model : RouteGraphModel) (nodes : Array ChainNode) (points : Array ChainNode := #[]) : ChainGraph :=
  { model, nodes, points
    nodeById := nodes.foldl (fun m n => m.insert n.id n) {}
    edgeById := model.edges.foldl (fun m e => m.insert e.id e) {}
    lineEdges := model.edges.foldl (fun m e => if e.lineMemberships.isEmpty then m else
      let b := boxed e
      e.lineMemberships.foldl (fun m l => m.alter l fun o => some ((o.getD #[]).push b)) m) {}
    nodesNamed := (nodes ++ points).foldl (fun m n => match n.stationName with
      | none => m
      | some name => m.alter name fun o => some ((o.getD #[]).push n)) {} }

def mkChainGraph (edges : Array RouteEdge) (nodes : Array ChainNode) (points : Array ChainNode := #[]) : ChainGraph :=
  chainGraphOf (buildRouteGraphModel edges) nodes points

/-- The graph a ride is named on: the edges cut at every station they run
    through (`RouteGraph.atStations`), so that each has its node. -/
def chainGraphAt (edges : Array RouteEdge) (stops : List RouteGraph.RawStop) : ChainGraph :=
  let wire : Array RouteGraph.WireEdge := edges.map fun e =>
    { id := e.id, geometry := e.geometry, lineMemberships := e.lineMemberships
    , startNode := e.startNode, endNode := e.endNode }
  let (cut, nodes) := RouteGraph.atStations wire stops
  mkChainGraph
    (cut.map fun e => ⟨e.id, e.geometry, e.lineMemberships, e.startNode, e.endNode⟩)
    (nodes.map fun n => ⟨n.id, n.lat, n.lon, n.stationName, n.edgeIds⟩)
    ((stops.toArray.filter RouteGraph.isRailStation).zipIdx.map fun (s, i) =>
      ⟨s!"stop:{i}", s.lat, s.lon, s.name.bind RouteGraph.stationOfPlatform, []⟩)

/-- Lines with an edge within `STATION_LINE_RADIUS_M` of the node. Membership is
    all the caller tests, so the result order is not read. -/
def stationLineMemberships (g : ChainGraph) (n : ChainNode) : List String :=
  (edgesNearIdx g.model n.lat n.lon STATION_LINE_RADIUS_M).foldl (fun acc i =>
    g.model.edges[i].lineMemberships.foldl (fun acc l =>
      if acc.contains l then acc else acc ++ [l]) acc) []

/-- Station nodes within `radiusM`, paired with their distance, in graph order.
    The order is the point of this function existing separately — see the
    module docstring. -/
def stationsNear (g : ChainGraph) (lat lon radiusM : Float) : Array (ChainNode × Float) :=
  g.nodes.foldl (fun acc n =>
    match n.stationName with
    | none => acc
    | some _ =>
      let d := haversineMeters lat lon n.lat n.lon
      if d ≤ radiusM then acc.push (n, d) else acc) #[]

/-- Every node id within `STATION_FOOTPRINT_M` of a station, including its own,
    for seeding and terminating the along-line search. Set-valued: only
    membership is read. -/
def stationFootprintNodes (g : ChainGraph) (station : ChainNode) : Std.HashSet String :=
  (edgesNearIdx g.model station.lat station.lon STATION_FOOTPRINT_M).foldl (fun acc i =>
      let e := g.model.edges[i]
      let acc := match e.geometry.head? with
        | some p => if haversineMeters station.lat station.lon p.lat p.lon ≤ STATION_FOOTPRINT_M
                    then acc.insert e.startNode else acc
        | none => acc
      match e.geometry.getLast? with
      | some p => if haversineMeters station.lat station.lon p.lat p.lon ≤ STATION_FOOTPRINT_M
                  then acc.insert e.endNode else acc
      | none => acc) (Std.HashSet.emptyWithCapacity.insert station.id)

/-- Dijkstra state with insertion order: `order` is what the min-extraction
    scan reads, and it decides ties. Updating an existing key must not move
    it. -/
private structure Sssp where
  order : Array String
  dist : Std.HashMap String Float
  done : Std.HashSet String

private def relax (st : Sssp) (id : String) (d : Float) : Sssp :=
  match st.dist.get? id with
  | some cur => if d < cur then { st with dist := st.dist.insert id d } else st
  | none => { order := st.order.push id, dist := st.dist.insert id d, done := st.done }

/-- One extraction: the least-distance node not yet done, first-inserted on a
    tie (the scan uses a STRICT `<`, so an equal later entry never displaces). -/
private def extractMin (st : Sssp) : Option (String × Float) :=
  st.order.foldl (fun acc id =>
    if st.done.contains id then acc
    else match st.dist.get? id with
      | none => acc
      | some d => match acc with
        | none => some (id, d)
        | some (_, bd) => if d < bd then some (id, d) else acc) none

private def ssspLoop (g : ChainGraph) (line : String) : Nat → Sssp → Sssp
  | 0, st => st
  | fuel + 1, st =>
    match extractMin st with
    | none => st
    | some (bestId, bestD) =>
      let st := { st with done := st.done.insert bestId }
      match g.nodeById.get? bestId with
      -- The node is already marked done: the loop goes round again rather than
      -- stopping.
      | none => ssspLoop g line fuel st
      | some node =>
        let st := node.edgeIds.foldl (fun st eid =>
          match g.edgeById.get? eid with
          | none => st
          | some e =>
            if !e.lineMemberships.contains line then st
            else
              let len := geometryLengthM e.geometry
              [e.startNode, e.endNode].foldl (fun st nextId =>
                if st.done.contains nextId then st else relax st nextId (bestD + len)) st) st
        ssspLoop g line fuel st

/-- Dijkstra over `line`'s own edges from seeded nodes; distances for every node
    reached. The fuel cannot run out (each round settles one node); it is the
    decreasing measure Lean needs. Returns pairs in insertion order, because
    `trajectoryAdmits` iterates them into the candidate list. -/
def lineSssp (g : ChainGraph) (line : String) (seeds : Array (String × Float)) :
    Array (String × Float) :=
  let st0 : Sssp := seeds.foldl (fun st (id, d) => relax st id d)
    { order := #[], dist := {}, done := {} }
  let st := ssspLoop g line (g.nodes.size + seeds.size + 1) st0
  st.order.filterMap (fun id => (st.dist.get? id).map (fun d => (id, d)))

/-- The same distances as a lookup table, for the callers that only probe. -/
def ssspMap (rows : Array (String × Float)) : Std.HashMap String Float :=
  rows.foldl (fun m (id, d) => m.insert id d) {}

/-- A station as the line sees it: the nodes of its footprint, and every node's
    along-line distance (m) from them. Searched once per station and shared by
    all that asks how far along the line something lies. -/
structure Reach where
  foot : Std.HashSet String
  dist : Std.HashMap String Float

def reachOn (g : ChainGraph) (line : String) (n : ChainNode) : Reach :=
  let foot := stationFootprintNodes g n
  { foot, dist := ssspMap (lineSssp g line (foot.toList.map (fun id => (id, (0 : Float)))).toArray) }

/-- The least way (m) along the line to one of a station's nodes, or `none` when it
    reaches none. -/
def Reach.wayTo (a : Reach) (foot : Std.HashSet String) : Option Float :=
  foot.fold (fun acc id =>
    match a.dist.get? id with
    | none => acc
    | some d => match acc with
      | none => some d
      | some bd => if d < bd then some d else acc) none

/-- Shortest along-line path (m) from one station's footprint to another's, or
    `none` when unreachable. Doubles as the pair-connectivity constraint. -/
def Reach.pathTo (a b : Reach) : Option Float :=
  if a.foot.any (b.foot.contains ·) then some 0 else a.wayTo b.foot

/-- `Reach.pathTo` between two stations of a line. -/
def linePathMeters (g : ChainGraph) (line : String) (a b : ChainNode) : Option Float :=
  (reachOn g line a).pathTo (reachOn g line b)

/-! ## How far a fix lies off the track it rides -/

/-- A fix taken on a train lies off its line's track by an exponential error of
    scale `TRACK_FLOOR_M + TRACK_ERROR_SHARE · accuracy`; three in a hundred are
    stray, anywhere within `TRACK_STRAY_SPAN_M`. The floor is the map's rails and
    the phone's place in the carriage, which no accuracy covers. Fit on the 2,579
    fixes of the 71 narrated rides with a confirmed line, against that line. -/
def TRACK_ERROR_SHARE : Float := 0.12
def TRACK_FLOOR_M : Float := 2
def TRACK_STRAY_SHARE : Float := 0.03
def TRACK_STRAY_SPAN_M : Float := 500
/-- How alike the errors of two minutes of one ride are. Minutes that share an
    error are not independent evidence: `n` of them are worth
    `n / (1 + (n - 1) · TRACK_SHARED)`, one minute whole and a ride of eleven
    about three. Fit by the odds the evidence states between lines, on the 71
    rides and stretches of 1 to 8 minutes cut from them; the best weight for
    each length alone (0.8 at one minute, 0.5 at five, 0.3 for a ride) follows
    the same curve. -/
def TRACK_SHARED : Float := 0.25
/-- The accuracy taken for a fix that carries none: the narrated days' median. -/
def FIX_ACCURACY_M : Float := 10

/-- The scale of a fix's error (m) at this reported accuracy. -/
def trackScale (accM : Float) : Float := TRACK_FLOOR_M + TRACK_ERROR_SHARE * accM

/-- The most a line pays for one fix (nats): a fix further off its track is as
    well a stray one, and no more evidence against the line. -/
def strayCost (accM : Float) : Float :=
  Float.log ((1 - TRACK_STRAY_SHARE) * TRACK_STRAY_SPAN_M / (TRACK_STRAY_SHARE * trackScale accM))

/-- What a line pays for a fix `distM` off its track (nats, a fix on it free). -/
def trackCost (distM accM : Float) : Float := min (distM / trackScale accM) (strayCost accM)

#guard trackCost 0 10 == 0
-- 3 m are a nat at 10 m accuracy and a fifth of one at 100 m.
#guard Float.abs (trackCost 3.2 10 - 1) < 1e-9 && Float.abs (trackCost 2.8 100 - 0.2) < 1e-9
-- However far, no more than a stray fix.
#guard trackCost 5000 10 == strayCost 10 && Float.abs (strayCost 10 - 8.5) < 0.05

/-! ## Scoring terms

All in nats and clamped: evidence, never a veto. Each is private, so the guards
drive the whole resolver with cases shaped so one term decides. -/

def STATION_SIGMA_M : Float := 200
def SLOP_SPEED_M_PER_MIN : Float := 500
def CAND_BASE_RADIUS_M : Float := 800
def MAX_CANDIDATES_PER_SIDE : Nat := 12
def SAME_STATION_M : Float := 250
def TRANSFER_WALK_M_PER_MIN : Float := 75
def TRANSFER_Z_SCALE : Float := 40
def CHAIN_GAP_MAX_S : Int := 12 * 60
def STATION_PASS_M : Float := 300
def TERMINAL_DWELL_TOL_MIN : Float := 3
def TERMINAL_DWELL_Z_MIN : Float := 1
def MIN_PATH_M : Float := 400
/-- What a boundary fix kilometres from the station costs it: the price of the
    fix being stray. At a hand-set 6, a station 3 km from where he stood was
    bought back by a better-fitting ride time. -/
def ANCHOR_CLAMP : Float := -(strayCost FIX_ACCURACY_M)
def DURATION_CLAMP : Float := -6
def DWELL_CLAMP : Float := -6
def CHAIN_CLAMP : Float := -8
def MARGIN_NATS : Float := 1.0
/-- What the decoder's line is worth against another (nats). Of the 71 narrated
    rides with a confirmed line it has 69: 70 to 3, by the rule of succession.
    Timing alone does not outweigh it; the rails can. -/
def DECODED_LINE_NATS : Float := Float.log (70 / 3)
def BOUNDARY_UNOBSERVED_MIN : Float := 5
def ABS_ANCHOR_FLOOR : Float := -4
def TRAJ_OFFLINE_MAX_M : Float := 400
def TRAJ_MIN_FIXES : Nat := 4
def TRAJ_MIN_SPAN_MIN : Float := 5
def TRAJ_MAX_EXTRAP_MIN : Float := 4
def TRAJ_SIGMA_BASE_M : Float := 500
def TRAJ_MAD_SCALE : Float := 2.5
def TRAJ_CLAMP : Float := -6
def TRAJ_SUPPORT_FLOOR : Float := -1.5
def TRAJ_ADMIT_WINDOW_MIN : Float := 6
def TRAJ_ADMIT_SPEED_M_PER_MIN : Float := 1000
def DWELL_DISQUALIFY : Float := -3
def NOT_SERVED_PENALTY : Float := -3
/-- The pass term. A minute averaging `PASS_MIN_KMH` or more cannot contain a
    call (braking, the shortest dwell and pulling away hold a minute under
    35 km/h), so a station inside the stretch it covered (median fix ± half a
    minute's travel, times `PASS_SPAN_FRAC`) was passed. The minute must sit in a
    sustained run: a single fast minute between slow ones is a tunnel reacquire.
    Each passed call of the candidate line costs `PASS_PENALTY`, clamped at
    `PASS_CLAMP`; it tells the Metropolitan from the Jubilee where timing cannot. -/
def PASS_MIN_KMH : Float := 50
/-- km/h per metre made good over the two minutes either side of a minute. -/
def PASS_ACROSS_KMH_PER_M : Float := 3.6 / 120
def PASS_SPAN_FRAC : Float := 0.6
def PASS_PENALTY : Float := -2
def PASS_CLAMP : Float := -6
inductive Side where
  | board
  | alight
  deriving BEq, Inhabited

/-- Seconds to minutes, on `Int` timestamps. -/
private def mins (a b : Int) : Float := Float.ofInt (a - b) / 60

/-- The places a station goes by: the nodes and the map's points that bear its
    name within `CAND_BASE_RADIUS_M`, since a name can recur in another town. Each
    line through a station has a node on its own track; whether he stood there, and
    how far off, is asked of the station, or the answer names the line. -/
def stationPlaces (g : ChainGraph) (n : ChainNode) : Array ChainNode :=
  match n.stationName with
  | none => #[n]
  | some name => (g.nodesNamed.getD name #[n]).filter fun m =>
      haversineMeters n.lat n.lon m.lat m.lon ≤ CAND_BASE_RADIUS_M

/-- How far (m) a point lies from the nearest of a station's nodes. -/
def placesDistM (places : Array ChainNode) (lat lon : Float) : Float :=
  places.foldl (fun d n => min d (haversineMeters lat lon n.lat n.lon)) Verified.FloatConst.posInf

/-- `−z²/2` with σ widened in quadrature by how far he can have got since the
    fix (`Anchor.reachM`), clamped. -/
def slopZPenalty (distM sigmaM reachM clamp : Float) : Float :=
  let sigma := Float.sqrt (sigmaM * sigmaM + reachM * reachM)
  let z := distM / sigma
  max clamp (-0.5 * z * z)

structure Fit where
  v : Float
  c : Float
  madM : Float
  deriving Inhabited

/-- Theil–Sen: the median of pairwise slopes, so a minority of corrupted fixes
    cannot steer it. `median`'s 0 on an empty list is unreachable:
    `c` and `madM` are only reached with `TRAJ_MIN_FIXES` points. -/
def theilSen (pts : Array (Float × Float)) : Fit :=
  let slopes := (List.finRange pts.size).foldl (fun acc (i : Fin pts.size) =>
    (List.finRange pts.size).foldl (fun acc (j : Fin pts.size) =>
      if j.val > i.val && pts[j].1 != pts[i].1
      then acc ++ [(pts[j].2 - pts[i].2) / (pts[j].1 - pts[i].1)]
      else acc) acc) []
  let v := if slopes.isEmpty then 0 else Verified.FloatConst.median slopes
  let c := Verified.FloatConst.median (pts.toList.map (fun p => p.2 - v * p.1))
  let madM := Verified.FloatConst.median
    (pts.toList.map (fun p => Float.abs (p.2 - (v * p.1 + c))))
  { v, c, madM }

/-- How a line's trains run: metres a minute, what a call takes (braking, standing,
    pulling away), and the variance (min²) of a ride's whole minutes, a part of it at
    any length (the rounding of both ends among it) and a part per expected minute.
    By likelihood on this module's along-track path, on 302 rides whose two ends the
    fixes set to the second: one law for both kinds of line is worth 18 nats less. -/
structure RideLaw where
  mPerMin : Float
  callMin : Float
  varMin2 : Float
  varPerMin : Float
def DEEP_LAW : RideLaw := ⟨1063, 0.97, 0.5, 0.118⟩
def SHALLOW_LAW : RideLaw := ⟨888, 1.07, 0.47, 0.06⟩
/-- The lines in deep tunnels, whose trains gain speed faster. -/
def DEEP_LINES : List String :=
  ["Jubilee Line", "Victoria Line", "Bakerloo Line", "Northern Line", "Central Line", "Piccadilly Line"]
/-- Where the calls between the pair are not known: a flat speed and the ends'
    overhead, by least squares (`lean/experiments/ride-time-fit.py`). -/
def TUBE_M_PER_MIN : Float := 705
def STOP_OVERHEAD_MIN : Float := 0.94
def TUBE_VAR_MIN2 : Float := 3.24

/-- The minutes a ride on `line` takes over `pathM` of track with so many calls
    between, and the variance about them. -/
def rideLaw (line : String) (calls : Option Nat) (pathM : Float) : Float × Float := match calls with
  | some k =>
    let w := if DEEP_LINES.contains line then DEEP_LAW else SHALLOW_LAW
    let m := pathM / w.mPerMin + w.callMin * Verified.FloatConst.natToFloat k
    (m, w.varMin2 + w.varPerMin * m)
  | none => (pathM / TUBE_M_PER_MIN + STOP_OVERHEAD_MIN, TUBE_VAR_MIN2)

/-- Observed leg minutes against the along-line path the pair implies. With a
    boundary lost in a blackout the ride may extend past the window, so only a
    pair expecting a shorter ride contradicts. -/
def durationPenalty (line : String) (observedMin pathM : Float) (boundaryUnobserved : Bool)
    (stops : Option Nat := none) : Float :=
  let (expectedMin, var) := rideLaw line stops pathM
  if boundaryUnobserved && expectedMin ≥ observedMin then 0
  else
    let off := observedMin - expectedMin
    max DURATION_CLAMP (-0.5 * off * off / var)

structure InLegFix where
  ts : Int
  lat : Float
  lon : Float
  deriving Inhabited

/-- The pass term over a pair's intermediate calls; see `PASS_MIN_KMH`. The
    speed is the displacement from the minute before to the minute after, not
    the smoother's: a stopped phone sends no fix for most of a minute and the
    Kalman speed carries line speed across the dwell. `moving` is the leg's
    minutes, `(lat, lon, mean km/h)` or `none`; a call without coordinates
    asserts nothing. -/
def passPenalty (moving : Array (Option (Float × Float × Float)))
    (calls : Array Verified.Hsmm.ServedStations.RailStop) : Float :=
  -- km/h made good from minute `k - 1` to minute `k + 1`, when both are fixed.
  let across : Nat → Option Float := fun k =>
    if k == 0 then none else
    match moving[k - 1]?.getD none, moving[k + 1]?.getD none with
    | some (la, lo, _), some (lb, lob, _) => some (haversineMeters la lo lb lob * PASS_ACROSS_KMH_PER_M)
    | _, _ => none
  let passed := calls.foldl (fun n st =>
    match st.lat, st.lon with
    | some la, some lo =>
      if (List.range moving.size).any (fun k =>
          match moving[k]?.getD none, across k with
          | some (mlat, mlon, _), some v =>
            v ≥ PASS_MIN_KMH && haversineMeters mlat mlon la lo ≤ PASS_SPAN_FRAC * (v / 3.6) * 30
          | _, _ => false) then n + 1 else n
    | _, _ => n) 0
  max PASS_CLAMP (PASS_PENALTY * passed.toFloat)

-- A station the line calls at, passed at 60 km/h (a kilometre a minute, 0.009°
-- of latitude) inside a three-minute run; the same minute alone (a
-- reacquisition jump); a stop without coordinates.
private def stopAt (lat lon : Float) : Verified.Hsmm.ServedStations.RailStop :=
  { name := some "S", lat := some lat, lon := some lon }
private def run3 : Array (Option (Float × Float × Float)) :=
  #[some (51.496, -0.10, 60), some (51.505, -0.10, 60), some (51.514, -0.10, 60)]
#guard passPenalty run3 #[stopAt 51.5051 (-0.10)] == PASS_PENALTY
#guard passPenalty #[none, some (51.505, -0.10, 60), none] #[stopAt 51.5051 (-0.10)] == 0
#guard passPenalty run3 #[{ name := some "S" }] == 0
-- Slow minutes: a call, not a pass.
#guard passPenalty #[some (51.502, -0.10, 20), some (51.505, -0.10, 20), some (51.508, -0.10, 20)]
  #[stopAt 51.5051 (-0.10)] == 0
-- The smoother says 60 throughout, but the minutes either side are 670 m
-- apart: the train stopped in between (07-16, Kilburn). A call, not a pass.
#guard passPenalty #[some (51.502, -0.10, 60), some (51.505, -0.10, 60), some (51.508, -0.10, 60)]
  #[stopAt 51.5051 (-0.10)] == 0
-- Four passes clamp.
#guard passPenalty run3 #[stopAt 51.5051 (-0.10), stopAt 51.5050 (-0.10),
  stopAt 51.5052 (-0.10), stopAt 51.5049 (-0.10)] == PASS_CLAMP

private def dwellZ (excessMin : Float) : Float :=
  if excessMin ≤ 0 then 0
  else
    let z := excessMin / TERMINAL_DWELL_Z_MIN
    max DWELL_CLAMP (-0.5 * z * z)

/-- Where he was in a minute: the median of its fixes as reported, since the
    smoothed point goes back to a station in the dark after it. A minute without a
    smoothed point has only fixes too coarse to show him at a station. -/
def stoodAt (o : ObsRow) : Option InLegFix :=
  if o.gps.isNone || o.restored || o.reported.isEmpty then none
  else some ⟨o.ts, Verified.FloatConst.median (o.reported.map (·.lat)),
    Verified.FloatConst.median (o.reported.map (·.lon))⟩

/-- An in-leg fix near the alight station minutes before the leg ends means
    the train dwelt at a through station, which services do not; likewise for
    boards. A leg dark near the candidate asserts nothing. -/
def terminalDwellPenalty (fixes : Array InLegFix) (places : Array ChainNode)
    (legStartTs legEndTs : Int) (side : Side) : Float :=
  let near := fixes.filter (fun f => placesDistM places f.lat f.lon ≤ STATION_PASS_M)
  match side with
  | .alight => match near[0]? with
    | none => 0
    | some f => dwellZ (mins legEndTs f.ts - TERMINAL_DWELL_TOL_MIN)
  | .board => match near.back? with
    | none => 0
    | some f => dwellZ (mins f.ts legStartTs - TERMINAL_DWELL_TOL_MIN)

/-- Handover between consecutive legs: the same station complex (by name or by
    proximity) is free, and so is one that is not known; anything else must be
    walkable in the observed gap. -/
def chainPenalty (prevAlight board : ChainNode) (gapMin : Float) : Float :=
  if prevAlight.stationName.isNone || board.stationName.isNone
    || prevAlight.stationName == board.stationName then 0
  else
    let d := haversineMeters prevAlight.lat prevAlight.lon board.lat board.lon
    if d ≤ SAME_STATION_M then 0
    else
      let requiredPace := d / max gapMin 0.5
      let z := max 0 (requiredPace - TRANSFER_WALK_M_PER_MIN) / TRANSFER_Z_SCALE
      max CHAIN_CLAMP (-0.5 * z * z)

/-! ## Anchors: the observed fix each side of the leg is measured against -/

/-- The resolver's view of a decoded segment. -/
structure ChainSeg where
  mode : String
  lineName : Option String
  startTs : Int
  endTs : Int
  /-- The journey's own pair for a ride boarded at a station: its leg's board
      station and the alight its fixes resolved. The chain refines a pair the
      decoder priced; it does not re-line it. -/
  journeyBoard : Option String := none
  journeyAlight : Option String := none
  deriving Inhabited, Repr

/-- Where a side's candidates are measured from, and how stale that measurement
    is. `reachM` widens both the admission radius and the penalty's sigma, so a
    boundary the phone never observed cannot masquerade as a precise one. -/
structure Anchor where
  lat : Float
  lon : Float
  /-- Minutes between the fix and the leg boundary it anchors. -/
  slopMin : Float
  /-- How far (m) those minutes can have carried him (`reachOver`). -/
  reachM : Float
  deriving Inhabited, Repr

/-- What a minute of a segment carries him (m): a walk a walker's pace, a stay
    nothing (at a platform wait the station's own sigma is the spread), anything
    else a ride's `SLOP_SPEED_M_PER_MIN`. -/
def paceOf (mode : String) : Float :=
  if mode == "walking" then TRANSFER_WALK_M_PER_MIN
  else if mode == "stationary" then 0 else SLOP_SPEED_M_PER_MIN

/-- How far (m) he can have got between two moments: each segment's share of the
    time at its own pace, what no segment covers at a ride's. -/
def reachOver (segs : Array ChainSeg) (t0 t1 : Int) : Float :=
  segs.foldl (fun m s =>
    let shared := mins (min t1 s.endTs) (max t0 s.startTs)
    if shared ≤ 0 then m else m - shared * (SLOP_SPEED_M_PER_MIN - paceOf s.mode))
    (max 0 (mins t1 t0) * SLOP_SPEED_M_PER_MIN)

private def reachSeg (mode : String) (a b : Int) : ChainSeg := { mode, lineName := none, startTs := a * 60, endTs := b * 60 }
-- Ten minutes of nothing known, of a walk, of a wait, and of eight of walking
-- before two of a ride.
#guard reachOver #[] 0 600 == 10 * SLOP_SPEED_M_PER_MIN
#guard reachOver #[reachSeg "walking" (-5) 20] 0 600 == 10 * TRANSFER_WALK_M_PER_MIN
#guard reachOver #[reachSeg "stationary" 0 10] 0 600 == 0
#guard reachOver #[reachSeg "walking" 0 8, reachSeg "train" 8 12] 0 600
  == 8 * TRANSFER_WALK_M_PER_MIN + 2 * SLOP_SPEED_M_PER_MIN
-- A fix at the boundary, or past it, has no slack.
#guard reachOver #[reachSeg "walking" 0 8] 600 600 == 0 && reachOver #[] 600 0 == 0

/-- Last observed fix strictly before the leg (board side): the latest minute
    with its own `gps`, else `prevGpsFix` off the leg's first row (`firstIdx`,
    not `firstIdx - 1`), so a leg whose prior minutes are all dark still
    anchors on the bookend. -/
def boardAnchorAt (segs : Array ChainSeg) (obs : Array ObsRow) (firstIdx : Nat) (legStartTs : Int) :
    Option Anchor :=
  let anchorAt := fun (lat lon : Float) (ts : Int) =>
    ({ lat, lon, slopMin := max 0 (mins legStartTs ts), reachM := reachOver segs ts legStartTs } : Anchor)
  let rec scan (i : Nat) : Option Anchor :=
    match i with
    | 0 => none
    | j + 1 =>
      match obs[j]? with
      | none => none
      | some o => match o.gps with
        | some g => some (anchorAt g.lat g.lon o.ts)
        | none => scan j
  match scan firstIdx with
  | some a => some a
  | none => match (obs[firstIdx]?).bind (·.prevGpsFix) with
    | none => none
    | some b => some (anchorAt b.lat b.lon b.ts)

/-- First observed fix at/after the leg end (alight side) — `boardAnchorAt`
    mirrored, with `nextGpsFix` off the leg's LAST row as the bookend. -/
def alightAnchorAt (segs : Array ChainSeg) (obs : Array ObsRow) (lastIdx : Nat) (legEndTs : Int) :
    Option Anchor :=
  let anchorAt := fun (lat lon : Float) (ts : Int) =>
    ({ lat, lon, slopMin := max 0 (mins ts legEndTs), reachM := reachOver segs legEndTs ts } : Anchor)
  let rec scan (i : Nat) (fuel : Nat) : Option Anchor :=
    match fuel with
    | 0 => none
    | f + 1 =>
      match obs[i]? with
      | none => none
      | some o => match o.gps with
        | some g => some (anchorAt g.lat g.lon o.ts)
        | none => scan (i + 1) f
  match scan (lastIdx + 1) obs.size with
  | some a => some a
  | none => match (obs[lastIdx]?).bind (·.nextGpsFix) with
    | none => none
    | some b => some (anchorAt b.lat b.lon b.ts)

/-! ## Side candidates: which stations one end of a leg may be -/

structure SideCandidate where
  /-- The station's node on this line's track. -/
  node : ChainNode
  /-- The anchor's distance to the station (`places`), priced. -/
  anchorPenalty : Float
  /-- The node sits on one of the line's own edges, so its footprint seeds
      itself and an along-line path exists. See `admitCand`. -/
  onLine : Bool := false
  /-- The station itself (`stationPlaces`). -/
  places : Array ChainNode := #[]
  deriving Inhabited, Repr

/-- Does one of the node's own edges carry the line? -/
def nodeOnLine (g : ChainGraph) (line : String) (n : ChainNode) : Bool :=
  n.edgeIds.any fun eid => match g.edgeById.get? eid with
    | some e => e.lineMemberships.contains line
    | none => false

/-- Does the line's track reach the station's footprint: an edge carrying the
    line ending within `STATION_FOOTPRINT_M`, as the along-line search seeds?
    A complex's nodes can sit on other lines' edges while this line's track
    runs through it, so `nodeOnLine` is not enough. -/
def stationOnLine (g : ChainGraph) (line : String) (n : ChainNode) : Bool :=
  nodeOnLine g line n
    || (edgesNearIdx g.model n.lat n.lon STATION_FOOTPRINT_M).any fun i =>
      let e := g.model.edges[i]
      let near (p? : Option _) := p?.any fun p => haversineMeters n.lat n.lon p.lat p.lon ≤ STATION_FOOTPRINT_M
      e.lineMemberships.contains line && (near e.geometry.head? || near e.geometry.getLast?)

/-- A name→candidate map that remembers insertion order. Updating an existing
    name must not move it, which is what `{ st with best := … }` does here. -/
private structure ByName where
  order : Array String
  best : Std.HashMap String SideCandidate

private def byNameEmpty : ByName := ⟨#[], {}⟩

private def byNameOut (st : ByName) : Array SideCandidate :=
  st.order.filterMap (fun name => st.best.get? name)

/-- Keep the best node per station name: on the line first, then closest to
    the anchor (penalties are ≤ 0). The comparison is strict, so a tie keeps
    the first position.

    ⚠ On the line first: the node nearest the anchor can be the complex's own
    point with no edge, whose pair then fails for want of a path while a node
    of the same name on the line would have formed one. -/
private def admitCand (st : ByName) (node : ChainNode) (p : Float) (onLine : Bool := false) : ByName :=
  match node.stationName with
  | none => st
  | some name =>
    match st.best.get? name with
    | some prev =>
      let better := (onLine && !prev.onLine) || (onLine == prev.onLine && p > prev.anchorPenalty)
      if better then { st with best := st.best.insert name { node, anchorPenalty := p, onLine } } else st
    | none => { order := st.order.push name, best := st.best.insert name { node, anchorPenalty := p, onLine } }

/-- Stations on `line` admissible for one side, scored against the anchor and
    deduped by name, since one station is several OSM nodes. A missing anchor
    admits every station at 0. Trajectory-admitted stations (`extra`) join
    after the cap, so anchor-plausible ones cannot crowd them out. Three steps
    read order (dedupe, stable sort, cut); see the module docstring. -/
def sideCandidates (g : ChainGraph) (line : String) (anchor : Option Anchor)
    (extra : Array ChainNode) : Array SideCandidate :=
  let admitted := match anchor with
    | none =>
      g.nodes.foldl (fun st n =>
        match n.stationName with
        | none => st
        | some _ => if (stationLineMemberships g n).contains line then admitCand st n 0 (nodeOnLine g line n) else st)
        byNameEmpty
    | some a =>
      let radius := CAND_BASE_RADIUS_M + a.reachM
      (stationsNear g a.lat a.lon radius).foldl (fun st nd =>
        if (stationLineMemberships g nd.1).contains line then
          admitCand st nd.1 (slopZPenalty nd.2 STATION_SIGMA_M a.reachM ANCHOR_CLAMP)
            (nodeOnLine g line nd.1)
        else st) byNameEmpty
  -- The node was picked by its own distance; the station is priced by its.
  let ofStation := fun (c : SideCandidate) =>
    let places := stationPlaces g c.node
    { c with
      places
      anchorPenalty := match anchor with
        | none => 0
        | some a => slopZPenalty (placesDistM places a.lat a.lon) STATION_SIGMA_M a.reachM ANCHOR_CLAMP }
  -- Descending by penalty, stably: `mergeSort` is left-biased on `≤`, so ties
  -- keep the graph order the dedupe left them in, the reason ties at the cut
  -- are decidable.
  let sorted := (((byNameOut admitted).map ofStation).toList.mergeSort
    (fun a b => b.anchorPenalty ≤ a.anchorPenalty)).toArray
  -- `stationName.getD ""` is unreachable: every candidate here came through
  -- `admitCand`, which drops the nameless.
  let capped := (sorted.extract 0 MAX_CANDIDATES_PER_SIDE).foldl (fun st c =>
    { order := st.order.push (c.node.stationName.getD ""),
      best := st.best.insert (c.node.stationName.getD "") c }) byNameEmpty
  byNameOut (extra.foldl (fun st n =>
    match n.stationName with
    | none => st
    | some name =>
      if st.best.contains name then st
      else { order := st.order.push name
           , best := st.best.insert name (ofStation { node := n, anchorPenalty := 0, onLine := nodeOnLine g line n }) }) capped)

/-! ## Trajectory: the fixes' own vote, projected onto the line's track -/

structure TrackFix where
  ts : Int
  edge : RouteEdge
  alongM : Float
  deriving Inhabited

/-- `TRAJ_OFFLINE_MAX_M` in degrees of latitude; the slack covers the curvature
    a box test ignores. -/
private def BOX_REACH_DEG : Float := TRAJ_OFFLINE_MAX_M * 1.01 / RouteGraph.M_PER_DEG_LAT

/-- The nearest point of a line's track to a fix, and how far off it the fix is
    (m); `none` beyond `TRAJ_OFFLINE_MAX_M`. Scans the line's edges directly,
    since `edgesNearIdx` indexes vertices and misses mid-span. The strict
    comparison keeps the first edge to reach a distance, so the edges must be in
    builder order. -/
def projectFix (lineEdges : Array BoxedEdge) (ts : Int) (lat lon : Float) : Option (TrackFix × Float) :=
  -- The box test only passes over edges that cannot come within the limit.
  let limLat := BOX_REACH_DEG
  let limLon := limLat / Float.cos (lat * Verified.FloatConst.pi / 180)
  lineEdges.foldl (fun best b =>
    if lat < b.minLat - limLat || lat > b.maxLat + limLat || lon < b.minLon - limLon || lon > b.maxLon + limLon
    then best else
    -- Walk the geometry, carrying the best and an `arc` that belongs to this
    -- edge alone. Consecutive pairs by `zip`, so no index is read at all.
    let geom := b.edge.geometry.toArray
    ((geom.zip (geom.extract 1 geom.size)).foldl (fun (acc : Option (TrackFix × Float) × Float) (p, q) =>
      let segLen := haversineMeters p.lat p.lon q.lat q.lon
      let proj := Verified.Geo.WalkableRoute.projectPointToSegment ⟨lat, lon⟩ ⟨p.lat, p.lon⟩ ⟨q.lat, q.lon⟩
      let limit := match acc.1 with | some (_, d) => d | none => TRAJ_OFFLINE_MAX_M
      (if proj.distM < limit then some ({ ts, edge := b.edge, alongM := acc.2 + proj.t * segLen }, proj.distM)
       else acc.1, acc.2 + segLen)) (best, 0)).1) none

/-- Each in-leg fix's nearest point of `line`'s track, the ones off it dropped. -/
def projectFixesToLine (g : ChainGraph) (line : String) (fixes : Array InLegFix) :
    Array TrackFix :=
  let lineEdges := g.lineEdges.getD line #[]
  fixes.filterMap fun f => (projectFix lineEdges f.ts f.lat f.lon).map (·.1)

/-- Along-line distance from a projected fix to the SSSP's seed station, entering
    the fix's edge at whichever endpoint is closer. -/
def trackFixDistM (sssp : Std.HashMap String Float) (tf : TrackFix) : Option Float :=
  let len := geometryLengthM tf.edge.geometry
  let viaU := (sssp.get? tf.edge.startNode).map (· + tf.alongM)
  let viaV := (sssp.get? tf.edge.endNode).map (fun d => d + max 0 (len - tf.alongM))
  match viaU, viaV with
  | none, _ => viaV
  | some u, none => some u
  | some u, some v => some (min u v)

/-! ### The track under the ride -/

/-- What `n` minutes' summed cost weighs (`TRACK_SHARED`). -/
def sharedWeight (n : Nat) : Float :=
  if n ≤ 1 then 1 else 1 / (1 + Verified.FloatConst.natToFloat (n - 1) * TRACK_SHARED)

#guard sharedWeight 1 == 1 && sharedWeight 5 == 0.5

/-- `line`'s track against the leg's own fixes, as reported: a minute is its
    fixes' mean cost (`trackCost`) and a dark one nothing, the minutes weighed
    together by `sharedWeight`. The one term that says which line was ridden where
    several serve the stations. It is the line's and not a pair's: at the ride's
    ends he stands on a platform or walks out of the station, a street block of
    places that are neither before nor past it. -/
def trackPenalty (g : ChainGraph) (line : String) (leg : Array ObsRow) : Float :=
  let edges := g.lineEdges.getD line #[]
  let cost := fun (f : Verified.Hsmm.Observation.ReportedFix) =>
    let accM := f.accuracyM.getD FIX_ACCURACY_M
    match projectFix edges f.ts f.lat f.lon with
    | some (_, offM) => trackCost offM accM
    | none => strayCost accM
  let (total, n) := leg.foldl (fun ((sum, n) : Float × Nat) o => match o.reported with
    | [] => (sum, n)
    | fs => (sum + fs.foldl (fun s f => s + cost f) 0
        / Verified.FloatConst.natToFloat fs.length, n + 1)) (0, 0)
  0 - sharedWeight n * total

/-- Fit the on-track fixes' along-line distances to a candidate over time, and
    score how far from it the fit lands at the leg boundary. `none` = the fixes
    cannot support a fit (too few, too clustered, boundary too dark), and the
    term then asserts nothing rather than asserting zero. -/
def trajectoryPenalty (trackFixes : Array TrackFix) (sssp : Std.HashMap String Float)
    (legStartTs legEndTs : Int) (side : Side) : Option Float :=
  let acc := trackFixes.foldl
    (fun (st : Array (Float × Float) × Option Int × Option Int) tf =>
      match trackFixDistM sssp tf with
      | none => st
      | some d =>
        (st.1.push (mins tf.ts legStartTs, d),
         some (match st.2.1 with | none => tf.ts | some x => min x tf.ts),
         some (match st.2.2 with | none => tf.ts | some x => max x tf.ts)))
    (#[], none, none)
  let pts := acc.1
  if pts.size < TRAJ_MIN_FIXES then none
  else match acc.2.1, acc.2.2 with
    | some firstTs, some lastTs =>
      if mins lastTs firstTs < TRAJ_MIN_SPAN_MIN then none
      else if side == Side.alight && mins legEndTs lastTs > TRAJ_MAX_EXTRAP_MIN then none
      else if side == Side.board && mins firstTs legStartTs > TRAJ_MAX_EXTRAP_MIN then none
      else
        let fit := theilSen pts
        let targetT := match side with
          | .alight => mins legEndTs legStartTs
          | .board => 0
        let predictedM := fit.v * targetT + fit.c
        let sigma := max TRAJ_SIGMA_BASE_M (TRAJ_MAD_SCALE * fit.madM)
        let z := Float.abs predictedM / sigma
        some (max TRAJ_CLAMP (-0.5 * z * z))
    -- Unreachable: `pts.size ≥ TRAJ_MIN_FIXES` means both were set. Kept total
    -- rather than `!`-indexed, so the impossible case cannot panic in prod.
    | _, _ => none

/-- Stations admissible for one side from the trajectory alone: reachable along
    the line from a near-boundary on-track fix within the remaining ride time.
    This admits the true station when the anchor fix is kilometres wrong. -/
def trajectoryAdmits (g : ChainGraph) (line : String) (trackFixes : Array TrackFix)
    (legStartTs legEndTs : Int) (side : Side) : Array ChainNode :=
  (trackFixes.foldl (fun (acc : Array ChainNode × Std.HashSet String) tf =>
    let boundaryMin := match side with
      | .alight => mins legEndTs tf.ts
      | .board => mins tf.ts legStartTs
    if boundaryMin < 0 || boundaryMin > TRAJ_ADMIT_WINDOW_MIN then acc
    else
      let len := geometryLengthM tf.edge.geometry
      let endSeed := max 0 (len - tf.alongM)
      -- `Map.set` semantics: the start seed goes in first, and the end seed
      -- replaces it only when lower and only when it is the same key.
      let seeds : Array (String × Float) :=
        if tf.edge.endNode == tf.edge.startNode then
          #[(tf.edge.startNode, min tf.alongM endSeed)]
        else #[(tf.edge.startNode, tf.alongM), (tf.edge.endNode, endSeed)]
      let reachM := boundaryMin * TRAJ_ADMIT_SPEED_M_PER_MIN + CAND_BASE_RADIUS_M
      (lineSssp g line seeds).foldl (fun acc (id, d) =>
        if d > reachM then acc
        else match g.nodeById.get? id with
          | none => acc
          | some node => match node.stationName with
            | none => acc
            | some name =>
              if !(stationLineMemberships g node).contains line then acc
              else if acc.2.contains name then acc
              else (acc.1.push node, acc.2.insert name)) acc)
    (#[], {})).1

/-! ## The resolver: pair Viterbi over the chain, then the emission gates -/

/-- One side of one candidate pair, with its four independent penalty channels
    kept SEPARATE — `legScore` sums them, but the emission gates read
    `anchorPen`, `trajPen` and `dwellPen` individually. -/
structure SideEval where
  node : ChainNode
  anchorPen : Float
  dwellPen : Float
  /-- `none` = the fixes cannot support a fit, which asserts nothing. Not the
      same as `some 0`, and the plausibility gate depends on the difference. -/
  trajPen : Option Float
  servedPen : Float
  /-- Where the ride starts (board) or ends (alight) for this station: the
      leg's boundary, or past a wait there (`waitBound`). -/
  effTs : Int := 0
  /-- The station itself (`stationPlaces`). -/
  places : Array ChainNode := #[]
  deriving Inhabited, Repr

structure PairCandidate where
  board : SideEval
  alight : SideEval
  legScore : Float
  /-- The line this pair rides. A leg carries pairs on its decoded line and,
      when the caller offers alternatives, on every other line that connects
      a board candidate to an alight candidate. -/
  line : String := ""
  /-- The duration, pass and track terms, kept apart for the debug arm
      (`legScore` already sums them). -/
  durPen : Float := 0
  passPen : Float := 0
  trackPen : Float := 0
  deriving Inhabited, Repr

/-- One side's admitted candidates for one line, for the chain debug: the
    station name, the node the per-name dedupe kept, and its anchor penalty.
    A candidate here that forms no pair was dropped by the pair filters
    (same name, no along-line path, or a path under `MIN_PATH_M`). -/
structure SideDebug where
  line : String
  side : String
  name : String
  nodeId : String
  anchorPen : Float
  deriving Inhabited, Repr

/-- A ride on `line` between stations no pair holds: its fixes against the
    line's rails, both ends and the timing at their worst. It keeps the decoder's
    line in the comparison, or a line that fits worse would stand unopposed. -/
private def placeless (line : String) (startTs endTs : Int) (trackPen : Float) : PairCandidate :=
  let side : SideEval :=
    { node := { id := "", lat := 0, lon := 0, stationName := none, edgeIds := [] }
    , anchorPen := ANCHOR_CLAMP, dwellPen := 0, trajPen := none, servedPen := 0 }
  { board := { side with effTs := startTs }, alight := { side with effTs := endTs }
  , line, durPen := DURATION_CLAMP, trackPen, legScore := 2 * ANCHOR_CLAMP + DURATION_CLAMP + trackPen }

structure ChainLeg where
  segIndex : Nat
  startTs : Int
  endTs : Int
  pairs : Array PairCandidate
  /-- The decoded line's rails against the ride's fixes (`trackPenalty`). -/
  trackPen : Float := 0
  /-- The line the decoder labelled this leg with. -/
  decodedLine : String := ""
  /-- Every admitted candidate per line and side (debug only; read by nothing
      that decides). -/
  sides : Array SideDebug := #[]
  /-- The journey's own pair (`ChainSeg`): the stations a side falls back to
      when the chain cannot separate or hold it. -/
  journeyBoard : Option String := none
  journeyAlight : Option String := none
  deriving Inhabited, Repr

structure ResolvedStations where
  board : Option String
  alight : Option String
  /-- `some l` when the chain gives the leg another line (`settledLine`); `none`
      keeps the decoder's. -/
  line : Option String := none
  /-- The ride's own start (end) when the chain found a wait at the board
      (alight) station (`waitBound`): the leg before it is the wait, a stay at
      the station. `none` when the ride fills its leg. -/
  boardTs : Option Int := none
  alightTs : Option Int := none
  deriving Inhabited, Repr, BEq

private def NEG_INF : Float := -1.0 / 0.0

/-- No served-station penalty. -/
private def SERVED_FREE : Float := 0

/-- A wait at a station at the leg's edge: the in-leg fixes from the start
    (board) or to the end (alight) all within `STATION_PASS_M` of it. The ride
    leaves (reaches) the station at the run's last (first) fix, not at a leg
    boundary that may sit in the dark. Only distinct positions count, since a
    re-reported position is the last one held underground. -/
def waitBound (fixes : Array InLegFix) (places : Array ChainNode) (side : Side) : Option Int :=
  let isNear := fun (f : InLegFix) => placesDistM places f.lat f.lon ≤ STATION_PASS_M
  -- The run in time order, then its fixes that moved from the one before.
  let run := match side with
    | .board => fixes.toList.takeWhile isNear
    | .alight => (fixes.toList.reverse.takeWhile isNear).reverse
  let distinct := (run.zip (none :: run.map some)).filterMap fun (f, prev) =>
    match prev with
    | some p => if p.lat == f.lat && p.lon == f.lon then none else some f
    | none => some f
  if distinct.length < 2 then none
  else match side with
    | .board => distinct.getLast?.map (·.ts)
    | .alight => distinct.head?.map (·.ts)

-- A station, and fixes 50 m off it (0.00045° of latitude) and a kilometre off.
private def waitStn : ChainNode := { id := "w", lat := 51.53, lon := -0.12, stationName := some "W", edgeIds := [] }
private def atW (t : Int) (dLat : Float) : InLegFix := ⟨t, 51.53045 + dLat, -0.12⟩
private def awayW (t : Int) : InLegFix := ⟨t, 51.54, -0.12⟩
-- Standing at the station, then the ride: it leaves at the last fix there.
#guard waitBound #[atW 100 0, atW 130 0.0001, awayW 200] #[waitStn] .board == some 130
-- The mirror at the end.
#guard waitBound #[awayW 100, atW 160 0, atW 190 0.0001] #[waitStn] .alight == some 160
-- One position re-reported (held underground) is no wait.
#guard waitBound #[atW 100 0, atW 130 0, atW 160 0, awayW 200] #[waitStn] .board == none
-- The leg seen elsewhere first: no wait at its start.
#guard waitBound #[awayW 100, atW 130 0, atW 160 0.0001] #[waitStn] .board == none

/-- Score one side of one leg. The four channels stay separate; see `SideEval`. -/
private def evalSide (served : Option (Std.HashSet String))
    (stoodFixes : Array InLegFix) (trackFixes : Array TrackFix) (legStartTs legEndTs : Int)
    (c : SideCandidate) (reach : Reach) (side : Side) : SideEval :=
  -- Past a wait at the station, the ride's own start (end), and the track
  -- fixes without the wait's.
  let wait := waitBound stoodFixes c.places side
  let startTs := if side == .board then wait.getD legStartTs else legStartTs
  let endTs := if side == .alight then wait.getD legEndTs else legEndTs
  let ride := trackFixes.filter fun tf => decide (tf.ts ≥ startTs) && decide (tf.ts ≤ endTs)
  { node := c.node
    places := c.places
    anchorPen := c.anchorPenalty
    dwellPen := terminalDwellPenalty stoodFixes c.places startTs endTs side
    effTs := if side == .board then startTs else endTs
    trajPen :=
      if ride.isEmpty then none
      else trajectoryPenalty ride reach.dist startTs endTs side
    -- Served by name (`stationNameServed`, which sees through the National
    -- Rail "London " prefix), not by proximity to a served node: proximity
    -- took the scoreboard's stations from 15 to 5.
    servedPen := match served, c.node.stationName with
      | some sv, some nm => if stationNameServed sv nm then SERVED_FREE else NOT_SERVED_PENALTY
      | _, _ => SERVED_FREE }

/-- Build one resolvable leg: its candidates on both sides, and the cross product
    of pairs that survive the same-station and minimum-path filters. -/
private def buildLegOn (g : ChainGraph) (obs : Array ObsRow) (served : Option (Std.HashSet String))
    (callsBetween : String → String → Option (Array Verified.Hsmm.ServedStations.RailStop))
    (segs : Array ChainSeg) (segIndex : Nat) (seg : ChainSeg) (line : String)
    (firstIdx lastIdx : Nat) : ChainLeg :=
  let prev := if segIndex == 0 then none else segs[segIndex - 1]?
  let next := segs[segIndex + 1]?
  let bAnchor := boardAnchorAt segs obs firstIdx seg.startTs
  let aAnchor := alightAnchorAt segs obs lastIdx seg.endTs
  -- A boundary is observed when a fresh fix sits at it or the segment beside it
  -- carries evidence (a walk or a stay). Against a ride, unknown or nothing it
  -- is unobserved, which widens the duration term.
  let evidenced := fun (s : Option ChainSeg) => match s with
    | some s => s.mode == "walking" || s.mode == "stationary" || s.mode == "cycling"
    | none => false
  let sideObserved := fun (a : Option Anchor) (neighbour : Option ChainSeg) => match a with
    | some a => a.slopMin ≤ BOUNDARY_UNOBSERVED_MIN || evidenced neighbour
    | none => evidenced neighbour
  let boundaryUnobserved := !(sideObserved bAnchor prev && sideObserved aAnchor next)
  let inLegFixes : Array InLegFix :=
    (List.range (lastIdx + 1 - firstIdx)).foldl (fun acc k =>
      match obs[firstIdx + k]? with
      | none => acc
      | some o => match o.gps with
        | none => acc
        | some gp => acc.push ⟨o.ts, gp.lat, gp.lon⟩) #[]
  let stoodFixes := (obs.extract firstIdx (lastIdx + 1)).filterMap stoodAt
  let trackFixes := projectFixesToLine g line inLegFixes
  let trackPen := trackPenalty g line (obs.extract firstIdx (lastIdx + 1))
  let moving : Array (Option (Float × Float × Float)) :=
    (List.range (lastIdx + 1 - firstIdx)).foldl (fun acc k =>
      acc.push ((obs[firstIdx + k]?).bind fun o => o.gps.map fun gp => (gp.lat, gp.lon, gp.speedKmh))) #[]
  -- The journey's own stations are always weighed, however far off or many the anchor's are.
  let journeys := fun (name? : Option String) =>
    ((name?.bind fun n => g.nodesNamed.get? n).getD #[]).filter (nodeOnLine g line ·)
  let boards := sideCandidates g line bAnchor
    (trajectoryAdmits g line trackFixes seg.startTs seg.endTs .board ++ journeys seg.journeyBoard)
  let alights := sideCandidates g line aAnchor
    (trajectoryAdmits g line trackFixes seg.startTs seg.endTs .alight ++ journeys seg.journeyAlight)
  let ev := evalSide served stoodFixes trackFixes seg.startTs seg.endTs
  let evals := fun (cs : Array SideCandidate) (side : Side) => cs.map fun c =>
    let reach := reachOn g line c.node
    (ev c reach side, reach)
  let boardEvals := evals boards .board
  let alightEvals := evals alights .alight
  -- The cross product in board-major order, which is the order the argmax below
  -- breaks its ties in — the fourth consumer of candidate order in this module.
  let pairs := boardEvals.foldl (fun acc (b, bReach) =>
    alightEvals.foldl (fun acc (a, aReach) =>
      if b.node.stationName == a.node.stationName then acc
      else match bReach.pathTo aReach with
        | none => acc
        | some pathM =>
          if pathM < MIN_PATH_M then acc
          else
            let calls := match b.node.stationName, a.node.stationName with
              | some bn, some an => callsBetween bn an
              | _, _ => none
            -- The line serves both stations, and none of its services both: a
            -- change of train, not a ride (the Northern's two branches).
            let apart := calls.isNone && match served, b.node.stationName, a.node.stationName with
              | some sv, some bn, some an => stationNameServed sv bn && stationNameServed sv an
              | _, _, _ => false
            if apart then acc else
            -- The ride between the two stations' own boundaries.
            let durPen := durationPenalty line (mins a.effTs b.effTs) pathM boundaryUnobserved
              (calls.map (·.size))
            let passPen := (calls.map (passPenalty moving)).getD 0
            acc.push
            { board := b, alight := a, line, durPen, passPen, trackPen
              legScore := b.anchorPen + b.dwellPen + (b.trajPen.getD 0) + b.servedPen
                + a.anchorPen + a.dwellPen + (a.trajPen.getD 0) + a.servedPen
                + durPen + passPen + trackPen }) acc) #[]
  -- The journey's pair, where the chain's candidates hold it: the pairs naming
  -- its board and its alight, each side where the journey has one. Candidates
  -- holding neither leave the field as it was — a floor, not a veto.
  let keep := fun (p : PairCandidate) =>
    (match seg.journeyBoard with | some b => p.board.node.stationName == some b | none => true)
    && (match seg.journeyAlight with | some a => p.alight.node.stationName == some a | none => true)
  let pairs := if (seg.journeyBoard.isSome || seg.journeyAlight.isSome) && pairs.any keep
    then pairs.filter keep else pairs
  let sideDbg := fun (tag : String) (cs : Array SideCandidate) => cs.map fun c =>
    ({ line, side := tag, name := c.node.stationName.getD "", nodeId := c.node.id,
       anchorPen := c.anchorPenalty } : SideDebug)
  { segIndex, startTs := seg.startTs, endTs := seg.endTs, pairs, trackPen, decodedLine := line,
    sides := sideDbg "board" boards ++ sideDbg "alight" alights,
    journeyBoard := seg.journeyBoard, journeyAlight := seg.journeyAlight }

/-- `buildLegOn` for the decoded line, then for each alternative in order — the
    decoded line's pairs FIRST, so the first-wins argmax keeps it on a tie. -/
private def buildLeg (g : ChainGraph) (obs : Array ObsRow)
    (servedFor : String → Option (Std.HashSet String))
    (stopsFor : String → String → String → Option (Array Verified.Hsmm.ServedStations.RailStop))
    (segs : Array ChainSeg) (segIndex : Nat) (seg : ChainSeg)
    (line : String) (altLines : List String) (firstIdx lastIdx : Nat) : ChainLeg :=
  let own := buildLegOn g obs (servedFor line) (stopsFor line) segs segIndex seg line firstIdx lastIdx
  -- A ride the journey paired keeps its line: the alternatives are not weighed.
  let altLines := if seg.journeyBoard.isSome || seg.journeyAlight.isSome then [] else altLines
  let leg := altLines.foldl (fun leg alt =>
    if alt == line then leg
    else
      let other := buildLegOn g obs (servedFor alt) (stopsFor alt) segs segIndex seg alt firstIdx lastIdx
      { leg with pairs := leg.pairs ++ other.pairs, sides := leg.sides ++ other.sides }) own
  if own.pairs.isEmpty && !leg.pairs.isEmpty
  then { leg with pairs := #[placeless line seg.startTs seg.endTs own.trackPen] ++ leg.pairs } else leg

/-- Forward Viterbi over pairs. `best = 0` at the chain head is not a neutral
    element standing in for an empty max: it is the initialisation, and it
    differs from `NEG_INF` exactly when a leg opens a chain. -/
private def forwardPass (chain : Array ChainLeg) : Array (Array Float) :=
  chain.foldl (fun acc leg =>
    let row := match acc.back?, chain[acc.size - 1]? with
      | some prevRow, some prevLeg =>
        let gapMin := mins leg.startTs prevLeg.endTs
        leg.pairs.map (fun p =>
          p.legScore + (List.range prevRow.size).foldl (fun b q =>
            -- The row and the pairs are one length by construction (`map`).
            match prevRow[q]?, prevLeg.pairs[q]? with
            | some r, some pp =>
              let via := r + chainPenalty pp.alight.node p.board.node gapMin
              if via > b then via else b
            | _, _ => b) NEG_INF)
      | _, _ => leg.pairs.map (fun p => p.legScore)
    acc.push row) #[]

/-- Backward Viterbi — `forwardPass` mirrored, built right to left then flipped
    so the result indexes the same way. -/
private def backwardPass (chain : Array ChainLeg) : Array (Array Float) :=
  let rev := (List.finRange chain.size).foldl (fun acc (k : Fin chain.size) =>
    let i := chain.size - 1 - k.val
    have hi : chain.size - 1 - k.val < chain.size := by omega
    let leg := chain[chain.size - 1 - k.val]
    let row := match acc.back?, chain[i + 1]? with
      | some nextRow, some nextLeg =>
        let gapMin := mins nextLeg.startTs leg.endTs
        leg.pairs.map (fun p =>
          p.legScore + (List.range nextRow.size).foldl (fun b q =>
            match nextRow[q]?, nextLeg.pairs[q]? with
            | some r, some np =>
              let via := r + chainPenalty p.alight.node np.board.node gapMin
              if via > b then via else b
            | _, _ => b) NEG_INF)
      | _, _ => leg.pairs.map (fun p => p.legScore)
    acc.push row) #[]
  rev.reverse

/-- A side emits only when every alternative station trails by `MARGIN_NATS`,
    some channel (anchor plausibility or strong trajectory support) supports
    the winner, the winner is not terminal-dwell-disqualified, and the line
    calls there: a ride cut short by a dark stretch ends beside whatever station
    the train was passing, and the Metropolitan passes Dollis Hill. -/
private def sidePlausible (s : SideEval) : Bool :=
  (s.anchorPen > ABS_ANCHOR_FLOOR || (match s.trajPen with
    | some t => t > TRAJ_SUPPORT_FLOOR
    | none => false))
  && s.dwellPen > DWELL_DISQUALIFY
  && s.servedPen == SERVED_FREE

/-- Does `other` stand against `best` as the ride's station? Not under a second
    name for the same place that the line does not call at: the Underground's
    King's Cross St Pancras is the railway's London St Pancras. -/
private def standsAgainst (other best : SideEval) : Bool :=
  other.node.stationName != best.node.stationName
    && !(best.servedPen == SERVED_FREE && other.servedPen != SERVED_FREE
      && placesDistM best.places other.node.lat other.node.lon ≤ SAME_STATION_M)

private def sideAt (name : String) (lon servedPen : Float) : SideEval :=
  let node : ChainNode := ⟨name, 51.5, lon, some name, []⟩
  { node, places := #[node], anchorPen := 0, dwellPen := 0, trajPen := none, servedPen }
-- 70 m apart and the line passes the second: one place. It calls at both, or
-- they are 700 m apart: two.
#guard !standsAgainst (sideAt "Alpha Central" 0.001 NOT_SERVED_PENALTY) (sideAt "Alpha" 0 SERVED_FREE)
#guard standsAgainst (sideAt "Alpha Central" 0.001 SERVED_FREE) (sideAt "Alpha" 0 SERVED_FREE)
#guard standsAgainst (sideAt "Bravo" 0.01 NOT_SERVED_PENALTY) (sideAt "Alpha" 0 SERVED_FREE)

/-- The stations of one leg, all its pairs on one line, given their
    max-marginals. -/
private def emitLeg (leg : ChainLeg) (through : Array Float) : ResolvedStations :=
  match leg.pairs[0]? with
  | none => { board := none, alight := none }
  | some p0 =>
    -- First-wins argmax (strict `>`), so the cross product's board-major order
    -- decides a tie.
    let bestP := (List.range through.size).foldl (fun b p =>
      match through[p]?, through[b]? with
      | some tp, some tb => if tp > tb then p else b
      | _, _ => b) 0
    let best := leg.pairs[bestP]?.getD p0
    -- `through` has one entry per pair by construction; a pair without one
    -- (unreachable) takes no part in the alternatives.
    let bestAlt := (List.finRange leg.pairs.size).foldl (fun (acc : Float × Float) (p : Fin leg.pairs.size) =>
      let pr := leg.pairs[p]
      match through[p.val]? with
      | none => acc
      | some t =>
      ( if t > acc.1 && standsAgainst pr.board best.board then t else acc.1
      , if t > acc.2 && standsAgainst pr.alight best.alight then t else acc.2 ))
      (NEG_INF, NEG_INF)
    let clears (alt : Float) := alt == NEG_INF ||
      (match through[bestP]? with | some tb => tb - alt ≥ MARGIN_NATS | none => false)
    let board := if clears bestAlt.1 && sidePlausible best.board then best.board.node.stationName else none
    let alight := if clears bestAlt.2 && sidePlausible best.alight then best.alight.node.stationName else none
    -- The journey's pair fills a side the chain cannot separate or hold; the
    -- chain's own reading stands where it has one.
    let board := match board, leg.journeyBoard with | none, some b => some b | b, _ => b
    let alight := match alight, leg.journeyAlight with | none, some a => some a | a, _ => a
    let boardTs := if board == best.board.node.stationName && best.board.effTs > leg.startTs then some best.board.effTs else none
    let alightTs := if alight == best.alight.node.stationName && best.alight.effTs < leg.endTs then some best.alight.effTs else none
    { board, alight, boardTs, alightTs }

/-- The legs as chains: consecutive ones, broken by a leg with no valid pair
    (its neighbours must not hand over across an opaque ride) or a gap past
    `CHAIN_GAP_MAX_S`. -/
private def linkLegs (legs : Array ChainLeg) : Array (Array ChainLeg) :=
  let st := legs.foldl (fun (st : Array (Array ChainLeg) × Array ChainLeg) leg =>
      let breaks := leg.pairs.isEmpty || (match st.2.back? with
        | none => false
        | some prev => leg.startTs - prev.endTs > CHAIN_GAP_MAX_S)
      let st := if breaks && !st.2.isEmpty then (st.1.push st.2, #[]) else st
      if leg.pairs.isEmpty then st else (st.1, st.2.push leg)) (#[], #[])
  if st.2.isEmpty then st.1 else st.1.push st.2

/-- The day's resolvable legs, each with its pairs on every line offered. -/
private def legsOf (g : ChainGraph) (segs : Array ChainSeg) (obs : Array ObsRow)
    (railStopRelations : Option (Array RailStopRelation))
    (altLines : List String := []) : Array ChainLeg :=
  if obs.isEmpty then #[] else
  -- Later duplicates win, as `Map.set` does.
  let idxByTs : Std.HashMap Int Nat :=
    (obs.foldl (fun (acc : Std.HashMap Int Nat × Nat) o => (acc.1.insert o.ts acc.2, acc.2 + 1)) ({}, 0)).1
  let servedFor := fun (line : String) =>
    match railStopRelations with
    | none => none
    | some rels => servedStationSet rels line
  let stopsFor := fun (line a b : String) =>
    match railStopRelations with
    | none => none
    | some rels => Verified.Hsmm.ServedStations.intermediateCalls rels line a b
  (segs.foldl (fun (acc : Array ChainLeg × Nat) seg =>
    let i := acc.2
    let skip := (acc.1, i + 1)
    if seg.mode != "train" then skip
    else match seg.lineName with
      | none => skip
      | some line =>
        if Verified.Hsmm.Emissions.isPlaceholderLine line then skip
        else match idxByTs.get? seg.startTs, idxByTs.get? (seg.endTs - 60) with
          | some firstIdx, some lastIdx =>
            (acc.1.push (buildLeg g obs servedFor stopsFor segs i seg line altLines firstIdx lastIdx), i + 1)
          | _, _ => skip) (#[], 0)).1

/-- Each leg of a chain with the best chain total through each of its pairs. -/
private def marginals (chain : Array ChainLeg) : Array (ChainLeg × Array Float) :=
  let fwd := forwardPass chain
  let bwd := backwardPass chain
  chain.mapIdx fun i leg =>
    -- Both passes count the pair's own score.
    (leg, leg.pairs.mapIdx fun p pr =>
      ((fwd[i]?.bind (·[p]?)).getD 0) + ((bwd[i]?.bind (·[p]?)).getD 0) - pr.legScore)

/-- The decoder's line with its prior (`DECODED_LINE_NATS`). -/
private def favourDecoded (leg : ChainLeg) : ChainLeg :=
  { leg with pairs := leg.pairs.map fun p =>
      if p.line == leg.decodedLine then { p with legScore := p.legScore + DECODED_LINE_NATS } else p }

/-- Every resolvable leg with its max-marginals over the pairs on every line, in
    segment order: what the lines are chosen from, and what the debug arm prints. -/
def chainMarginals (g : ChainGraph) (segs : Array ChainSeg) (obs : Array ObsRow)
    (railStopRelations : Option (Array RailStopRelation))
    (altLines : List String := []) : Array (ChainLeg × Array Float) :=
  (linkLegs ((legsOf g segs obs railStopRelations altLines).map favourDecoded)).flatMap marginals

/-- The line of a leg: that of its best pair, the decoder's with its prior in it.
    Another line must beat every third one by `MARGIN_NATS` besides, or it is not
    known which. The stations have no say: his fixes can lie on a line's rails
    where its next stations fit as well. -/
private def settledLine (leg : ChainLeg) (through : Array Float) : String :=
  let best : Std.HashMap String Float := (leg.pairs.zip through).foldl (fun m (p, t) =>
    m.alter p.line fun o => some (match o with | some tb => max tb t | none => t)) {}
  let (line, t) := best.fold (fun acc l t => if t > acc.2 then (l, t) else acc)
    (leg.decodedLine, best.getD leg.decodedLine NEG_INF)
  let rival := best.fold (fun acc l t => if l == line || l == leg.decodedLine then acc else max acc t) NEG_INF
  if rival == NEG_INF || t - rival ≥ MARGIN_NATS then line else leg.decodedLine

/-- `log Σ exp` over `xs`; `NEG_INF` when empty or all `NEG_INF`. -/
private def lse (xs : List Float) : Float :=
  let m := xs.foldl (fun a x => if x > a then x else a) NEG_INF
  if m == NEG_INF then NEG_INF
  else m + Float.log (xs.foldl (fun a x => a + Float.exp (x - m)) 0)

/-- `forwardPass` with log-sum-exp for max: per pair, the log of the summed
    weight of every chain prefix ending in it. -/
private def forwardSum (chain : Array ChainLeg) : Array (Array Float) :=
  chain.foldl (fun acc leg =>
    let row := match acc.back?, chain[acc.size - 1]? with
      | some prevRow, some prevLeg =>
        let gapMin := mins leg.startTs prevLeg.endTs
        leg.pairs.map (fun p =>
          p.legScore + lse ((List.range prevRow.size).filterMap fun q =>
            match prevRow[q]?, prevLeg.pairs[q]? with
            | some r, some pp => some (r + chainPenalty pp.alight.node p.board.node gapMin)
            | _, _ => none))
      | _, _ => leg.pairs.map (fun p => p.legScore)
    acc.push row) #[]

/-- `backwardPass` with log-sum-exp for max. -/
private def backwardSum (chain : Array ChainLeg) : Array (Array Float) :=
  let rev := (List.finRange chain.size).foldl (fun acc (k : Fin chain.size) =>
    let i := chain.size - 1 - k.val
    have hi : chain.size - 1 - k.val < chain.size := by omega
    let leg := chain[chain.size - 1 - k.val]
    let row := match acc.back?, chain[i + 1]? with
      | some nextRow, some nextLeg =>
        let gapMin := mins nextLeg.startTs leg.endTs
        leg.pairs.map (fun p =>
          p.legScore + lse ((List.range nextRow.size).filterMap fun q =>
            match nextRow[q]?, nextLeg.pairs[q]? with
            | some r, some np => some (r + chainPenalty p.alight.node np.board.node gapMin)
            | _, _ => none))
      | _, _ => leg.pairs.map (fun p => p.legScore)
    acc.push row) #[]
  rev.reverse

/-- Each leg's pairs with their posterior under the chain (scores as
    log-weights, summed over chains through the pair, normalised). An
    instrument: nothing emits from it yet. -/
def chainPosteriors (g : ChainGraph) (segs : Array ChainSeg) (obs : Array ObsRow)
    (railStopRelations : Option (Array RailStopRelation))
    (altLines : List String := []) : Array (ChainLeg × Array Float) :=
  (linkLegs ((legsOf g segs obs railStopRelations altLines).map favourDecoded)).flatMap fun chain =>
    let fwd := forwardSum chain
    let bwd := backwardSum chain
    let logZ := lse ((fwd.back?.getD #[]).toList)
    chain.mapIdx fun i leg => (leg, leg.pairs.mapIdx fun p pr =>
      let f := (fwd[i]?.bind (·[p]?)).getD NEG_INF
      let b := (bwd[i]?.bind (·[p]?)).getD NEG_INF
      Float.exp (f + b - pr.legScore - logZ))

/--
Resolve stations for every named-line train leg in `segs`: segment index →
pair, in order. An unconfident side is `none`; a leg with neither is absent.

`altLines` are lines a leg may be re-lined to. The decoder picks a line minute by
minute; the chain weighs the rides' timing, ends, track and transfers. The lines
of a chain's legs are picked together, each that leaves the decoder's charged
(`favourDecoded`): asked leg by leg, a chain that changed two was charged for one.
The stations are then read with every line settled.
Empty means the decoded line.
-/
def resolveStationChain (g : ChainGraph) (segs : Array ChainSeg) (obs : Array ObsRow)
    (railStopRelations : Option (Array RailStopRelation))
    (altLines : List String := []) : Array (Nat × ResolvedStations) :=
  let legs := legsOf g segs obs railStopRelations altLines
  let lines : Std.HashMap Nat String :=
    ((linkLegs (legs.map favourDecoded)).flatMap marginals).foldl (fun m (leg, through) =>
      m.insert leg.segIndex (settledLine leg through)) {}
  let settled := legs.map fun leg =>
    { leg with pairs := leg.pairs.filter fun p =>
        p.line == lines.getD leg.segIndex leg.decodedLine && p.board.node.stationName.isSome }
  ((linkLegs settled).flatMap marginals).filterMap fun (leg, through) =>
    let line := (lines.get? leg.segIndex).filter (· != leg.decodedLine)
    let r := { emitLeg leg through with line }
    if r.board.isNone && r.alight.isNone && line.isNone then none else some (leg.segIndex, r)

/-! ## Guards: a synthetic line

Five stations west to east at lat 51.5, built through the real
`RouteGraph.buildWireGraph`. Node coordinates are the 5-decimal `nodeKey` parsed back
(`0.02165`); edge geometry is full precision (`0.021645543464882695`). -/

/-- Edge geometry longitudes — full precision, as the WKT carried them. -/
private def LONS : Array Float :=
  #[0, 0.021645543464882695, 0.04329108692976539, 0.06493663039464809, 0.08658217385953078]

/-- Node keys: the same coordinates at `nodeKey`'s five decimals. Kept as
    literals rather than derived, because deriving them would put `toFixed` in
    Lean, which is the boundary left shell-side. -/
private def KEYS : Array String :=
  #["51.50000,0.00000", "51.50000,0.02165", "51.50000,0.04329", "51.50000,0.06494", "51.50000,0.08658"]

private def edgeOf (i : Nat) : RouteEdge :=
  { id := s!"way:{1000 + i}"
    geometry := [⟨51.5, LONS[i]!⟩, ⟨51.5, LONS[i + 1]!⟩]
    lineMemberships := ["Test Line"]
    startNode := KEYS[i]!
    endNode := KEYS[i + 1]! }

private def testEdges : Array RouteEdge := #[edgeOf 0, edgeOf 1, edgeOf 2, edgeOf 3]

private def testNodes : Array ChainNode :=
  #[⟨KEYS[0]!, 51.5, 0, some "Alpha", ["way:1000"]⟩,
    ⟨KEYS[1]!, 51.5, 0.02165, some "Bravo", ["way:1000", "way:1001"]⟩,
    ⟨KEYS[2]!, 51.5, 0.04329, some "Charlie", ["way:1001", "way:1002"]⟩,
    ⟨KEYS[3]!, 51.5, 0.06494, some "Delta", ["way:1002", "way:1003"]⟩,
    ⟨KEYS[4]!, 51.5, 0.08658, some "Echo", ["way:1003"]⟩]

private def testGraph : ChainGraph := mkChainGraph testEdges testNodes

private def station (name : String) : ChainNode :=
  (testNodes.find? (fun n => n.stationName == some name)).getD default

/-- Reference values are ranges: pinning a Float to its printed decimals
    would pin the rendering. -/
private def within (x lo hi : Float) : Bool := x > lo && x < hi

private def edge0Len : Float := geometryLengthM testEdges[0]!.geometry

private def pathBetween (a b : String) : Option Float :=
  linePathMeters testGraph "Test Line" (station a) (station b)

-- The reference reports every edge at 1498.314672649 m.
#guard within edge0Len 1498.3146726 1498.3146727

-- Every station reads the line, so no candidate is excluded for membership.
#guard testNodes.all (fun n => stationLineMemberships testGraph n == ["Test Line"])

-- Adjacent stations are one edge apart, Alpha→Delta three. Pinned against the
-- reference edge length rather than against a second computation of it.
#guard (pathBetween "Alpha" "Bravo").any (within · 1498.3146726 1498.3146727)
#guard (pathBetween "Alpha" "Delta").any (within · 4494.9440179 4494.9440180)

-- Not exactly symmetric: the four edges differ in their last bits, so summing
-- west to east and east to west lands a ULP apart. Hence a window, not
-- `pathBetween a b == pathBetween b a`.
#guard (pathBetween "Alpha" "Echo").any (within · 5993.2586905 5993.2586907)
#guard (pathBetween "Echo" "Alpha").any (within · 5993.2586905 5993.2586907)

-- A station against itself shares a footprint node, so the path is 0 — the arm
-- that makes MIN_PATH_M reject a self-pair rather than divide by it.
#guard pathBetween "Charlie" "Charlie" == some 0

-- No edge carries a line by this name, so nothing is reachable. This is the
-- connectivity constraint doing its job, not an error path.
#guard linePathMeters testGraph "Absent Line" (station "Alpha") (station "Echo") == none

-- `stationsNear` returns graph order, not distance order: from beside Charlie,
-- Bravo, Charlie and Delta come west to east.
#guard
  (stationsNear testGraph 51.5 0.04329 1600.0).map (fun p => p.1.stationName)
    == #[some "Bravo", some "Charlie", some "Delta"]

-- The radius is inclusive and measured from the node's rounded coordinates.
#guard (stationsNear testGraph 51.5 0 1.0).size == 1
#guard (stationsNear testGraph 51.5 0 0.0).size == 1

/-! ## End-to-end guards: `resolveStationChain` against eleven reference outcomes

They pin the anchors, candidates and scoring terms, all private. The inputs are
pasted reference rows rather than re-derived, since a slip in the float
`lonAt` would still pass. Timestamps are minute offsets from `T0`.
-/

private def T0 : Int := 1750000000

/-- A row carrying only what the resolver reads. Every case leaves both bookends
    `none`; the harness sets them per case precisely so one cannot appear by
    accident and hand a case the anchor it meant to withhold. -/
private def seenAt (o : ObsRow) (lat lon : Float) : ObsRow :=
  { o with gps := some ⟨lat, lon, 0, none⟩, reported := [{ ts := o.ts, lat, lon }] }
private def ob (i : Nat) (lon : Option Float) : ObsRow :=
  let row : ObsRow :=
  { ts := T0 + (i : Int) * 60
    gps := none
    hr := none, cadence := none, hourLocal := 9, dayOfWeekLocal := 3, inBed := false
    roadDistM := none, railDistM := none
    prevGpsFix := none, nextGpsFix := none }
  match lon with | some l => seenAt row 51.5 l | none => row

private def tseg (a b : Nat) : ChainSeg :=
  ⟨"train", some "Test Line", T0 + (a : Int) * 60, T0 + (b : Int) * 60, none, none⟩

private def run (segs : Array ChainSeg) (obs : Array ObsRow) : Array (Nat × ResolvedStations) :=
  resolveStationChain testGraph segs obs none

private def dark (a b : Nat) : Array ObsRow :=
  ((List.range (b + 1 - a)).map (fun k => ob (a + k) none)).toArray

-- 1. The clean ride: fresh anchors on both platforms, in-leg fixes riding the
--    track, every term agreeing. Alpha → Delta.
private def cleanObs : Array ObsRow := #[
  ob 0 (some 0), ob 1 (some 0),
  ob 2 (some 0.007575940212708944), ob 3 (some 0.015151880425417888),
  ob 4 (some 0.022727820638126832), ob 5 (some 0.030303760850835776),
  ob 6 (some 0.03787970106354472), ob 7 (some 0.045455641276253664),
  ob 8 (some 0.053031581488962615), ob 9 (some 0.06060752170167155),
  ob 10 (some 0.06493663039464809), ob 11 (some 0.06493663039464809)]
-- The last two fixes stand at Delta: the ride ends a minute before its leg.
#guard run #[tseg 2 11] cleanObs == #[(0, ⟨some "Alpha", some "Delta", none, none, some (T0 + 540)⟩)]

-- Re-lining. A leg decoded on a line with no track, offered the real one:
-- the chain places it Alpha → Delta on Test Line and says so.
private def ghost (a b : Nat) : ChainSeg :=
  ⟨"train", some "Ghost Line", T0 + (a : Int) * 60, T0 + (b : Int) * 60, none, none⟩
#guard resolveStationChain testGraph #[ghost 2 11] cleanObs none ["Test Line"]
  == #[(0, ⟨some "Alpha", some "Delta", some "Test Line", none, some (T0 + 540)⟩)]
-- Offering a leg its own line changes nothing.
#guard resolveStationChain testGraph #[tseg 2 11] cleanObs none ["Test Line"]
  == run #[tseg 2 11] cleanObs

-- 2. Duration decides. The alight anchor is midway between Bravo and Charlie,
--    so the anchor term is indifferent; the leg is dark, so no trajectory or
--    dwell term exists. A three-minute leg goes silent (adjacent stations lie
--    2.1 expected minutes apart); seven minutes picks Charlie by 1.9 nats.
private def durationObs : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 9 ++ #[ob 10 (some 0.032468315197324044)]
#guard run #[tseg 2 9] durationObs == #[(0, ⟨some "Alpha", some "Charlie", none, none, none⟩)]
private def durationObsShort : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 5 ++ #[ob 6 (some 0.032468315197324044)]
#guard run #[tseg 2 5] durationObsShort == #[(0, ⟨some "Alpha", none, none, none, none⟩)]

-- 3. Terminal dwell disqualifies. The fixes sit on Delta from minute 4 to the
--    leg's end at 13 — the ride passed it mid-leg and stopped, which a real
--    service does not do at its terminus. The alight side goes silent while the
--    board side still resolves: the gate is PER SIDE.
private def dwellObs : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0),
    ob 2 (some 0.021645543464882695), ob 3 (some 0.04329108692976539)]
  ++ ((List.range 10).map (fun k => ob (4 + k) (some 0.06493663039464809))).toArray
#guard run #[tseg 2 13] dwellObs == #[(0, ⟨some "Alpha", none, none, none, none⟩)]

-- 4. No evidence at all: no in-leg fix, no anchor either side, no bookend. The
--    leg has no admissible pair, so it is absent from the result entirely —
--    silence, not a guess.
#guard run #[tseg 1 5] (dark 0 5) == #[]

-- 5. The chain decides the second leg's board: both legs are dark, and the
--    handover penalty makes Charlie→Echo win, available only within one chain.
private def chainObs : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 8
  ++ #[ob 9 (some 0.04329108692976539), ob 10 (some 0.05411385866220674)]
  ++ dark 11 14 ++ #[ob 15 (some 0.08658217385953078)]
#guard run #[tseg 2 8, tseg 11 15] chainObs
  == #[(0, ⟨some "Alpha", some "Charlie", none, none, none⟩), (1, ⟨some "Charlie", some "Echo", none, none, none⟩)]

-- 6. The same two legs, 13 minutes apart instead of 3: past CHAIN_GAP_MAX_S, so
--    they are SEPARATE chains and no handover term crosses the gap. Leg 1's
--    board goes silent — the evidence that resolved it in case 5 was the chain.
private def splitObs : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 8
  ++ #[ob 9 (some 0.04329108692976539)] ++ dark 10 19
  ++ #[ob 20 (some 0.05411385866220674)] ++ dark 21 24
  ++ #[ob 25 (some 0.08658217385953078)]
#guard run #[tseg 2 8, tseg 21 25] splitObs
  == #[(0, ⟨some "Alpha", some "Charlie", none, none, none⟩), (1, ⟨none, some "Echo", none, none, none⟩)]

-- 7. Three ways to be out of scope, each on its own so no case can pass by
--    satisfying a different guard than the one it names. All run the CLEAN
--    observations, which do resolve when the segment qualifies (case 1).
#guard run #[{ tseg 2 11 with mode := "walking" }] cleanObs == #[]
#guard run #[{ tseg 2 11 with lineName := none }] cleanObs == #[]
#guard run #[{ tseg 2 11 with lineName := some "unknown_rail" }] cleanObs == #[]

-- 8. Empty observations short-circuits before any leg is built.
#guard run #[tseg 2 11] #[] == #[]

-- 9. Two lines between the same stations, 120 m apart. The timing and the
--    platforms cannot tell them apart; the fixes under the ride can, whichever
--    line the leg was decoded on, and only while the ride has fixes.
private def TWIN_LAT : Float := 51.5011
private def twinEdge (i : Nat) : RouteEdge :=
  { edgeOf i with
    id := s!"way:{2000 + i}"
    geometry := [⟨TWIN_LAT, LONS[i]!⟩, ⟨TWIN_LAT, LONS[i + 1]!⟩]
    lineMemberships := ["Twin Line"]
    startNode := KEYS[i]! ++ "'", endNode := KEYS[i + 1]! ++ "'" }
private def twinNodes : Array ChainNode := (Array.range 5).map fun i =>
  ⟨KEYS[i]! ++ "'", TWIN_LAT, LONS[i]!, none, [s!"way:{2000 + i}", s!"way:{1999 + i}"]⟩
private def twinGraph : ChainGraph :=
  mkChainGraph (testEdges ++ (Array.range 4).map twinEdge) (testNodes ++ twinNodes)
private def twinSeg : ChainSeg := { tseg 2 11 with lineName := some "Twin Line" }
private def lineOf (segs : Array ChainSeg) (obs : Array ObsRow) : List (Option String × Option String) :=
  (resolveStationChain twinGraph segs obs none ["Test Line", "Twin Line"]).toList.map fun (_, r) => (r.line, r.alight)
private def darkRide : Array ObsRow := cleanObs.mapIdx fun i o => if i ≥ 2 && i ≤ 10 then { o with gps := none, reported := [] } else o
#guard lineOf #[twinSeg] cleanObs == [(some "Test Line", some "Delta")]
#guard lineOf #[tseg 2 11] cleanObs == [(none, some "Delta")]
#guard (lineOf #[twinSeg] darkRide).all (·.1.isNone)
-- A hop of three minutes is weighed like any ride: timing fits it on any line
-- through the station, but it does not move one, and the rails do.
private def twinHop : ChainSeg := { tseg 2 5 with lineName := some "Twin Line" }
#guard (resolveStationChain twinGraph #[twinHop] cleanObs none ["Test Line", "Twin Line"]).map (·.2.line)
  == #[some "Test Line"]
#guard (resolveStationChain twinGraph #[twinHop] darkRide none ["Test Line", "Twin Line"]).all (·.2.line.isNone)
-- The fixes as reported are what counts, where the smoothed point lies elsewhere.
#guard lineOf #[tseg 2 11] (cleanObs.map fun o => { o with
    reported := (o.gps.map fun p => { ts := o.ts, lat := TWIN_LAT, lon := p.lon, accuracyM := some 10 }).toList })
  == [(some "Twin Line", some "Delta")]

--     A minute's walk past Delta's platform he is still at Delta: its other
--     line has its node there. So the ride ended where he first stood, on this
--     line as on that one; asked of this line's node alone, the train dwelt at
--     Delta for six minutes and the end goes unnamed.
private def DELTA_FAR : ChainNode := ⟨"delta'", 51.503, 0.06494, some "Delta", []⟩
private def lingerObs : Array ObsRow := cleanObs.extract 0 10 ++
  ((List.range 8).map fun k =>
    seenAt (ob (10 + k) none) (if k == 0 then 51.5 else 51.5045 + 0.0001 * Verified.FloatConst.natToFloat k) LONS[3]!).toArray
private def lingerOn (nodes : Array ChainNode) : List (Option String) :=
  (resolveStationChain (mkChainGraph testEdges nodes) #[tseg 2 17] lingerObs none).toList.map fun (_, r) => r.alight
#guard lingerOn (testNodes.push DELTA_FAR) == [some "Delta"]
#guard lingerOn testNodes == [none]

--     Six minutes out no fix is reported, and the smoothed point goes back to
--     Alpha: he left it all the same.
#guard run #[tseg 2 11] (cleanObs.modify 8 fun o => { o with gps := some ⟨51.5, 0, 0, none⟩, reported := [] })
  == run #[tseg 2 11] cleanObs

-- 10. A line whose services never run from Alpha to Delta, though each station
--     has some: a change of train, not a ride (the Northern's two branches).
private def service (stops : List String) : RailStopRelation :=
  ⟨some "test", some "Test Line", (stops.map fun n => { name := some n }).toArray⟩
private def runOn (rels : List (List String)) : Array (Nat × ResolvedStations) :=
  resolveStationChain testGraph #[tseg 2 11] cleanObs (some (rels.map service).toArray)
private def pairsOf (r : Array (Nat × ResolvedStations)) : List (Option String × Option String) :=
  r.toList.map fun (_, x) => (x.board, x.alight)
#guard pairsOf (runOn [["Alpha", "Bravo", "Charlie", "Delta", "Echo"]]) == [(some "Alpha", some "Delta")]
#guard !(pairsOf (runOn [["Alpha", "Bravo", "Charlie"], ["Delta", "Echo", "Foxtrot"]])).contains
  (some "Alpha", some "Delta")

-- 11. The line runs through Delta and does not call there: the ride ends beside
--     it, and its end stays unnamed.
#guard pairsOf (runOn [["Alpha", "Bravo", "Charlie", "Echo", "Foxtrot"]]) == [(some "Alpha", none)]

-- 12. One way from Alpha to Echo: no end of it lies near the stations between,
--     so its own graph names nothing there, and the graph cut at them does.
private def longEdge : RouteEdge :=
  { edgeOf 0 with geometry := LONS.toList.map fun lo => ⟨51.5, lo⟩, endNode := KEYS[4]! }
private def stationStops : List RouteGraph.RawStop :=
  (testNodes.map fun n => { lat := n.lat, lon := n.lon, name := n.stationName, tags := [("railway", "station")] }).toList
#guard (mkChainGraph #[longEdge] #[testNodes[0]!, testNodes[4]!]).nodes.size == 2
#guard ((chainGraphAt #[longEdge] stationStops).nodes.filterMap (·.stationName)).size == 5
#guard pairsOf (resolveStationChain (chainGraphAt #[longEdge] stationStops) #[tseg 2 11] cleanObs none)
  == [(some "Alpha", some "Delta")]

-- 13. Two rides, by Charlie on Test Line or by Xenon, 2 km north of it, on the
--     Loop. In the dark the timing leans to the Loop by 0.8 nats a ride, and the
--     decoder's line stands. One fix on the Loop's rails moves the first ride,
--     and the second with it: nobody leaves a train at Xenon to board at Charlie.
private def XENON : LatLon := ⟨51.518, 0.04329⟩
private def XENON_KEY : String := "51.51800,0.04329"
private def loopEdges : Array RouteEdge :=
  #[{ edgeOf 0 with id := "way:3000", geometry := [⟨51.5, 0⟩, XENON], lineMemberships := ["Loop Line"], endNode := XENON_KEY },
    { edgeOf 3 with id := "way:3001", geometry := [XENON, ⟨51.5, LONS[4]!⟩], lineMemberships := ["Loop Line"], startNode := XENON_KEY }]
private def loopGraph : ChainGraph := mkChainGraph (testEdges ++ loopEdges)
  ((testNodes.map fun n =>
      if n.stationName == some "Alpha" then { n with edgeIds := "way:3000" :: n.edgeIds }
      else if n.stationName == some "Echo" then { n with edgeIds := "way:3001" :: n.edgeIds } else n)
    |>.push ⟨XENON_KEY, XENON.lat, XENON.lon, some "Xenon", ["way:3000", "way:3001"]⟩)
private def LOOP_FIX : ObsRow := seenAt (ob 5 none) 51.509 0.021645
private def twoRides (seen : Bool) : List (Option String × Option String × Option String) :=
  let obs := #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 22 ++ #[ob 23 (some 0.08658217385953078)]
  (resolveStationChain loopGraph #[tseg 2 11, tseg 14 23] (if seen then obs.set! 5 LOOP_FIX else obs)
    none ["Loop Line"]).toList.map fun (_, r) => (r.line, r.board, r.alight)
#guard twoRides false == [(none, some "Alpha", some "Charlie"), (none, some "Charlie", some "Echo")]
#guard twoRides true
  == [(some "Loop Line", some "Alpha", some "Xenon"), (some "Loop Line", some "Xenon", some "Echo")]

-- 14. The next fix is at Echo, four minutes after a ride whose timing fits
--     Delta, 1.5 km short of it. He walked those minutes: the ride went on to
--     Echo. With nothing known of them either will do, and the end is unnamed.
private def strollObs : Array ObsRow :=
  #[ob 0 (some 0), ob 1 (some 0)] ++ dark 2 12 ++ #[ob 13 (some 0.08658217385953078)]
#guard pairsOf (run #[tseg 2 9, { tseg 9 14 with mode := "walking", lineName := none }] strollObs)
  == [(some "Alpha", some "Echo")]
#guard pairsOf (run #[tseg 2 9] strollObs) == [(some "Alpha", none)]

-- 15. The journey's pair is Bravo to Delta. The last fix, at Alpha as the ride begins, admits
--     no station a kilometre and a half on; Bravo is weighed all the same, and it stands.
#guard pairsOf (run #[{ tseg 2 11 with journeyBoard := some "Bravo", journeyAlight := some "Delta" }] (cleanObs.extract 0 2 ++ dark 2 9 ++ cleanObs.extract 10 12))
  == [(some "Bravo", some "Delta")]

end Verified.Hsmm.StationChain
