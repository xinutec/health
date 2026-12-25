import Verified.Geo.RefineMode
import Verified.Geo.Velocity
import Verified.Fix
/-!
# OSM enrichment for a moving segment

Sample along the leg, aggregate the ways near it, refine the mode, name the road,
tag the city.

It is in the fold because `vehicleSplit` carves a hidden ride out of a walk
late, and the on-foot remainders inherit enrichment from a window spanning the
ride; `reenrichSplitWalks` sends them back through here. It reads `mode`,
`avgSpeed` and `maxSpeed`, so `walkRemainder` recomputes those first, or the
walk is judged on the ride's speeds.

`nearbyWays` and `reverseGeocode` are lookups the caller supplies; every
decision on their answers is here. UNPROVEN; the guards pin its answers.
-/

namespace Verified.Geo.Enrich

open Verified.Geo.SegmentMerge (Seg)
open Verified.Geo.RefineMode (NearbyWay)
open Verified.Geo.RefineMode (sampleIdxs dedupNearestWays refineModeLegacyCascade
  rejectImplausibleDriving Plausible)

/-! ## City, from two reverse geocodes -/

/-- The `address` object of a Nominatim reverse-geocode: the five city-like
fields `extractCity` walks, and the rest the venue namers read
(`Verified.Geo.BestPlace`). One record, as the response has one shape.

A field can be absent or empty: `hasSpecificVenue` treats empty as absent, while
`nominatimVenueName` takes the first present field, empty included. -/
structure Address where
  amenity : Option String := none
  tourism : Option String := none
  leisure : Option String := none
  shop : Option String := none
  building : Option String := none
  houseNumber : Option String := none
  road : Option String := none
  pedestrian : Option String := none
  neighbourhood : Option String := none
  suburb : Option String := none
  stateDistrict : Option String := none
  city : Option String := none
  town : Option String := none
  village : Option String := none
  municipality : Option String := none
  deriving Inhabited, BEq, Repr

/-- Metro areas whose administrative subdivisions are not useful as timeline
headers — London's 33 boroughs all live inside Greater London and the user thinks
of them as "London". -/
def METROPOLITAN_AREAS : List String :=
  ["Greater London", "Greater Manchester", "Île-de-France"]

/-- Cities that are a subdivision of a metro and should display as the metro. 31
of London's boroughs return `Greater London` from Nominatim directly; these two
are historic cities in their own right and need saying. -/
def SUBDIVISION_TO_METRO : List (String × String) :=
  [("City of Westminster", "Greater London"), ("City of London", "Greater London")]

/-- Best "city" name from one reverse geocode. Nominatim fills exactly one of
`city` / `town` / `village` / `municipality` depending on admin level and
population, so they are walked in preference order. -/
def extractCity : Option Address → Option String
  | none => none
  | some a =>
    -- A recognised metro out-ranks the city: one London day under one header,
    -- rather than split into "City of Westminster" / "Greater London".
    if a.stateDistrict.any (METROPOLITAN_AREAS.contains ·) then a.stateDistrict
    else
      match a.city.orElse fun _ => a.town.orElse fun _ => a.village.orElse fun _ =>
          a.municipality with
      | none => none
      | some raw =>
        match SUBDIVISION_TO_METRO.find? (·.1 == raw) with
        | some (_, metro) => some metro
        | none => some raw

/-- The city two reverse-geocoded points agree on, else none. A walk inside one
city earns a city header; a drive between two cities stays untagged and reads as
a transit between groups. -/
def commonCity (a b : Option Address) : Option String :=
  let ca := extractCity a
  match ca with
  | none => none
  | some _ => if ca == extractCity b then ca else none

/-! ## The enrichment -/

/-- How many points along the leg are sampled for ways, so the OSM evidence
reflects the whole route rather than wherever the centroid happens to land. -/
def N_SAMPLES : Nat := 5

/-- Zoom for the endpoint reverse geocodes. City needs area-level truth, so this
is 16 rather than the building-level 18 the venue namers use. -/
def CITY_ZOOM : Int := 16

/-- A ~110 m grid (halves up) for the city lookup key, so habitual endpoints
share a cached cell instead of a live Nominatim call per day. A boundary
crossing a cell is absorbed by requiring both endpoints to agree. -/
def cityGrid (n : Float) : Float := Float.floor (n * 1000 + 0.5) / 1000

/-- How many fixes of one leg `roadsByTime` asks the ways at, at most: every
fix of a walk at a fix a second for four minutes, or a minute for four hours. -/
def ROAD_SAMPLES_MAX : Nat := 240

/-- A Kalman fix as this reads it: the leg's own points, in time order. -/
abbrev Pt := Verified.GeoFix

/-- A railway names a train leg only when it lies near at least half the leg's
    sampled points: the pick is the nearest railway merged across samples, so a
    long ride leaving the mapped network could take one sample's tube line. An
    unsupported name is dropped and the leg stays a train; other picks pass. -/
