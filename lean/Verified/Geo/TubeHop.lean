import Verified.Geo.SegmentMerge
import Verified.Geo.RailRuns
import Verified.Fix
/-!
# Picking a station

`NearbyStation` is a rail station near a coordinate as the OSM adapter reports
it; `rankStations` orders candidates (an entrance node below the station it
belongs to, a preferred name first) and `pickBestStation` takes the best.
Exact. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Geo.TubeHop


/-- A rail station near a coordinate, as the OSM adapter reports it. `lat`/`lon`
are optional for older fixture recordings; `RailRunAnnotate.stationCoord` falls
back to the query point. -/
structure NearbyStation where
  name : String
  subtype : String := "station"
  distanceM : Float
  lat : Option Float := none
  lon : Option Float := none
  deriving Inhabited, BEq, Repr

-- `refinedMode ?? mode` — `SegmentMerge.effectiveMode`, the one definition.
export Verified.Geo.SegmentMerge (effectiveMode)

/-! ## `pickBestStation` -/

/-- Whether a name is an entrance code: a bare capital optionally followed by
one digit (`"A"`, `"B2"`, i.e. `^[A-Z]\d?$`), so `"B22"` and `"a"` are real
names. -/
def isEntranceCode (name : String) : Bool :=
  match name.toList with
  | [c] => c.isUpper
  | [c, d] => c.isUpper && d.isDigit
  | _ => false

/-- What a platform's track is called where the map gives it a name of its own. -/
private def TRACK_WORDS : List String :=
  ["platform", "track", "spoor", "perron", "gleis", "voie", "quai", "vía", "via", "andén", "binario"]

/-- A platform's track or a sign on it, "Spoor 11", "Platform 10 4 car stop": every
large station has one of the name. -/
def isTrackName (name : String) : Bool :=
  match (name.splitOn " ").filter (· != "") with
  | word :: number :: _ => TRACK_WORDS.contains word.toLower && (number.toList.head?).any Char.isDigit
  | _ => false

#guard isTrackName "Spoor 11" && isTrackName "Platform 9b" && isTrackName "Platform 10 4 car stop"
#guard !isTrackName "Métro 4" && !isTrackName "Line 11" && !isTrackName "Quai de la Gare"

/-- A station's name without the platform its node stands for, "Paris Gare du Nord - Voie 3". -/
def withoutTrack (name : String) : String :=
  match (name.splitOn " - ").reverse with
  | last :: station :: rest => if isTrackName last then " - ".intercalate (station :: rest).reverse else name
  | _ => name

#guard withoutTrack "Paris Gare du Nord - Voie 3" == "Paris Gare du Nord"
#guard ["Bruxelles-Central - Brussel-Centraal", "Voie 3", "Baker Street"].all fun n => withoutTrack n == n

def isEntranceLike (s : NearbyStation) : Bool :=
  s.subtype == "subway_entrance" || isEntranceCode s.name

/-- How usable a node is as the name of a station, best (0) first:

