import Std.Data.HashMap
import Verified.JsNum
import Verified.Hsmm.FloatScore
import Verified.FloatConst
/-!
# Route-graph primitives

  - `parseLineMemberships` — an OSM way's `name` → the tube lines it carries
    (strip "… Eastbound", split "Circle, Hammersmith & City and Metropolitan
    Lines"). Exact.
  - `pointToPolylineMeters`: min distance from a point to a polyline
    (equirectangular, clamped per segment); `cos` and `sqrt` make it ≤1 ULP,
    on-segment zeros exact.

UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Hsmm.RouteGraph

def M_PER_DEG_LAT : Float := 111320
open Verified.FloatConst (pi posInf)

/-- Directional suffixes OSM appends to distinguish parallel tracks; the line
    membership is the same either way. Order matters (first match wins). -/
def DIRECTIONALS : List String :=
  [" Eastbound", " Westbound", " Northbound", " Southbound", " Inner Rail", " Outer Rail"]

/-- Strip a trailing directional (first match), re-trimming after. -/
def stripDirectional (s : String) : String :=
  match DIRECTIONALS.find? (fun d => s.endsWith d) with
  | some d => (s.dropEnd d.length).trimAscii.toString
  | none => s

/-- Strip a trailing parenthetical qualifier, re-trimming after: OSM names the
    Northern line's tunnels by branch, "Northern Line (Edgware Branch)", and
    the name's line is the part before it. -/
def stripQualifier (s : String) : String :=
  if !s.endsWith ")" then s else
  match s.splitOn " (" with
  | [] | [_] => s
  | parts => (" (".intercalate parts.dropLast).trimAscii.toString

/-- Insertion-order dedup. -/
def dedup (xs : List String) : List String :=
  xs.foldl (fun acc x => if acc.contains x then acc else acc ++ [x]) []

/-- A name's head before a dash or a colon qualifier: OSM names the Central
    line's tracks "Central Line - Eastbound" and "Central Line: West Ruislip →
    Epping", and the line is the part before. -/
def stripTail (s : String) : String :=
  let head := fun (sep : String) (x : String) => match x.splitOn sep with
    | h :: _ :: _ => h.trimAscii.toString
    | _ => x
  head ":" (head " - " s)

/-- The lines a cleaned name carries by its "Line"/"Lines" suffix. -/
private def linesOfCleaned (cleaned : String) : List String :=
  let stripped? : Option String :=
    if cleaned.endsWith " Lines" then some (cleaned.dropEnd " Lines".length).toString
    else if cleaned.endsWith " Line" then some (cleaned.dropEnd " Line".length).toString
    else none
  match stripped? with
  | none => []
  | some stripped =>
    let parts := (stripped.splitOn " and ").flatMap (fun andPart => andPart.splitOn ", ")
    dedup (parts.filterMap (fun commaPart =>
      let trimmed := commaPart.trimAscii.toString
      if trimmed.isEmpty then none else some (trimmed ++ " Line")))

/-- The whole name first — every name read before the tail rule reads the same
    — and its head before a dash or colon only when the whole carries none. -/
private def linesOfName (n : String) : List String :=
  let clean := fun (x : String) => stripDirectional (stripQualifier (stripDirectional x))
  let n0 := n.trimAscii.toString
  match linesOfCleaned (clean n0) with
  | [] => linesOfCleaned (clean (stripTail n0))
  | ls => ls

/-- OSM way `name` → the tube lines it carries. Empty for names not ending in
    "Line"/"Lines". A name that joins a line with something else ("District
    Line and Overground (North London Line)") keeps the parts that are lines. -/
def parseLineMemberships (name : Option String) : List String :=
  match name with
  | none => []
  | some n =>
    if n == "" then [] else
    match linesOfName n with
    | [] => dedup ((n.splitOn " and ").flatMap linesOfName)
    | ls => ls

-- `parseLineMemberships`' reference values (a set, as an insertion-ordered list).
#guard parseLineMemberships (some "Metropolitan Line") == ["Metropolitan Line"]
#guard parseLineMemberships (some "Hammersmith & City Line") == ["Hammersmith & City Line"]
#guard parseLineMemberships (some "Circle, Hammersmith & City and Metropolitan Lines")
  == ["Circle Line", "Hammersmith & City Line", "Metropolitan Line"]
#guard parseLineMemberships (some "Metropolitan and Piccadilly Line")
  == ["Metropolitan Line", "Piccadilly Line"]
#guard parseLineMemberships (some "Jubilee Line Eastbound") == ["Jubilee Line"]
#guard parseLineMemberships (some "Metropolitan Line Westbound") == ["Metropolitan Line"]
#guard parseLineMemberships (some "District Line Inner Rail") == ["District Line"]
#guard parseLineMemberships (some "Not A Railway") == []
#guard parseLineMemberships (some "") == []
#guard parseLineMemberships none == []
#guard parseLineMemberships (some "Bakerloo Lines") == ["Bakerloo Line"]
#guard parseLineMemberships (some "A, B and C Lines") == ["A Line", "B Line", "C Line"]
-- A branch qualifier, with and without a direction after it.
#guard parseLineMemberships (some "Northern Line (Charing Cross Branch)") == ["Northern Line"]
#guard parseLineMemberships (some "Northern Line (Charing Cross Branch) Southbound") == ["Northern Line"]
#guard parseLineMemberships (some "Northern Line (Edgware Branch)") == ["Northern Line"]
-- A name not ending in "Line" carries no line, qualifier or not.
#guard parseLineMemberships (some "Northern line extension") == []
-- A dash or colon tail.
#guard parseLineMemberships (some "Central Line - Eastbound") == ["Central Line"]
#guard parseLineMemberships (some "Central Line - Ealing branch - Westbound") == ["Central Line"]
#guard parseLineMemberships (some "Central Line: West Ruislip → Epping") == ["Central Line"]
#guard parseLineMemberships (some "Elizabeth Line - Liverpool Street Station") == ["Elizabeth Line"]
-- A line joined to something that is not one.
#guard parseLineMemberships (some "District Line and Overground (North London Line)") == ["District Line"]

/-- A lon/lat vertex of a track polyline. -/
structure LatLon where
  lat : Float
  lon : Float
  deriving Inhabited

/-- Perpendicular distance (m) from a point to one polyline segment `a→b`,
    clamped at the endpoints. Local-flat-Earth Cartesian (scaled degrees). -/
def pointToSegmentMeters (lat lon : Float) (a b : LatLon) : Float :=
  let cosRefLat := Float.cos (((a.lat + b.lat) / 2) * pi / 180)
  let pX := (lon - a.lon) * M_PER_DEG_LAT * cosRefLat
  let pY := (lat - a.lat) * M_PER_DEG_LAT
  let dX := (b.lon - a.lon) * M_PER_DEG_LAT * cosRefLat
  let dY := (b.lat - a.lat) * M_PER_DEG_LAT
  let len2 := dX * dX + dY * dY
  if len2 == 0 then Float.sqrt (pX * pX + pY * pY)
  else
    let t := max 0 (min 1 ((pX * dX + pY * dY) / len2))
    let projX := t * dX
    let projY := t * dY
    Float.sqrt ((pX - projX) * (pX - projX) + (pY - projY) * (pY - projY))

/-- Min distance (m) from a point to a polyline: the minimum over its segments.
    Empty / single-vertex geometry has no segment → `+∞`. -/
def pointToPolylineMeters (lat lon : Float) (geometry : List LatLon) : Float :=
  -- One pass carrying the previous vertex: the same segments in the same
  -- order as zipping the list with its tail, without building that list —
  -- this runs per edge near a fix, per minute.
  match geometry with
  | [] => posInf
  | a0 :: rest =>
    (rest.foldl (fun (acc : Float × LatLon) b =>
      let d := pointToSegmentMeters lat lon acc.2 b
      (if d < acc.1 then d else acc.1, b)) (posInf, a0)).1

/-- ULP tolerance for the `hypot` / `cos` wobble (see module header). -/
private def approx (a b : Float) : Bool := Float.abs (a - b) < 1e-6

private def geom : List LatLon := [⟨51.5, -0.1⟩, ⟨51.51, -0.1⟩, ⟨51.51, -0.08⟩]

-- `pointToPolylineMeters`' reference values. On-segment → exact 0; off-segment
-- distances are ULP-close (approx).
#guard pointToPolylineMeters 51.505 (-0.1) geom == 0
#guard pointToPolylineMeters 51.51 (-0.09) geom == 0
#guard approx (pointToPolylineMeters 51.5 (-0.05) geom) 2357.8274447064964
#guard approx (pointToPolylineMeters 51.52 (-0.08) geom) 1113.2000000005696

/-! ## Spatial index

Each edge is bucketed into every ~500 m cell one of its vertices touches, so a
proximity query (`RouteModel.edgesNearIdx`) scans the 3×3 neighbourhood. By
vertices, not swept segments: an edge crossing a cell without a vertex in it is
missed, and the answers depend on that.
-/

def GRID_CELL_DEG_LAT : Float := 0.0045
def GRID_CELL_DEG_LON : Float := 0.007

/-- Grid cell containing a coordinate: floor, including for negatives. -/
def cellOf (lat lon : Float) : Int × Int :=
  ((lat / GRID_CELL_DEG_LAT).floor.toInt64.toInt, (lon / GRID_CELL_DEG_LON).floor.toInt64.toInt)

/-- The 3×3 cell neighbourhood, in a fixed order (dy −1..1 outer, dx −1..1
    inner). -/
def neighborCells (lat lon : Float) : List (Int × Int) :=
  let (cy, cx) := cellOf lat lon
  (List.range 3).flatMap (fun dy => (List.range 3).map (fun dx =>
    (cy + Int.ofNat dy - 1, cx + Int.ofNat dx - 1)))

/-! ## Per-edge attributes

Whether an edge is underground, and its length.
-/

-- Great-circle metres: the place snap's formula, one definition for both.
export Verified.Hsmm.FloatScore (haversineMeters)

/-- An OSM `layer` value as a number: an optional
minus sign and digits. Anything else would be `NaN`, and every comparison with
`NaN` is false, modelled here as `none`. -/
private def jsIntegerLayer? (s : String) : Option Float :=
  let (neg, digits) := if s.startsWith "-" then (true, s.drop 1) else (false, s)
  if digits.isEmpty || !digits.all Char.isDigit then none
  else some (if neg then -(Float.ofNat digits.toNat!) else Float.ofNat digits.toNat!)

/-- Whether an OSM way runs below the surface: any `tunnel` other than `"no"`
(so `tunnel=building_passage` counts), a negative `layer` (unparseable is not),
`covered=yes`, `subway=yes`, or `subtype=subway`. -/
def isUnderground (tags : List (String × String)) (subtype : Option String) : Bool :=
  let get (k : String) : Option String := (tags.find? (·.1 == k)).map (·.2)
  if (get "tunnel").any (· != "no") then true
  else if (get "layer").any (fun l => (jsIntegerLayer? l).any (· < 0)) then true
  else get "covered" == some "yes" || get "subway" == some "yes" || subtype == some "subway"

/-- Total length (m) of a polyline, the haversine sum over its legs; 0 under two
vertices, a case `buildWireGraph` never reaches. -/
def geometryLengthM (geom : List LatLon) : Float :=
  match geom with
  | [] => 0
  | a0 :: rest =>
    (rest.foldl (fun (acc : Float × LatLon) b =>
      (acc.1 + haversineMeters acc.2.lat acc.2.lon b.lat b.lon, b)) (0, a0)).1

-- Recorded `attrs` values.
private def undergroundOf (tunnel layer covered subway subtype : Option String) : Bool :=
  isUnderground
    ([("tunnel", tunnel), ("layer", layer), ("covered", covered), ("subway", subway)].filterMap
      (fun (k, v) => v.map (k, ·)))
    subtype

#guard undergroundOf (some "yes") none none none none == true
-- Any non-"no" tunnel value counts.
#guard undergroundOf (some "building_passage") none none none none == true
#guard undergroundOf (some "no") none none none none == false
#guard undergroundOf none (some "-1") none none none == true
#guard undergroundOf none (some "1") none none none == false
-- `Number("not-a-number")` is NaN, and `NaN < 0` is false.
#guard undergroundOf none (some "not-a-number") none none none == false
#guard undergroundOf none none (some "yes") none none == true
-- `covered` and `subway` test equality with "yes", unlike `tunnel`'s "≠ no" —
-- so a third value separates the two rules, and only these two guards do.
#guard undergroundOf none none (some "no") none none == false
#guard undergroundOf none none (some "roof") none none == false
#guard undergroundOf none none none (some "yes") none == true
#guard undergroundOf none none none (some "maybe") none == false
#guard undergroundOf none none none none (some "subway") == true
#guard undergroundOf none none none none none == false

private def track : List LatLon := [⟨51.52, -0.13⟩, ⟨51.53, -0.13⟩, ⟨51.53, -0.11⟩]

#guard approx (geometryLengthM track) 2495.4471666856225
#guard approx (geometryLengthM [⟨51.52, -0.13⟩, ⟨51.52, -0.129⟩]) 69.19008871082293
-- No leg, no length (unreachable through `buildWireGraph`).
#guard geometryLengthM [⟨51.52, -0.13⟩] == 0
#guard geometryLengthM [] == 0

/-! ## Assembling the wire graph from raw OSM rows

Per edge `{id, geometry, lineMemberships, underground, startNode, endNode}`, per
node `{id, lat, lon, stationName, edgeIds}`: only what `parseAssemble` needs;
`buildRouteGraphModel` rebuilds the cell index and lengths. Rust parses the WKT;
underground, line membership, node keying and station merge happen here. -/

/-- One OSM way as the shell hands it over. -/
structure RawWay where
  id : String
  geometry : List LatLon
  name : Option String
  subtype : Option String
  tags : List (String × String)
  deriving Inhabited

/-- One OSM point that might be a station. -/
structure RawStop where
  lat : Float
  lon : Float
  name : Option String
  tags : List (String × String)
  deriving Inhabited

/-- ⚠ Five decimal places, and a node's identity is this string. `toFixed(5)` is
~1.1 m: junction endpoints agree to 5 dp and fuse; a sixth would split them, a
fourth fuse distinct ones. -/
def nodeKey (lat lon : Float) : String :=
  -- `toFixed` is `Option`: it is undefined past 1e21. A
  -- coordinate can never reach that, and a silent "" here would fuse every such
  -- node into one, so the fallback is the raw value rather than empty.
  let f := fun (x : Float) => (Verified.JsNum.toFixed x 5).getD (toString x)
  s!"{f lat},{f lon}"

/-- A POI within this distance of a way's end is that station. Tube POIs sit at
the street entrance, 50-150 m from the underground platforms. Candidate
generation uses a softer 250 m. -/
def STATION_MERGE_RADIUS_M : Float := 150
/-- `FloatScore.haversineMeters`' sphere, and degrees per radian. -/
def EARTH_R_M : Float := 6371000
def DEG_PER_RAD : Float := 57.29577951308232
/-- A latitude band 1% wider than the bound, for the rounding of both sides. -/
def BAND_SLACK : Float := 1.01

private def stopTag (tags : List (String × String)) (k : String) : Option String :=
  (tags.find? (fun p => p.1 == k)).map (·.2)

/-- Does this POI name a rail/transit stop at all? -/
def isStationStop (tags : List (String × String)) : Bool :=
  let is (k v : String) := stopTag tags k == some v
  is "railway" "station" || is "railway" "stop" || is "railway" "halt"
    || is "public_transport" "station" || is "public_transport" "stop_position"
    || is "subway" "yes" || is "amenity" "tram_stop" || is "highway" "bus_stop"

/-! ### A station the track runs through

OSM ends a way where a tag changes, not at a station: at Leicester Square and
Covent Garden no end of a way lies within 150 m, nor at one in seven of London's
stations. The wire graph's nodes are the ways' ends, so it lacks those stations,
and the station chain named a ride to one after a neighbour, on the neighbour's
line. The chain's own graph has the edges cut at them (`atStations`). -/

/-- A named rail station, halt or platform stop: what a track is cut for. -/
def isRailStation (s : RawStop) : Bool :=
  s.name.isSome && match stopTag s.tags "railway" with
    | some v => v == "station" || v == "halt" || v == "stop"
    | none => false

/-- The point of the segment `a → b` nearest `p`. -/
def segmentFoot (p a b : LatLon) : LatLon :=
  let cosRefLat := Float.cos (((a.lat + b.lat) / 2) * pi / 180)
  let dX := (b.lon - a.lon) * cosRefLat
  let dY := b.lat - a.lat
  let len2 := dX * dX + dY * dY
  if len2 == 0 then a
  else
    let t := max 0 (min 1 (((p.lon - a.lon) * cosRefLat * dX + (p.lat - a.lat) * dY) / len2))
    if t ≤ 0 then a else if t ≥ 1 then b
    else ⟨a.lat + (b.lat - a.lat) * t, a.lon + (b.lon - a.lon) * t⟩

/-- A polyline cut in two after its first `i + 1` vertices, the two meeting at
    `foot`. -/
def cutAfter (geom : List LatLon) (i : Nat) (foot : LatLon) : List LatLon × List LatLon :=
  (geom.take (i + 1) ++ [foot], foot :: geom.drop (i + 1))

/-- A cut keeps every vertex of the polyline, in its order, on one side or the
    other, and both sides end at the foot. -/
theorem cutAfter_keeps (geom : List LatLon) (i : Nat) (foot : LatLon) :
    (cutAfter geom i foot).1.dropLast ++ (cutAfter geom i foot).2.tail = geom
      ∧ (cutAfter geom i foot).1.getLast? = some foot
      ∧ (cutAfter geom i foot).2.head? = some foot := by
  simp [cutAfter]

/-- Where a polyline comes nearest `p`: the distance (m), the segment by its
    first vertex, and the point. -/
def nearestFoot (geom : List LatLon) (p : LatLon) : Option (Float × Nat × LatLon) :=
  ((geom.zip geom.tail).zipIdx).foldl (fun best ((a, b), i) =>
    let f := segmentFoot p a b
    let d := haversineMeters p.lat p.lon f.lat f.lon
    match best with
    | some (bd, _) => if d < bd then some (d, i, f) else best
    | none => some (d, i, f)) none

/-- Cut the pieces of one way at the station `p`, unless a piece already ends
    near it or none comes near it. -/
def cutAt (pieces : List (List LatLon)) (p : LatLon) : List (List LatLon) :=
  let isNear := fun (q : Option LatLon) => match q with
    | some q => decide (haversineMeters p.lat p.lon q.lat q.lon ≤ STATION_MERGE_RADIUS_M)
    | none => false
  if pieces.any (fun g => isNear g.head? || isNear g.getLast?) then pieces
  else
    let best := pieces.zipIdx.foldl (fun best (g, k) =>
      match nearestFoot g p, best with
      | some (d, i, f), some (bd, _) => if d < bd then some (d, k, i, f) else best
      | some (d, i, f), none => some (d, k, i, f)
      | none, _ => best) (none : Option (Float × Nat × Nat × LatLon))
    match best with
    | some (d, k, i, f) =>
      if d ≤ STATION_MERGE_RADIUS_M then
        pieces.zipIdx.flatMap fun (g, j) =>
          if j == k then let (a, b) := cutAfter g i f; [a, b] else [g]
      else pieces
    | none => pieces

structure WireEdge where
  id : String
  geometry : List LatLon
  lineMemberships : List String
  underground : Bool
  startNode : String
  endNode : String
  deriving Inhabited

structure WireNode where
  id : String
  lat : Float
  lon : Float
  stationName : Option String
  edgeIds : List String
  deriving Inhabited

/-- Each node named after the nearest stop within `STATION_MERGE_RADIUS_M`, the
    last such stop winning a node. A node that near lies within the stop's
    latitude band (distance ≥ `R · |Δφ|`), so a band search in node order finds
    what a full scan would, ties included. -/
def nameNodes (nodes : Array (String × Float × Float × Array String)) (stops : List RawStop) :
    Array WireNode := Id.run do
  let band := STATION_MERGE_RADIUS_M / EARTH_R_M * DEG_PER_RAD * BAND_SLACK
  let byLat : Array (Float × Nat) :=
    (nodes.zipIdx.map fun ((_, la, _, _), i) => (la, i)).qsort (fun a b => a.1 < b.1)
  let mut named : Std.HashMap String String := {}
  for s in stops do
    if !isStationStop s.tags then continue
    -- The first node at or above the band's foot.
    let mut foot := 0
    let mut top := byLat.size
    while foot < top do
      let mid := (foot + top) / 2
      if byLat[mid]!.1 < s.lat - band then foot := mid + 1 else top := mid
    let mut cands : Array Nat := #[]
    let mut j := foot
    while j < byLat.size && byLat[j]!.1 ≤ s.lat + band do
      cands := cands.push byLat[j]!.2
      j := j + 1
    let mut best : Option (String × Float) := none
    for i in cands.qsort (· < ·) do
      let (k, la, lo, _) := nodes[i]!
      let d := haversineMeters s.lat s.lon la lo
      if decide (d ≤ STATION_MERGE_RADIUS_M) then
        match best with
        | some (_, bd) => if decide (d < bd) then best := some (k, d)
        | none => best := some (k, d)
    match best, s.name with
    | some (k, _), some nm => named := named.insert k nm
    | _, _ => pure ()
  return nodes.map fun (k, la, lo, ids) =>
    { id := k, lat := la, lon := lo, stationName := named[k]?, edgeIds := ids.toList }

/-- The edges' ends as nodes, in first-appearance order, each with its edges:
    `StationChain` depends on the order, so do not sort or iterate a map here. -/
def nodesOf (edges : Array WireEdge) (stops : List RawStop) : Array WireNode := Id.run do
  -- (key, lat, lon, edgeIds)
  let mut nodes : Array (String × Float × Float × Array String) := #[]
  let mut idx : Std.HashMap String Nat := {}
  for e in edges do
    for (k, p?) in [(e.startNode, e.geometry.head?), (e.endNode, e.geometry.getLast?)] do
      match idx[k]?, p? with
      | some i, _ =>
        -- `idx` only ever holds positions `nodes` was pushed at.
        if let some (kk, la, lo, ids) := nodes[i]? then
          if !ids.contains e.id then nodes := nodes.set! i (kk, la, lo, ids.push e.id)
      | none, some p =>
        idx := idx.insert k nodes.size
        nodes := nodes.push (k, p.lat, p.lon, #[e.id])
      | none, none => pure ()
  return nameNodes nodes stops

/-- The edge and node arrays `parseAssemble` consumes. Ways under two vertices
    are dropped. -/
def buildWireGraph (ways : List RawWay) (stops : List RawStop) :
    Array WireEdge × Array WireNode :=
  let edges := ways.foldl (fun (edges : Array WireEdge) w =>
    match w.geometry, w.geometry.getLast? with
    | first :: _ :: _, some last =>
      edges.push
        { id := w.id, geometry := w.geometry
        , lineMemberships := parseLineMemberships w.name
        , underground := isUnderground w.tags w.subtype
        , startNode := nodeKey first.lat first.lon, endNode := nodeKey last.lat last.lon }
    | _, _ => edges) #[]
  (edges, nodesOf edges stops)

/-- The edges, each cut where it runs through a station (`cutAt`). The first
    piece keeps the edge's id and the rest number on from it. -/
def cutAtStations (edges : Array WireEdge) (stops : List RawStop) : Array WireEdge := Id.run do
  let sites : Array (Float × Nat × LatLon) :=
    ((stops.toArray.filter isRailStation).zipIdx.map fun (s, i) => (s.lat, i, ⟨s.lat, s.lon⟩)).qsort
      (fun a b => a.1 < b.1 || (a.1 == b.1 && a.2.1 < b.2.1))
  let band := STATION_MERGE_RADIUS_M / EARTH_R_M * DEG_PER_RAD * BAND_SLACK
  let mut out : Array WireEdge := #[]
  for e in edges do
    let some p0 := e.geometry.head? | out := out.push e; continue
    let (la0, la1, lo0, lo1) := e.geometry.foldl (fun (la0, la1, lo0, lo1) p =>
      (min la0 p.lat, max la1 p.lat, min lo0 p.lon, max lo1 p.lon)) (p0.lat, p0.lat, p0.lon, p0.lon)
    -- A degree of longitude is shortest at the box's edge further from the equator.
    let lonBand := band / Float.cos (max (Float.abs la0) (Float.abs la1) * pi / 180)
    -- The first site at or above the box's foot.
    let mut foot := 0
    let mut top := sites.size
    while foot < top do
      let mid := (foot + top) / 2
      if sites[mid]!.1 < la0 - band then foot := mid + 1 else top := mid
    let mut near : Array (Nat × LatLon) := #[]
    let mut j := foot
    while j < sites.size && sites[j]!.1 ≤ la1 + band do
      let (_, i, p) := sites[j]!
      if p.lon ≥ lo0 - lonBand && p.lon ≤ lo1 + lonBand then near := near.push (i, p)
      j := j + 1
    -- In the order the stops came, so a cut does not depend on the sort.
    let pieces := (near.qsort (fun a b => a.1 < b.1)).foldl (fun ps (_, p) => cutAt ps p) [e.geometry]
    let n := pieces.length
    for (g, k) in pieces.zipIdx do
      let keyOf := fun (p? : Option LatLon) => match p? with
        | some p => nodeKey p.lat p.lon
        | none => e.startNode
      out := out.push { e with
        geometry := g
        id := if k == 0 then e.id else s!"{e.id}#{k}"
        startNode := if k == 0 then e.startNode else keyOf g.head?
        endNode := if k + 1 == n then e.endNode else keyOf g.getLast? }
  return out

/-- A platform's stop under its station's name: OSM names some of them by the
    platform, "Canary Wharf Platforms 1 & 2", "Brondesbury (Platform 2)". -/
def stationOfPlatform (name : String) : String :=
  [" (Platform", " Platform"].foldl (fun n mark => match n.splitOn mark with
    | station :: _ :: _ => if station.isEmpty then n else station
    | _ => n) name

#guard stationOfPlatform "Canary Wharf Platforms 1 & 2" == "Canary Wharf"
#guard stationOfPlatform "Brondesbury (Platform 2)" == "Brondesbury"
#guard stationOfPlatform "Paddington" == "Paddington"
#guard stationOfPlatform " Platform 1" == " Platform 1"

/-- The graph the station chain names a ride on: the edges cut at every station
    they run through, and the nodes of the cut edges, a platform's named for its
    station. -/
def atStations (edges : Array WireEdge) (stops : List RawStop) : Array WireEdge × Array WireNode :=
  let stops := stops.map fun s => { s with name := s.name.map stationOfPlatform }
  let cut := cutAtStations edges stops
  (cut, nodesOf cut stops)

/-! ### `buildWireGraph` -/

private def W (id : String) (pts : List (Float × Float)) (nm : Option String) : RawWay :=
  { id := id, geometry := pts.map (fun (a, b) => ⟨a, b⟩), name := nm
  , subtype := some "subway", tags := [] }

private def twoWays : List RawWay :=
  [ W "way:1" [(51.50000, -0.10000), (51.51000, -0.09000)] (some "Jubilee Line")
  , W "way:2" [(51.51000, -0.09000), (51.52000, -0.08000)] (some "Jubilee Line") ]

-- Two ways meeting at one point share one node, so the graph is connected.
#guard (buildWireGraph twoWays []).2.size == 3
#guard (buildWireGraph twoWays []).1.size == 2
-- The shared endpoint carries both edge ids. A node that listed one would
-- disconnect the graph while still looking like a node.
#guard ((buildWireGraph twoWays []).2.find? (fun n => n.edgeIds.length == 2)).isSome
-- Node identity is the 5-dp key, so the junction fuses rather than duplicating.
#guard nodeKey 51.5 (-0.1) == "51.50000,-0.10000"
#guard nodeKey 51.500001 (-0.1) == nodeKey 51.5 (-0.1)
-- A sixth place would not fuse them; this is the boundary the identity rests on.
#guard nodeKey 51.50001 (-0.1) != nodeKey 51.5 (-0.1)
-- Line memberships come from the name, in Lean, not from the caller.
#guard ((buildWireGraph twoWays []).1[0]!).lineMemberships == ["Jubilee Line"]
-- A way with one vertex has no endpoints and is dropped.
#guard (buildWireGraph [W "way:x" [(51.5, -0.1)] none] []).1.size == 0
-- A stop within 150 m names the node; one beyond it does not.
#guard ((buildWireGraph twoWays
    [{ lat := 51.50050, lon := -0.10000, name := some "Somewhere"
     , tags := [("railway", "station")] }]).2.find?
      (fun n => n.stationName == some "Somewhere")).isSome
#guard ((buildWireGraph twoWays
    [{ lat := 51.60000, lon := -0.10000, name := some "Far"
     , tags := [("railway", "station")] }]).2.find?
      (fun n => n.stationName.isSome)).isNone
