/-!
# Which stations does a line serve?

`lineNamesMatching` resolves a line name against the mirror's names, and
`filterStationsByLineProximity` keeps the stations within `MAX_DIST_M` of some
way of the line. The mirror holds way geometry, not route membership, so
membership is inferred from proximity. It over-includes stations beside a line
that passes without stopping: safe as a veto, useless as an assertion.

300 m is a physical offset: a surface station's node sits 20-80 m from the
track, a tube station's at the street entrance with the tunnel up to 300 m away.

`pointToSegmentM` is equirectangular at the segment midpoint with `111_320`
m/deg, unlike `EpisodeGeometry.equirectMeters`, `WalkableRoute.metersBetween`,
`OsmSpatial.lineDistDeg` and `haversineMeters`. Do not unify them: the corpus
was blessed under each where it sits.

`lineBaseToken` cuts from the first whitespace-preceded "line"/"lines" at a
word boundary to the end, then trims: "Northern Line (Bank Branch)" →
"Northern". "Lineside", "514a" and "Line 1" survive whole. ASCII trim suffices:
the only non-ASCII in mirror line names is an inner en dash.

Exactness: `cos` and the hypotenuse make distances `approx` (≤1 ULP); the name
functions and the kept set are exact. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Geo.LineStations

/-- Max metres from a station point to any way of the line for the station to
count as served. See the header on why one bar covers surface and tube. -/
def MAX_DIST_M : Float := 300.0

/-- The module's own metres-per-degree of latitude. Not `OsmSpatial`'s 111_000
nor the sphere's 111_194.68 — see the header's list of five. -/
def M_PER_DEG_LAT : Float := 111_320.0

def metersPerDegLon (lat : Float) : Float :=
  M_PER_DEG_LAT * Float.cos (lat * 3.141592653589793 / 180.0)

/-- A station candidate: a name and a position. -/
structure StationCandidate where
  name : String
  lat : Float
  lon : Float
  deriving Inhabited, BEq, Repr

/-- A way of a line, already parsed to `(lat, lon)` pairs. -/
structure WayGeometry where
  coords : Array (Float × Float)
  deriving Inhabited, Repr

/-! ## Name resolution -/

/-- `\s`, ASCII half. -/
private def isJsSpace (c : Char) : Bool :=
  c == ' ' || c == '\t' || c == '\n' || c == '\r' || c.toNat == 0x0B || c.toNat == 0x0C

/-- `\w` — `[A-Za-z0-9_]`. `Char.isAlphanum` is already ASCII-only. -/
private def isJsWord (c : Char) : Bool := c.isAlphanum || c == '_'

/-- Does this lower-cased tail begin `lines?\b`? `"linesman"` matches neither
`"lines"` nor the backtracked `"line"`, each followed by a word character. -/
private def startsWithLineWord (lowered : List Char) : Bool :=
  let boundedBy (w : List Char) : Bool :=
    w.isPrefixOf lowered &&
      (match lowered.drop w.length with
       | [] => true
       | c :: _ => !isJsWord c)
  boundedBy "lines".toList || boundedBy "line".toList

/-- Everything before the first whitespace run followed by `line`/`lines` at a
word boundary. Backtracking inside a whitespace run cannot help, so testing each
maximal run is what the regex does. -/
private def cutAtLineWord : List Char → List Char
  | [] => []
  | c :: tl =>
    if isJsSpace c then
      let run := (c :: tl).takeWhile isJsSpace
      let after := (c :: tl).drop run.length
      if startsWithLineWord (after.map Char.toLower) then [] else c :: cutAtLineWord tl
    else c :: cutAtLineWord tl

/-- A line label stripped to its identifying token, as
`lineName.replace(/\s+lines?\b.*$/i, "").trim()`: `"Metropolitan Line: Aldgate →
Amersham"` → `"Metropolitan"`. A compound label keeps both words and matches no
single-line relation, so an empty result means "no membership data", never
"serves no stations". -/
def lineBaseToken (lineName : String) : String :=
  (String.ofList (cutAtLineWord lineName.toList)).trimAscii.toString

/--
The distinct mirror names containing `lineName`'s base token, case-insensitively,
as `name LIKE '%base%'` would. An empty base matches nothing, not everything.
-/
def lineNamesMatching (lineName : String) (allNames : Array String) : Array String :=
  let base := lineBaseToken lineName
  if base.isEmpty then #[]
  else
    let needle := base.toLower
    -- `String.contains` takes a Char, and this core has no `containsSubstr`;
    -- `splitOn` yielding more than one piece is the substring test.
    allNames.filter (fun (n : String) => (String.splitOn n.toLower needle).length > 1)

/-! ## Geometry -/

