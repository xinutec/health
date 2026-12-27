import Verified.FloatConst
/-!
# Venues near a stay: the ranking that labels a place, and what his habits count

* `rankVenues`: the venues near a stay by summed evidence in nats, which the
  miner's label vote reads (`Verified.Geo.FocusMining`): distance, a Gaussian in
  metres, gentle in the GPS noise; a fixed offset for a venue over an area; its
  opening hours, open a weak support, closed strong but out-votable, a missing or
  unparseable tag no evidence.
* `priorsApart`: the visits his habits are learned from, counted per kind of place
  (`Verified.Geo.SoftVenue` learns and judges by them, and names the stays).

The open fraction (`Verified.Geo.OpeningHours` over the stay) and the venue-local
hour arrive resolved from the shell, being tz work. The last-resort tie-break is
ASCII collation ({@link collateAscii}), reached only when two candidates agree bit
for bit on everything else.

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

structure VenueScoreParts where
  distance : Float
  venue : Float
  /-- `none` when the tag is absent/unparseable or there is no stay context. -/
  hours : Option Float
  deriving Inhabited, BEq

structure VenueCandidateScore where
  landmark : Landmark
  total : Float
  parts : VenueScoreParts
  /-- Qualified for near-field dominance: ranked above every non-near-field
      candidate whatever `total`. When the winner has it, the summed evidence
      did not decide. -/
  nearField : Bool
  deriving Inhabited

/-! ## Calibration -/

def DISTANCE_SIGMA_M : Float := 40
def VENUE_OVER_AREA_NATS : Float := 1.5
def HOURS_OPEN_NATS : Float := 0.7
def HOURS_CLOSED_NATS : Float := -2.5
def DWELL_PSEUDO_VISITS : Float := 4
def HOUR_PSEUDO_VISITS : Float := 8
def NEAR_FIELD_DECISIVE_M : Float := 12
/-- Honest-label floor: below this no nearby candidate is a plausible
    destination, and the stay casts no vote. -/
def VENUE_RANK_FLOOR_NATS : Float := -1.5

/-- Boundaries (minutes) between dwell buckets: errand <10, short 10–40,
    meal/appointment 40–150, long 150+. -/
def DWELL_BUCKET_BOUNDS_MIN : List Float := [10, 40, 150]
def DWELL_BUCKETS : Nat := 4

def VENUE_TYPES : List String := ["amenity", "tourism", "shop"]
/-- Maximum distance (m) at which a landmark is the place the stay is at, for
    the amenity vote; beyond it the stay is only near it. A typical urban
    building footprint, and the same as `LODGING_MAX_DIST_M`. -/
def VENUE_VOTE_MAX_DIST_M : Float := 50

/--
The amenity vote's gate: a landmark may name a cluster only if it is a real
venue type close enough to be where the stay was. A park, a pedestrian way or a
café 80 m off name an area; no label beats one the user was never inside. Takes
the two fields so both landmark shapes can ask. Mining-only, so its guards are
its only check.
-/
def isLabelWorthyVenue (type : String) (distanceM : Float) : Bool :=
  VENUE_TYPES.contains type && decide (distanceM ≤ VENUE_VOTE_MAX_DIST_M)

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

/-! ### ASCII collation

Punctuation and space below digits below letters; letters case-folded, a tie
broken lowercase first. -/

private def isAsciiUpper (c : Char) : Bool := c ≥ 'A' && c ≤ 'Z'
private def isAsciiLower (c : Char) : Bool := c ≥ 'a' && c ≤ 'z'
private def isAsciiDigit (c : Char) : Bool := c ≥ '0' && c ≤ '9'

/-- Primary weight: class (0 = punctuation/space, 1 = digit, 2 = letter) then
    the case-folded character within the class. -/
private def primaryWeight (c : Char) : Nat × Nat :=
  if isAsciiUpper c then (2, c.toNat + 32)
  else if isAsciiLower c then (2, c.toNat)
  else if isAsciiDigit c then (1, c.toNat)
  else (0, c.toNat)

/-- Tertiary weight: lowercase (and non-letters) before uppercase. -/
private def caseWeight (c : Char) : Nat := if isAsciiUpper c then 1 else 0

private def cmpNat (a b : Nat) : Int := if a < b then -1 else if a > b then 1 else 0

private def cmpPrimary : List Char → List Char → Int
  | [], [] => 0
  | [], _ :: _ => -1
  | _ :: _, [] => 1
  | a :: as, b :: bs =>
    let (ca, wa) := primaryWeight a
    let (cb, wb) := primaryWeight b
    if ca != cb then cmpNat ca cb
    else if wa != wb then cmpNat wa wb
    else cmpPrimary as bs

private def cmpCase : List Char → List Char → Int
  | [], [] => 0
  | [], _ :: _ => -1
  | _ :: _, [] => 1
  | a :: as, b :: bs =>
    let wa := caseWeight a
    let wb := caseWeight b
    if wa != wb then cmpNat wa wb else cmpCase as bs