def railNameSupported (r : Verified.Geo.RefineMode.ModeRefinement) (wayResults : Array (Array NearbyWay)) :
    Option String :=
  match r.wayName with
  | none => none
  | some n =>
    if r.mode != "train" then some n
    else
      let support := wayResults.foldl (fun c ws =>
        if ws.any (fun w => w.type == "railway" && w.name == some n) then c + 1 else c) 0
      if support * 2 ≥ wayResults.size then some n else none

-- One sample in five near the named line: a long ride that left the mapped
-- network keeps its train mode and loses the name. Three in five keep it; a
-- non-train pick is not this rule's.
private def rw (n : String) : NearbyWay := { type := "railway", subtype := "subway", name := some n }
private def trainPick : Verified.Geo.RefineMode.ModeRefinement :=
  { mode := "train", confidence := "high", reason := "on subway", wayName := some "Circle Line" }
#guard railNameSupported trainPick #[#[rw "Circle Line"], #[], #[], #[], #[]] == none
#guard railNameSupported trainPick
  #[#[rw "Circle Line"], #[rw "Circle Line"], #[rw "Circle Line"], #[], #[]] == some "Circle Line"
#guard railNameSupported { trainPick with mode := "driving" } #[#[], #[], #[]] == some "Circle Line"

/-- Enrich one moving segment from its own geometry; `none` for a leg with no
points. `refinedMode`, `refinedReason` and `wayName` are always written (`none`
clears an inherited label); `city` and `roadCorridorFraction` only when present,
so an unresolved city keeps the old one. -/
def enrichMovingSegment
    (waysLookup : Float → Float → Array NearbyWay)
    (geocode : Float → Float → Int → Option Address)
    (seg : Seg) (segPoints : Array Pt) : Option Seg :=
  if h0 : segPoints.size = 0 then none else
  let n := segPoints.size
  let sampleCount := min N_SAMPLES n
  -- Asked once per sample, read twice below. Every sample index is below `n`
  -- by construction; one that is not asks nothing.
  let wayResults := (sampleIdxs n sampleCount).filterMap fun i =>
    (segPoints[i]?).map fun p => waysLookup p.lat p.lon
  let aggregated := dedupNearestWays wayResults
  -- `computeRoadNearestFraction` reads only distance/type/subtype, so the ways
  -- narrow to its record. Per sample, not per deduped way: the fraction counts
  -- how many sample points had a road nearer than any rail.
  let roadCorridorFraction := Verified.Geo.Velocity.computeRoadNearestFraction
    (wayResults.toList.map fun ways => ways.toList.map fun w =>
      ({ distanceM := w.distanceM, type := w.type, subtype := w.subtype } :
        Verified.Geo.RailRoadProximity.NearbyWay))
  let first := segPoints[0]'(by omega)
  let last := segPoints[segPoints.size - 1]'(by omega)
  let startPlace := geocode (cityGrid first.lat) (cityGrid first.lon) CITY_ZOOM
  let endPlace := geocode (cityGrid last.lat) (cityGrid last.lon) CITY_ZOOM
  let refined0 := refineModeLegacyCascade seg.mode seg.avgSpeed aggregated
  let refined := { refined0 with wayName := railNameSupported refined0 wayResults }
  let plausible := rejectImplausibleDriving
    ({ mode := refined.mode, wayName := refined.wayName } : Plausible) seg.maxSpeed aggregated
  let movingCity := commonCity startPlace endPlace
  some { seg with
    -- Temper motion-only confidence by the corridor evidence: a "driving" leg
    -- the GPS shows off any road is ambiguous (could be rail), so it should not
    -- read a confident 100% car.
    confidence := Verified.Geo.Segments.roadSupportedConfidence plausible.mode seg.confidence
      roadCorridorFraction
    refinedMode := some plausible.mode
    refinedReason := some (plausible.reason.getD refined.reason)
    wayName := plausible.wayName
    -- Truthiness, not presence: an empty city name leaves the existing one
    -- standing.
    city := match movingCity with | some c => if c == "" then seg.city else some c
                                  | none => seg.city
    roadCorridorFraction := roadCorridorFraction.orElse fun _ => seg.roadCorridorFraction }