/-- Distance in metres from a point to a segment, projected equirectangularly at
the segment midpoint. See the header: this metric is this module's own. -/
def pointToSegmentM (pLat pLon : Float) (a b : Float × Float) : Float :=
  let refLat := (a.1 + b.1) / 2.0
  let mPerLon := metersPerDegLon refLat
  let ax := a.2 * mPerLon
  let ay := a.1 * M_PER_DEG_LAT
  let bx := b.2 * mPerLon
  let by' := b.1 * M_PER_DEG_LAT
  let px := pLon * mPerLon
  let py := pLat * M_PER_DEG_LAT
  let dx := bx - ax
  let dy := by' - ay
  let len2 := dx * dx + dy * dy
  let t0 := if len2 == 0.0 then 0.0 else ((px - ax) * dx + (py - ay) * dy) / len2
  let t := if t0 < 0.0 then 0.0 else if t0 > 1.0 then 1.0 else t0
  let distX := px - (ax + t * dx)
  let distY := py - (ay + t * dy)
  Float.sqrt (distX * distX + distY * distY)

/-- Minimum distance from a point to a polyline. A polyline of fewer than two
vertices is infinitely far — it has no segment to be near, and returning 0 would
make every degenerate way match every station. -/
def pointToLineDistanceM (pLat pLon : Float) (coords : Array (Float × Float)) : Float :=
  if coords.size < 2 then (1.0 / 0.0)
  else
    (coords.zip (coords.extract 1 coords.size)).foldl
      (fun acc (a, b) =>
        let d := pointToSegmentM pLat pLon a b
        if d < acc then d else acc)
      (1.0 / 0.0)

/-- A way with its bounding box, precomputed once. -/
private structure ParsedWay where
  coords : Array (Float × Float)
  minLat : Float
  maxLat : Float
  minLon : Float
  maxLon : Float

private def parseWay (w : WayGeometry) : Option ParsedWay :=
  if h : w.coords.size < 2 then none
  else
    let f := w.coords[0]'(by omega)
    some (w.coords.foldl
      (fun acc c =>
        { acc with
          minLat := min acc.minLat c.1, maxLat := max acc.maxLat c.1,
          minLon := min acc.minLon c.2, maxLon := max acc.maxLon c.2 })
      { coords := w.coords, minLat := f.1, maxLat := f.1, minLon := f.2, maxLon := f.2 })

/--
Keep the station candidates within `MAX_DIST_M` of any of the ways, deduped by
name, in input order: downstream journey resolution reads positions out of this
list. WKT parsing is left to the caller.