/-- `a.localeCompare b` for ASCII: −1 / 0 / 1. -/
def collateAscii (a b : String) : Int :=
  let la := a.toList
  let lb := b.toList
  let p := cmpPrimary la lb
  if p != 0 then p else cmpCase la lb

/-! ### `rankVenues` -/

private def isVenueType (l : Landmark) : Bool := VENUE_TYPES.contains l.type

/-- Stable insertion into a list already ordered by `before`: `x` lands before
    the first element it strictly precedes, so ties keep input order. -/
private def insertBy (before : VenueCandidateScore → VenueCandidateScore → Bool)
    (x : VenueCandidateScore) : List VenueCandidateScore → List VenueCandidateScore
  | [] => [x]
  | y :: ys => if before x y then x :: y :: ys else y :: insertBy before x ys

private def sortStable (before : VenueCandidateScore → VenueCandidateScore → Bool)
    (xs : List VenueCandidateScore) : List VenueCandidateScore :=
  xs.foldl (fun acc x => insertBy before x acc) []

/--
Rank landmark candidates for a stay, best first. Without a `stay` its hours say
nothing. Enclosing institutions outrank everything; a real point venue inside
`NEAR_FIELD_DECISIVE_M` outranks any farther one unless its hours say closed, when
the scored ranking decides.
-/
def rankVenues (landmarks : List Landmark) (stay : Option StayShape) : List VenueCandidateScore :=
  let isNearField := fun (l : Landmark) =>
    if !isVenueType l || decide (l.distanceM > NEAR_FIELD_DECISIVE_M) then false
    else match (if stay.isSome then hoursScore l.openFraction else none) with
         | none => true
         | some h => decide (h ≥ 0)
  let scored := landmarks.map (fun l =>
    let distance := -0.5 * (l.distanceM / DISTANCE_SIGMA_M) ^ 2
    let venue := if isVenueType l then VENUE_OVER_AREA_NATS else 0
    let hours := if stay.isSome then hoursScore l.openFraction else none
    let total := distance + venue + hours.getD 0
    ({ landmark := l,
       total := total,
       parts := ⟨distance, venue, hours⟩,
       nearField := isNearField l } : VenueCandidateScore))
  sortStable (fun a b =>
    let ea := a.landmark.enclosing
    let eb := b.landmark.enclosing
    if ea != eb then ea
    else
      let na := a.nearField
      let nb := b.nearField
      if na != nb then na
      -- Two near-field venues: one known open beats one OSM has no hours for,
      -- since inside 12 m the metres are GPS noise. Otherwise the nearer one;
      -- the summed evidence was refuted here (it broke two confirmed dinners).
      else if na && nb && a.parts.hours.isSome != b.parts.hours.isSome then
        a.parts.hours.isSome
      else if na && nb && a.landmark.distanceM != b.landmark.distanceM then
        decide (a.landmark.distanceM < b.landmark.distanceM)
      else if a.total != b.total then decide (a.total > b.total)
      else if a.landmark.distanceM != b.landmark.distanceM then
        decide (a.landmark.distanceM < b.landmark.distanceM)
      else decide (collateAscii a.landmark.name b.landmark.name < 0)) scored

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

open Verified.FloatConst (approx)
private def approxO : Option Float → Option Float → Bool
  | none, none => true
  | some a, some b => approx a b
  | _, _ => false

/-! ### Helpers -/

#guard dwellBucket 0 == 0
#guard dwellBucket 59 == 0
#guard dwellBucket 600 == 1
#guard dwellBucket 601 == 1
#guard dwellBucket 2400 == 2
#guard dwellBucket 2401 == 2
#guard dwellBucket 9000 == 3
#guard dwellBucket 100000 == 3

/-! ### ASCII collation -/

#guard collateAscii "a" "B" == -1
#guard collateAscii "B" "a" == 1
#guard collateAscii "Apple" "apple" == 1
#guard collateAscii "apple" "Apple" == -1
#guard collateAscii "The Library" "Urban Social" == -1
#guard collateAscii "Zebra" "apple" == 1
#guard collateAscii "Beta" "Zebra" == -1
#guard collateAscii "10 Downing" "2 Downing" == -1
#guard collateAscii "cafe" "cafe" == 0
-- Punctuation < digits < letters, which is NOT codepoint order.
#guard collateAscii "A" "1" == 1
#guard collateAscii "1" "A" == -1
#guard collateAscii "A" "_" == 1
#guard collateAscii "_" "A" == -1
#guard collateAscii "Cafe Rouge" "Cafe-Rouge" == -1
#guard collateAscii "St. Pancras" "St Pancras" == 1
#guard collateAscii "St Pancras" "StPancras" == -1
#guard collateAscii "a b" "ab" == -1
#guard collateAscii "a" "a " == -1
#guard collateAscii "Co-op" "Coop" == -1
#guard collateAscii "O'Neill" "ONeill" == -1
#guard collateAscii "3" "10" == 1
#guard collateAscii "Z" "a" == 1
#guard collateAscii "z" "A" == 1

/-! ### `rankVenues`: distance and venue -/