/-- A way 2.2 km north without an end near its middle, and its other track. -/
private def through : List RawWay :=
  [ W "way:1" [(51.50000, -0.10000), (51.50500, -0.10000), (51.52000, -0.10000)] (some "Jubilee Line")
  , W "way:2" [(51.52000, -0.10010), (51.50000, -0.10010)] (some "Jubilee Line") ]
private def midway : RawStop :=
  { lat := 51.51000, lon := -0.10100, name := some "Midway", tags := [("railway", "station")] }
private def chainOf (ways : List RawWay) (stops : List RawStop) : Array WireEdge × Array WireNode :=
  atStations (buildWireGraph ways stops).1 stops
-- A station both tracks run through has no node in the wire graph, and has one
-- where the chain's edges are cut.
#guard ((buildWireGraph through [midway]).2.filter (·.stationName.isSome)).size == 0
#guard (chainOf through [midway]).1.map (·.id) == #["way:1", "way:1#1", "way:2", "way:2#1"]
#guard ((chainOf through [midway]).2.filter (·.stationName == some "Midway")).size == 1
#guard ((chainOf through [{ midway with tags := [("highway", "bus_stop")] }]).2.filter
  (·.stationName.isSome)).size == 0
-- The pieces join where the edge was cut, and a second stop there cuts no more.
#guard (chainOf through [midway, { midway with lat := 51.51050 }]).2.size == 6
#guard ((chainOf through [midway]).2.filter (·.edgeIds.length == 2)).size == 2
-- An edge that already ends at the station is left whole, and so is a graph
-- without stations.
#guard (chainOf twoWays [{ midway with lat := 51.51010, lon := -0.09000 }]).1.size == 2
#guard (chainOf through []).2.map (·.id) == (buildWireGraph through []).2.map (·.id)
-- A POI that is not a stop never names a node, however close it sits.
#guard ((buildWireGraph twoWays
    [{ lat := 51.50000, lon := -0.10000, name := some "A Cafe"
     , tags := [("amenity", "cafe")] }]).2.find?
      (fun n => n.stationName.isSome)).isNone

end Verified.Hsmm.RouteGraph