The bbox pre-filter is padded by `MAX_DIST_M`, with the longitude pad at the
most poleward latitude, so it only ever widens: no output change, only fewer
exact tests.
-/
def filterStationsByLineProximity
    (stations : Array StationCandidate) (ways : Array WayGeometry) : Array StationCandidate :=
  if stations.isEmpty || ways.isEmpty then #[]
  else
    let padLat := MAX_DIST_M / M_PER_DEG_LAT
    let parsed := ways.filterMap parseWay
    if parsed.isEmpty then #[]
    else
      let maxAbsLat := ways.foldl
        (fun acc w => w.coords.foldl (fun a c => max a (Float.abs c.1)) acc) 0.0
      let padLon := MAX_DIST_M / metersPerDegLon maxAbsLat
      let near (s : StationCandidate) : Bool :=
        parsed.any (fun w =>
          if s.lat < w.minLat - padLat || s.lat > w.maxLat + padLat
              || s.lon < w.minLon - padLon || s.lon > w.maxLon + padLon then false
          else pointToLineDistanceM s.lat s.lon w.coords <= MAX_DIST_M)
      (stations.foldl
        (fun (acc : Array String × Array StationCandidate) s =>
          if acc.1.contains s.name then acc
          else if near s then (acc.1.push s.name, acc.2.push s)
          else acc)
        (#[], #[])).2

/-! ## Guards

`maxAbsLat` is computed over all ways, including the sub-two-vertex ones that
`parseWay` drops, since a dropped way can still widen the longitude pad.
-/

-- lineBaseToken: the qualifier strip.
#guard lineBaseToken "Metropolitan Line" == "Metropolitan"
#guard lineBaseToken "Jubilee line: Stanmore → Stratford" == "Jubilee"
#guard lineBaseToken "Circle and District lines" == "Circle and District"
#guard lineBaseToken "Bakerloo" == "Bakerloo"
-- `\s+` is required, so a label that is the word keeps it.
#guard lineBaseToken "Lines" == "Lines"
#guard lineBaseToken "Line" == "Line"
-- `\b` after `lines?`: neither the greedy nor the backtracked arm reaches a boundary.
#guard lineBaseToken "Northern linesman" == "Northern linesman"
-- Not `line` at all — the shared prefix `li` must not be enough.
#guard lineBaseToken "Docklands Light Railway" == "Docklands Light Railway"
-- Greedy `\s+` spans the whole run; the first match wins and `.*$` eats the rest.
#guard lineBaseToken "Metropolitan   Line" == "Metropolitan"
#guard lineBaseToken "A Line B Line" == "A"
#guard lineBaseToken "   Metropolitan Line   " == "Metropolitan"
-- A label that strips to nothing — `railRelationsForLine` must then match nobody.
#guard lineBaseToken " Line" == ""
#guard lineBaseToken "" == ""
#guard lineBaseToken "Victoria Line" == "Victoria"
#guard lineBaseToken "Circle and District Lines" == "Circle and District"
#guard lineBaseToken "North London line" == "North London"
-- `.*$` eats the parenthetical, so a branch name collapses to the bare line.
#guard lineBaseToken "Northern Line (Bank Branch)" == "Northern"
#guard lineBaseToken "Northern Line (Charing Cross Branch) Southbound" == "Northern"
#guard lineBaseToken "Victoria Line Northbound" == "Victoria"
-- No whitespace-preceded "line" at all: returned whole.
#guard lineBaseToken "514a" == "514a"
#guard lineBaseToken "Belsize Fast Tunnel" == "Belsize Fast Tunnel"
#guard lineBaseToken "SPC1" == "SPC1"
-- `\s+` cannot match before position 0, so a leading "Line" is not a qualifier.
#guard lineBaseToken "Line 1" == "Line 1"
-- The word boundary: "Lineside" is not "line".
#guard lineBaseToken "Wembley Lineside Path" == "Wembley Lineside Path"
-- First match wins, and it takes everything after it.
#guard lineBaseToken "A Line and B Line" == "A"
-- An en dash is neither whitespace nor a word char here.
#guard lineBaseToken "London–Aylesbury Line" == "London–Aylesbury"
-- Strips to empty: matches nothing rather than everything.
#guard lineBaseToken " Line" == ""

private def mirrorNames : Array String :=
  #["Victoria Line", "Victoria Line Northbound", "Bakerloo Line", "North London line",
    "North London Line Connection", "Circle and District Lines", "Metropolitan Line"]

#guard lineNamesMatching "Victoria Line" mirrorNames == #["Victoria Line", "Victoria Line Northbound"]
-- The directional variant expands to the same set — which is why candidates
-- derived from a day's own way names cover the labels the pipeline asks about.
#guard lineNamesMatching "Victoria Line Northbound" mirrorNames == lineNamesMatching "Victoria Line" mirrorNames
#guard lineNamesMatching "North London line" mirrorNames == #["North London line", "North London Line Connection"]
-- Matching is case-insensitive on both sides.
#guard lineNamesMatching "VICTORIA LINE" mirrorNames == #["Victoria Line", "Victoria Line Northbound"]
#guard lineNamesMatching "Jubilee Line" mirrorNames == #[]
#guard lineNamesMatching " Line" mirrorNames == #[]

/-! A north-south line at longitude 0, from which metric distances are easy to
read: at latitude 0 a degree of longitude is `M_PER_DEG_LAT` metres. -/

private def nsWay : WayGeometry := ⟨#[(-0.01, 0.0), (0.01, 0.0)]⟩

-- On the line.
#guard pointToLineDistanceM 0.0 0.0 nsWay.coords == 0.0
-- 200 m east: within the bar.
#guard (pointToLineDistanceM 0.0 (200.0 / 111_320.0) nsWay.coords - 200.0).abs < 1e-6
-- 400 m east: outside it.
#guard (pointToLineDistanceM 0.0 (400.0 / 111_320.0) nsWay.coords - 400.0).abs < 1e-6
-- Past the end, so the projection clamps to the endpoint rather than the line.
#guard pointToLineDistanceM 0.02 0.0 nsWay.coords > 1000.0
-- A one-vertex way is infinitely far, not zero.
#guard pointToLineDistanceM 0.0 0.0 #[(0.0, 0.0)] == (1.0 / 0.0)
#guard pointToLineDistanceM 0.0 0.0 #[] == (1.0 / 0.0)
-- A degenerate two-vertex way (len2 == 0) takes the `t = 0` branch.
#guard pointToLineDistanceM 0.0 0.0 #[(0.0, 0.0), (0.0, 0.0)] == 0.0

private def stations : Array StationCandidate :=
  #[⟨"On It", 0.0, 0.0⟩,
    ⟨"Just Inside", 0.005, 250.0 / 111_320.0⟩,
    ⟨"Just Outside", 0.005, 350.0 / 111_320.0⟩,
    ⟨"Far Away", 0.0, 5000.0 / 111_320.0⟩]

#guard (filterStationsByLineProximity stations #[nsWay]).map (·.name) == #["On It", "Just Inside"]
-- Input order is preserved, not distance order: "On It" is nearer but the
-- answer would read the same either way, so the case that pins it is a reversed
-- input, where a distance sort would flip the pair.
#guard (filterStationsByLineProximity stations.reverse #[nsWay]).map (·.name) == #["Just Inside", "On It"]
-- Dedupe is by name and keeps the first occurrence, so a second node of the
-- same station — the shape `dedupeStationsByName` exists for — cannot double up.
#guard (filterStationsByLineProximity
    (#[⟨"On It", 0.0, 0.0⟩, ⟨"On It", 0.002, 0.0⟩] : Array StationCandidate) #[nsWay]).size == 1
-- No ways, or no stations: empty, and never a throw.
#guard filterStationsByLineProximity stations #[] == #[]
#guard filterStationsByLineProximity #[] #[nsWay] == #[]
-- Every way sub-two-vertex: the parsed set is empty and the answer is too.
#guard filterStationsByLineProximity stations #[⟨#[(0.0, 0.0)]⟩] == #[]

end Verified.Geo.LineStations
