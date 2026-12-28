import Verified.FloatConst
/-!
# What his habits count

The visits his habits are learned from, counted per kind of place (`priorsApart`), and
the opening hours of a venue as evidence (`hoursScore`): `Verified.Geo.SoftVenue` learns
and judges by them, and names the stays.

The open fraction (`Verified.Geo.OpeningHours` over the stay) and the venue-local
hour arrive resolved from the shell, being tz work.

UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Geo.VenuePrior

/-! ## Shapes -/

/-- A candidate place near the stay. Mirrors `NearbyLandmark`, with opening
    hours already reduced to an open-fraction by the shell. -/
structure Landmark where
  name : String
  /-- `"amenity" | "tourism" | "leisure" | "shop" | "place" | "highway"`. -/
  type : String
  subtype : String
  distanceM : Float
  /-- Fraction of the stay the venue was open; `none` = no evidence. -/
  openFraction : Option Float := none
  /-- A large institution whose mapped footprint encloses the query point. -/
  enclosing : Bool := false
  deriving Inhabited, BEq

/-- The stay being explained. `localHour` is shell-resolved from the tz. -/
structure StayShape where
  startUnix : Int
  endUnix : Int
  /-- Local hour (0–23, venue tz) of the stay midpoint. -/
  localHour : Int
  deriving Inhabited

/-- Per-venue-type visit statistics mined from the user's stay history. -/
structure VenueTypeStats where
  visits : Float
  /-- Visit mass per dwell bucket (sums to `visits`). -/
  dwell : List Float
  /-- Visit mass per local hour (24 entries, sums to `visits`). -/
  hours : List Float
  deriving Inhabited, BEq

/-- His visits counted per kind of place, in the order the kinds came. -/
structure VenuePriors where
  bySubtype : List (String × VenueTypeStats)
  totalVisits : Float
  deriving Inhabited, BEq

/-! ## Calibration -/

def HOURS_OPEN_NATS : Float := 0.7
def HOURS_CLOSED_NATS : Float := -2.5
def DWELL_PSEUDO_VISITS : Float := 4
def HOUR_PSEUDO_VISITS : Float := 8
/-- So near a venue he is at its door. -/
def NEAR_FIELD_DECISIVE_M : Float := 12

/-- Boundaries (minutes) between dwell buckets: errand <10, short 10–40,
    meal/appointment 40–150, long 150+. -/
def DWELL_BUCKET_BOUNDS_MIN : List Float := [10, 40, 150]
def DWELL_BUCKETS : Nat := 4

def VENUE_TYPES : List String := ["amenity", "tourism", "shop"]

/-- Which dwell bucket a duration falls in. -/
def dwellBucket (durationSec : Float) : Nat := Id.run do
  let minutes := durationSec / 60
  for i in [0 : DWELL_BUCKET_BOUNDS_MIN.length] do
    if decide (minutes < DWELL_BUCKET_BOUNDS_MIN.getD i 0) then return i
  return DWELL_BUCKET_BOUNDS_MIN.length

/-! ## Scoring -/

/-- Opening-hours evidence from an already-resolved open fraction: fully open
    is mild support, fully closed is strong but out-votable counter-evidence.
    `none` in ⇒ `none` out (no evidence, NOT closed). -/
def hoursScore (openFraction : Option Float) : Option Float :=
  openFraction.map (fun frac => HOURS_CLOSED_NATS + frac * (HOURS_OPEN_NATS - HOURS_CLOSED_NATS))

/-! ## What his habits are counted from -/

private def emptyStats : VenueTypeStats :=
  ⟨0, List.replicate DWELL_BUCKETS 0, List.replicate 24 0⟩

private def bumpAt (xs : List Float) (i : Nat) (by_ : Float) : List Float :=
  xs.zipIdx.map (fun (v, j) => if j == i then v + by_ else v)

/-- Add `r` visits' worth of mass at `(bucket, hour)` to `key`, appending a
    fresh entry when absent, keeping insertion order. -/
private def bumpStats (tbl : List (String × VenueTypeStats)) (key : String)
    (bucket hour : Nat) (r : Float) : List (String × VenueTypeStats) :=
  if tbl.any (fun (k, _) => k == key) then
    tbl.map (fun (k, s) =>
      if k == key then (k, ⟨s.visits + r, bumpAt s.dwell bucket r, bumpAt s.hours hour r⟩) else (k, s))
  else
    tbl ++ [(key, ⟨r, bumpAt emptyStats.dwell bucket r, bumpAt emptyStats.hours hour r⟩)]

/-- A visit's share at one venue near it: the kind of place, when, how long and at
    what hour, and how much of the visit it holds. -/
structure PriorEvent where
  subtype : String
  startUnix : Int
  dwell : Nat
  hour : Nat
  weight : Float
  deriving Inhabited, BEq

/-- Every event counted. -/
def priorsOfEvents (events : List PriorEvent) : VenuePriors :=
  let bySubtype := events.foldl (fun t e => bumpStats t e.subtype e.dwell e.hour e.weight) []
  ⟨bySubtype, events.foldl (fun t e => t + e.weight) 0⟩

/-- How far from a day his visits still tell his habits on it: half a year. Over the
    four and a half years there are, ten of the confirmed stays' names were wrong
    instead of six. -/
def HABITS_REACH_S : Int := 180 * 86400

/-- The visits of the days around a day, `[fromUnix, toUnix)`, counted: earlier and
    later alike, and not its own stays, which, learned from the same fixes, would
    vouch for themselves. -/
def priorsApart (events : List PriorEvent) (fromUnix toUnix : Int) : VenuePriors :=
  priorsOfEvents (events.filter fun e =>
    (decide (fromUnix - HABITS_REACH_S ≤ e.startUnix) && decide (e.startUnix < fromUnix))
      || (decide (toUnix ≤ e.startUnix) && decide (e.startUnix < toUnix + HABITS_REACH_S)))

/-! ## Guards -/

/-! ### Helpers -/

#guard dwellBucket 0 == 0
#guard dwellBucket 59 == 0
#guard dwellBucket 600 == 1
#guard dwellBucket 601 == 1
#guard dwellBucket 2400 == 2
#guard dwellBucket 2401 == 2
#guard dwellBucket 9000 == 3
#guard dwellBucket 100000 == 3

/-! ### The visits counted -/

private def visited : List PriorEvent :=
  [⟨"cafe", 1000, 1, 10, 1⟩, ⟨"cafe", 2000, 2, 11, 0.5⟩, ⟨"pub", 2000, 2, 11, 0.5⟩, ⟨"restaurant", 9000, 2, 19, 1⟩]
#guard (priorsOfEvents visited).totalVisits == 3
#guard (priorsOfEvents visited).bySubtype.map (·.1) == ["cafe", "pub", "restaurant"]
#guard match (priorsOfEvents visited).bySubtype with
       | (_, s) :: _ => s.visits == 1.5 && s.dwell == [0, 1, 0.5, 0] && s.hours.getD 10 0 == 1 && s.hours.getD 11 0 == 0.5
       | [] => false
#guard (priorsOfEvents []).totalVisits == 0
-- A day apart: the stays before it and after count, its own do not.
#guard (priorsApart visited 2000 9000).totalVisits == 2
#guard (priorsApart visited 2000 9000).bySubtype.map (·.1) == ["cafe", "restaurant"]
#guard priorsApart visited 0 0 == priorsOfEvents visited
-- Nor does a visit of another year.
#guard (priorsApart visited (9000 + HABITS_REACH_S) (9001 + HABITS_REACH_S)).totalVisits == 1

end Verified.Geo.VenuePrior