private def LM (name type subtype : String) (d : Float) : Landmark := ⟨name, type, subtype, d, none, false⟩
private def names (cs : List VenueCandidateScore) : List String := cs.map (·.landmark.name)

-- A venue beats an area at comparable distance...
#guard names (rankVenues [LM "Cafe" "amenity" "cafe" 30, LM "Park" "leisure" "park" 10] none)
       == ["Cafe", "Park"]
-- ...but not across a big distance gap.
#guard names (rankVenues [LM "Cafe" "amenity" "cafe" 95, LM "Park" "leisure" "park" 5] none)
       == ["Park", "Cafe"]
#guard match rankVenues [LM "Cafe" "amenity" "cafe" 30, LM "Park" "leisure" "park" 10] none with
       | c :: p :: [] => approx c.total 1.21875 && approx c.parts.distance (-0.28125)
                         && approx p.total (-0.03125) && c.parts.venue == 1.5 && p.parts.venue == 0
                         && c.parts.hours == none
       | _ => false

-- An enclosing institution outranks a near point venue despite a lower total.
#guard names (rankVenues [⟨"Clinic", "amenity", "clinic", 40, none, true⟩,
                          LM "Kiosk" "shop" "kiosk" 3] none) == ["Clinic", "Kiosk"]
-- Near-field dominance: 8 m beats 28 m.
#guard names (rankVenues [LM "Cafe" "amenity" "cafe" 28, LM "Clinic" "amenity" "clinic" 8] none)
       == ["Clinic", "Cafe"]
-- Two near-field venues: the nearer wins.
#guard names (rankVenues [LM "Far" "amenity" "cafe" 11, LM "Near" "shop" "bakery" 4] none)
       == ["Near", "Far"]
-- A three-way tie on total and distance falls through to name collation.
#guard names (rankVenues [LM "Zebra" "amenity" "cafe" 20, LM "apple" "amenity" "cafe" 20,
                          LM "Beta" "amenity" "cafe" 20] none) == ["apple", "Beta", "Zebra"]

/-! ### `rankVenues`: opening hours

A Tuesday-evening meal-length stay; each candidate's open fraction resolved. -/

private def stayEve : StayShape := ⟨1778688000, 1778692440, 19⟩
private def LMH (name type subtype : String) (d : Float) (frac : Option Float) : Landmark :=
  ⟨name, type, subtype, d, frac, false⟩

#guard names (rankVenues [LMH "OpenResto" "amenity" "restaurant" 32 (some 1),
                          LMH "ClosedPharm" "amenity" "pharmacy" 18 (some 0)] (some stayEve))
       == ["OpenResto", "ClosedPharm"]
#guard match rankVenues [LMH "OpenResto" "amenity" "restaurant" 32 (some 1),
                         LMH "ClosedPharm" "amenity" "pharmacy" 18 (some 0)] (some stayEve) with
       | o :: c :: [] => approx o.total 1.8800000000000001 && approxO o.parts.hours (some 0.7)
                         && approx c.total (-1.1012500000000001) && approxO c.parts.hours (some (-2.5))
       | _ => false
-- A venue OSM says is closed forfeits near-field dominance at 8 m.
#guard names (rankVenues [LMH "ClosedPharm" "amenity" "pharmacy" 8 (some 0),
                          LMH "OpenResto" "amenity" "restaurant" 32 (some 1)] (some stayEve))
       == ["OpenResto", "ClosedPharm"]
#guard match rankVenues [LMH "ClosedPharm" "amenity" "pharmacy" 8 (some 0),
                         LMH "OpenResto" "amenity" "restaurant" 32 (some 1)] (some stayEve) with
       | _ :: c :: [] => c.nearField == false && approx c.total (-1.02)
       | _ => false
-- An unparseable tag is no evidence (the shell passes `none`), not "closed".
#guard match rankVenues [LMH "Odd" "amenity" "cafe" 25 none] (some stayEve) with
       | [c] => c.parts.hours == none && approx c.total 1.3046875 && c.nearField == false
       | _ => false
-- Partial overlap interpolates between the closed and open weights.
#guard match rankVenues [LMH "Half" "amenity" "bar" 25 (some 0.5)] (some stayEve) with
       | [c] => approx c.total 0.40468750000000009 && approxO c.parts.hours (some (-0.9))
       | _ => false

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

/-! ### `isLabelWorthyVenue` -/

#guard isLabelWorthyVenue "amenity" 10
#guard isLabelWorthyVenue "tourism" 10
#guard isLabelWorthyVenue "shop" 10
-- A park names an area.
#guard !isLabelWorthyVenue "leisure" 10
#guard !isLabelWorthyVenue "place" 1
#guard !isLabelWorthyVenue "highway" 1
-- Inclusive at 50 m, and the metre past it fails.
#guard isLabelWorthyVenue "amenity" 50
#guard !isLabelWorthyVenue "amenity" 51
-- The café 80 m off from the module note.
#guard !isLabelWorthyVenue "amenity" 80

end Verified.Geo.VenuePrior