/-- A leg's roads by time, `composeWayName`'s input: at every k-th fix the
nearest named highway, weighted by the seconds to the next sampled fix (the last
to `endTs`), summed per name. Picking by sample count would name the same walk
differently for different fix sets. -/
def roadsByTime (waysLookup : Float → Float → Array NearbyWay) (pts : Array Pt) (endTs : Int) :
    Array (String × Float) :=
  let n := pts.size
  let k := max 1 ((n + ROAD_SAMPLES_MAX - 1) / ROAD_SAMPLES_MAX)
  let sampled : Array Pt := (Array.range ((n + k - 1) / k)).filterMap fun j => pts[j * k]?
  sampled.zipIdx.foldl (init := (#[] : Array (String × Float))) fun out pj =>
    let p : Pt := pj.1
    let nextTs : Int := match sampled[pj.2 + 1]? with | some q => q.ts | none => endTs
    let w := Float.ofInt (nextTs - p.ts)
    match (if w > 0 then nearestRoad (waysLookup p.lat p.lon) else none) with
    | none => out
    | some r =>
      let name := r.name.getD ""
      match out.findIdx? (·.1 == name) with
      | some ix => out.modify ix fun c => (c.1, c.2 + w)
      | none => out.push (name, w)
where
  /-- A way without a distance ranks behind every way with one. -/
  FAR_M : Float := 1e9
  /-- A road for cars goes by its number (M4, A 5); a station's stairs and corridors
  carry one that is on no sign (F59, TR08). -/
  byNumber (subtype : String) : Bool :=
    ["motorway", "trunk", "primary", "secondary", "tertiary", "unclassified"].any
      fun (road : String) => subtype.startsWith road
  /-- The nearest named highway among `ways`. -/
  nearestRoad (ways : Array NearbyWay) : Option NearbyWay :=
    ways.foldl (init := none) fun (best : Option NearbyWay) (way : NearbyWay) =>
      if way.type != "highway" || way.name.isNone || (way.numbered && !byNumber way.subtype) then best else
      match best with
      | none => some way
      | some b => if way.distanceM.getD FAR_M < b.distanceM.getD FAR_M then some way else best

/-! ## Guards -/

section EnrichGuards

private def addr (sd c t v m : Option String) : Address :=
  { stateDistrict := sd, city := c, town := t, village := v, municipality := m }
private def N : Option String := none

#guard extractCity none == N
-- The metro out-ranks the city.
#guard extractCity (some (addr (some "Greater London") (some "City of Westminster") N N N))
  == some "Greater London"
-- An unrecognised state_district falls through to the city cascade.
#guard extractCity (some (addr (some "Gelderland") N (some "Arnhem") N N)) == some "Arnhem"
-- The two boroughs that need the explicit mapping.
#guard extractCity (some (addr N (some "City of London") N N N)) == some "Greater London"
#guard extractCity (some (addr N (some "Amsterdam") N N N)) == some "Amsterdam"
-- Preference order, and the honest blank when none of the four is present.
#guard extractCity (some (addr N N N (some "Otterlo") N)) == some "Otterlo"
#guard extractCity (some (addr N N N N (some "Ede"))) == some "Ede"
#guard extractCity (some (addr N N N N N)) == N

private def london : Option Address := some (addr (some "Greater London") N N N N)
private def arnhem : Option Address := some (addr N (some "Arnhem") N N N)
#guard commonCity london london == some "Greater London"
#guard commonCity london arnhem == N
#guard commonCity london none == N
#guard commonCity none none == N

-- `Math.round` is round-half-toward-+∞, which is not symmetric about zero: the
-- .0005 case rounds up on both signs, so a southern-hemisphere or western
-- coordinate lands on a different cell edge than its mirror.
#guard cityGrid 51.5024999 == 51.502
#guard cityGrid 51.5025 == 51.503
#guard cityGrid (-0.1235) == -0.123
#guard cityGrid (-0.1236) == -0.124

-- Evenly spaced sampling, including the degenerate runs
-- `max(1, sampleCount - 1)` guards.
#guard sampleIdxs 9 5 == #[0, 2, 4, 6, 8]
#guard sampleIdxs 10 5 == #[0, 2, 4, 6, 9]
#guard sampleIdxs 3 3 == #[0, 1, 2]
#guard sampleIdxs 1 1 == #[0]

-- `roadsByTime`: the nearest named highway per fix, weighted by the time to
-- the next fix; the last fix carries the time to the leg's end.
private def roadA : NearbyWay := { type := "highway", subtype := "residential", name := some "A Road", distanceM := some 5 }
private def roadB : NearbyWay := { type := "highway", subtype := "footway", name := some "B Road", distanceM := some 3 }
private def rail : NearbyWay := { type := "railway", subtype := "rail", name := some "Main Line", distanceM := some 1 }
private def waysAt (_lat lon : Float) : Array NearbyWay :=
  if lon < 0.5 then #[rail, roadA] else #[rail, roadB, roadA]
private def fixAt (ts : Int) (lon : Float) : Pt := { ts, lat := 51.5, lon }
#guard roadsByTime waysAt #[fixAt 0 0.1, fixAt 60 0.1, fixAt 120 0.9, fixAt 180 0.9] 300
  == #[("A Road", 120), ("B Road", 180)]
#guard Verified.Geo.SegmentMerge.composeWayName
  (roadsByTime waysAt #[fixAt 0 0.1, fixAt 60 0.1, fixAt 120 0.9, fixAt 180 0.9] 300)
  == some "B Road, A Road"
#guard roadsByTime waysAt #[] 300 == #[]
-- The stairs' number is no street he walked along; the motorway's is.
#guard (["steps", "motorway"].map fun s => (roadsByTime (fun _ _ => #[{ roadB with subtype := s, name := some "TR08", numbered := true }, roadA])
  #[fixAt 0 0.1] 60).map (·.1)) == [#["A Road"], #["TR08"]]

end EnrichGuards

end Verified.Geo.Enrich