* 3 — an entrance: it locates the station but is not it.
* 2 — a `stop_position`: a platform point carrying the operator's platform
  name (the Metropolitan's at St Pancras reads "London St Pancras"). It is
  nearer the boarding fix, so distance alone would name the wrong station.
  And a tram stop: a town's trams stop outside its railway station, nearer the
  street he came by, and a train does not call there. Where a tram system is
  ridden as a railway nothing else is by, and it still names the station.
* 1 — a real station of the wrong subtype when the caller prefers one (only
  the Underground caller, with `"subway"`).
* 0 — a real station, of the preferred subtype if any.

Tier dominates distance entirely. `prefer` applies only among real stations. -/
def stationTier (s : NearbyStation) (prefer : Option String := none) : Nat :=
  if isEntranceLike s then 3
  else if s.subtype == "stop_position" || s.subtype == "tram" then 2
  else match prefer with
    | some p => if s.subtype != p then 1 else 0
    | none => 0

/-- The full ordering `pickBestStation` takes the head of, best first, exported
for `RailRunAnnotate`'s alight sweep, which cuts at tier ≥ 2.

Ties keep input order via the index in the key. Distance is compared with two
strict `<` tests, so a NaN distance also keeps input order. -/
def rankStations (stations : Array NearbyStation) (prefer : Option String := none) :
    Array NearbyStation :=
  let keyed := stations.mapIdx fun i s => (s, i)
  (keyed.toList.mergeSort fun a b =>
    let ta := stationTier a.1 prefer
    let tb := stationTier b.1 prefer
    if ta != tb then ta < tb
    else if a.1.distanceM < b.1.distanceM then true
    else if b.1.distanceM < a.1.distanceM then false
    else a.2 ≤ b.2).toArray.map (·.1)

/-- The best node to name a station by, or `none` when the site offers nothing.
Tiers demote, never discard: an entrance-only site still names its station. -/
def pickBestStation (stations : Array NearbyStation) (prefer : Option String := none) :
    Option NearbyStation :=
  (rankStations stations prefer)[0]?

/-! ## Guards -/

private def st (name : String) (distanceM : Float) (subtype : String := "station") : NearbyStation :=
  { name, subtype, distanceM }

#guard (pickBestStation #[st "Far" 300, st "Near" 50]).map (·.name) == some "Near"
-- An entrance is skipped for a real station however much further away…
#guard (pickBestStation #[st "Entrance" 5 "subway_entrance", st "Real" 400]).map (·.name) == some "Real"
-- …and so is an entrance code name: a bare capital, optionally one digit.
#guard (pickBestStation #[st "A" 5, st "Real" 400]).map (·.name) == some "Real"
#guard (pickBestStation #[st "B2" 5, st "Real" 400]).map (·.name) == some "Real"
-- Two digits, or lowercase, is a real name.
#guard (pickBestStation #[st "B22" 5, st "Real" 400]).map (·.name) == some "B22"
#guard (pickBestStation #[st "a" 5, st "Real" 400]).map (·.name) == some "a"
-- With only entrances the nearest entrance comes back — it still locates the
-- station, so returning nothing would lose the evidence.
#guard (pickBestStation #[st "Entrance" 400 "subway_entrance", st "A" 50]).map (·.name) == some "A"
-- Equal distances keep input order.
#guard (pickBestStation #[st "First" 100, st "Second" 100]).map (·.name) == some "First"
#guard pickBestStation #[] == none

-- A platform position loses to the station node from four times as far away:
-- naming a Metropolitan ride after the Met platform's own tag gave "London St
-- Pancras", a mainline terminus the rider never entered.
#guard (pickBestStation #[st "London St Pancras" 50 "stop_position",
                          st "King's Cross St Pancras" 200]).map (·.name)
  == some "King's Cross St Pancras"
-- …and beats an entrance, so the three tiers are strictly ordered.
#guard (pickBestStation #[st "Gate C" 10 "subway_entrance",
                          st "Platform" 300 "stop_position"]).map (·.name) == some "Platform"
-- The tram stop on the square outside loses to the railway station behind it.
#guard (pickBestStation #[st "Stationsplein" 40 "tram", st "Centraal" 250 "rail"]).map (·.name)
  == some "Centraal"
#guard (pickBestStation #[st "Stationsplein" 40 "tram"]).map (·.name) == some "Stationsplein"
-- With only platforms the nearest platform still answers — tiering demotes, it
-- never discards.
#guard (pickBestStation #[st "Far platform" 300 "stop_position",
                          st "Near platform" 50 "stop_position"]).map (·.name) == some "Near platform"

/-! ### The `prefer` split

Only the Underground caller passes one (`"subway"`). It reorders within the
real-station tier and nowhere else. -/

-- Without it the nearer mainline node wins; with it, the subway node from four
-- times as far.
#guard (pickBestStation #[st "London Euston" 60, st "Euston" 250 "subway"]).map (·.name)
  == some "London Euston"
#guard (pickBestStation #[st "London Euston" 60, st "Euston" 250 "subway"] (some "subway")).map (·.name)
  == some "Euston"
-- It does not rescue a platform: the tier-2 test returns before the split.
#guard (pickBestStation #[st "Platform" 20 "stop_position", st "Station" 400]).map (·.name)
  == some "Station"
#guard (pickBestStation #[st "Platform" 20 "stop_position", st "Station" 400] (some "subway")).map (·.name)
  == some "Station"
-- Among equals distance decides as usual.
#guard (pickBestStation #[st "Far subway" 300 "subway", st "Near subway" 50 "subway"]
          (some "subway")).map (·.name) == some "Near subway"

/-! ### The whole ordering, not just its head

The alight sweep walks the full order and cuts at tier ≥ 2, so the tail is read
too and a change to it must be visible. -/

private def SITE : Array NearbyStation :=
  #[st "Gate A" 5 "subway_entrance", st "Platform 4" 20 "stop_position",
    st "London Terminus" 100, st "Tube Station" 180 "subway", st "B2" 1]

#guard SITE.map (stationTier ·) == #[3, 2, 0, 0, 3]
#guard SITE.map (stationTier · (some "subway")) == #[3, 2, 1, 0, 3]
-- Distance orders within a tier, and only within one: the tier-3 pair sorts
-- "B2" (1 m) before "Gate A" (5 m) while both sit behind the 180 m tube node.
#guard (rankStations SITE).map (·.name)
  == #["London Terminus", "Tube Station", "Platform 4", "B2", "Gate A"]
#guard (rankStations SITE (some "subway")).map (·.name)
  == #["Tube Station", "London Terminus", "Platform 4", "B2", "Gate A"]

end Verified.Geo.TubeHop
