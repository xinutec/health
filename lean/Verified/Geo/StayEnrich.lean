import Verified.Geo.PlacePrior
import Verified.Geo.BiometricCoherence
import Verified.Geo.TransitPlace
import Verified.Geo.BestPlace
/-!
# Naming a stay

The enrichment loop's stationary branch ({@link Verified.Geo.Enrich} is the
moving one). The cascade, in order:

1. Just off a train: the station
   ({@link Verified.Geo.TransitPlace.stationAtTrainAlight}), whatever else is
   co-located; the city still comes from the resolver.
2. Otherwise score the mined `focus_places`
   ({@link Verified.Geo.PlacePrior.pickBestPlace}), modulated by the stay's
   hour profile and biometric coherence.
3. Home or Work (intent labels) wins outright, where he was within
   {@link HOME_WORK_REACH_SIGMA}σ of it; "Stay" is a clustering bucket and falls
   through.
4. Any other winner is named by the resolver ({@link Verified.Geo.BestPlace.resolve})
   where he was, or at the stored centroid for a stay at a residence.
5. No winner: the resolver where he was.

The resolver is told whether he `slept` there: a night, a stay at a residence, or
one where he slept that very night.

The learned place does not pull the position: a place holds every earlier visit
nearby, so a blend with it put a stay further from the confirmed venue, and
moved its name whenever the places were mined again. A stay at a residence keeps
the stored centroid: a night's indoor fixes scatter, and a flat between two streets
is in one of them, its evening as its night. A visit further off is named like any
other.

No new shell: the tz lookup is the fold's `tzAt`, and `localSolarHour` is
longitude arithmetic on the epoch. The solar arithmetic is UNPROVEN, pinned by
the `#guard`s.
-/

namespace Verified.Geo.StayEnrich

open Verified.Geo.SegmentMerge (Seg ResolvedPlace HERE_M)
open Verified.Geo.TubeHop (NearbyStation)

/-! ## Local solar time -/

/-- `%` on doubles as the truncated remainder, not Lean's `%` and not a
floored modulo. Exact for every value here — `|a/b| < 3`, so the quotient's
truncation and the subtraction are both exact. -/
private def jsMod (a b : Float) : Float :=
  let q := a / b
  a - (if q < 0 then Float.ceil q else Float.floor q) * b

/-- Hour of the local solar day at a longitude: `lon / 15` hours from UTC, no
zone. The double `%` stays: collapsing it would round differently. -/
def localSolarHour (ts : Int) (lon : Float) : Nat :=
  -- `new Date(ts*1000).getUTCHours()*60 + getUTCMinutes()` — whole minutes of
  -- the UTC day, so seconds are dropped before the offset is applied.
  let secOfDay := ((ts % 86400) + 86400) % 86400
  let utcMinutes := Float.ofInt (secOfDay / 60)
  -- `local` is a Lean keyword, so `solarMinutes`.
  let solarMinutes := utcMinutes + (lon / 15) * 60
  let wrapped := jsMod (jsMod solarMinutes 1440 + 1440) 1440
  (Float.floor (wrapped / 60)).toUInt64.toNat

def HOUR_BUCKETS : Nat := 24
private def HOUR_PROFILE_STEP_SEC : Int := 30 * 60

/-- The stay's own hour-of-day dwell profile: 24 fractions summing to 1, or 24
zeros when the range admits no sample. Sampled every half hour inclusive of both
ends, so a zero-length stay still contributes one sample. -/
def hourProfileForRange (startTs endTs : Int) (lon : Float) : List Float := Id.run do
  let mut buckets : Array Float := Array.replicate HOUR_BUCKETS 0
  let mut t := startTs
  while t ≤ endTs do
    let h := localSolarHour t lon
    buckets := buckets.modify h (· + 1)
    t := t + HOUR_PROFILE_STEP_SEC
  let total := buckets.foldl (· + ·) 0
  return (if total == 0 then buckets else buckets.map (· / total)).toList

/-- At least an hour of local 00:00-06:00 inside the stay. Half-hour samples
each count half an hour, so this is "two or more overnight samples". -/
def hasOvernightPresence (startTs endTs : Int) (lon : Float) : Bool := Id.run do
  let mut overnight : Float := 0
  let mut t := startTs
  while t ≤ endTs do
    if localSolarHour t lon < 6 then overnight := overnight + 0.5
    t := t + HOUR_PROFILE_STEP_SEC
  return overnight ≥ 1

/-! ## Inputs -/

/-- Sleep hours at or above which a mined cluster is a residence, and its
address beats a co-located venue label. -/
def RESIDENCE_SLEEP_THRESHOLD_H : Float := 5

/-- In σ of the place ({@link Verified.Geo.PlacePrior.effectiveSigmaM}), how near
Home or Work a stay is there. Of 437 stays named so all lay within 94 m (σ is
about 100 m) but two at 197 and 199: a halt in the station next to Work
(`fits/instruments/venue/intentfar.py`). A night is there however few its fixes. -/
def HOME_WORK_REACH_SIGMA : Float := 1.2

/-- A mined `focus_places` row as this branch reads it: the scorer's fields plus
the two the cascade branches on, one record since both are read together. -/
structure NamedPlace where
  cand : Verified.Geo.PlacePrior.PlaceCandidate
  displayName : Option String := none
  sleepHours : Float := 0
  deriving Inhabited

/-- What this branch asks the world. `place` is the resolver with its reads
bound: choosing the coordinate is this module's decision, answering is not. -/
structure Reads where
  /-- `osm.nearbyStations(lat, lon, radiusM)`. -/
  stations : Float → Float → Float → Array NearbyStation
  /-- The resolver (`BestPlace.resolve`). `withStay` is
  false for the alight and Home/Work arms, which ask a different question and so
  must not share a key with the others. -/
  place : (lat : Float) → (lon : Float) → (slept : Bool) → (withStay : Bool) →
    Option ResolvedPlace

/-- The biometric side-channels, in the shapes the coherence gate declares. -/
structure Biom where
  hr : List Verified.Geo.BiometricCoherence.HrPoint := []
  steps : List Verified.Geo.BiometricCoherence.StepPoint := []
  /-- His recorded sleeps, `(start, end)`. -/
  sleeps : List (Int × Int) := []
  /-- Where he was in the nights among them that this day holds. -/
  beds : List (Float × Float) := []
  deriving Inhabited

/-! ## The branch -/

/-- Attach `place` and `city` to a stay. Returns the segment unchanged when the
resolver has no answer: a refusal to name rather than a name of nothing. -/
def enrichStay (reads : Reads) (biom : Biom) (places : List NamedPlace)
    (prev : Option Seg) (seg : Seg) (cLat cLon : Float) : Seg :=
  let withCity (s : Seg) (p : Option ResolvedPlace) : Seg :=
    match p.bind (·.city) with
    | some c => { s with city := some c }
    | none => s
  -- 1. Transit continuity, ahead of every other rule.
  match Verified.Geo.TransitPlace.stationAtTrainAlight prev cLat cLon reads.stations with
  | some station =>
    withCity { seg with place := some station, placeSource := some ⟨station, "station", some (cLat, cLon)⟩ }
      (reads.place cLat cLon false false)
  | none =>
    -- Its own hours reach into the night, or the night's sleep began here: nobody
    -- relocates asleep, but a watch still calls the first café of the morning sleep.
    let isSleepWindow := hasOvernightPresence seg.startTs seg.endTs cLon
      || biom.sleeps.any fun (a, b) =>
        seg.startTs ≤ a && a < seg.endTs && hasOvernightPresence a b cLon
    let stayHourProfile := hourProfileForRange seg.startTs seg.endTs cLon
    let bs := Verified.Geo.BiometricCoherence.biometricCoherence
      seg.startTs seg.endTs biom.hr biom.steps
    -- 2. The posterior over mined places. `pickBestPlace` refuses an empty list
    -- itself, so no emptiness guard is needed here.
    let winner := (Verified.Geo.PlacePrior.pickBestPlace (places.map (·.cand))
      cLat cLon stayHourProfile (some bs)).bind fun (c, _) =>
        places.find? fun p => p.cand.id == c.id
    let awayBy := fun (p : NamedPlace) =>
      Verified.Hsmm.FloatScore.haversineMeters cLat cLon p.cand.centroidLat p.cand.centroidLon
    let intent := fun (p : NamedPlace) => p.displayName == some "Home" || p.displayName == some "Work"
    let winner := winner.filter fun p => !intent p || isSleepWindow
      || awayBy p < HOME_WORK_REACH_SIGMA * Verified.Geo.PlacePrior.effectiveSigmaM p.cand
    -- Where he slept this very night he is at his bed by day too: the places are
    -- mined of the last half year, and a flat he left before that is none of them.
    let bed := biom.beds.find? fun (la, lo) => Verified.Hsmm.FloatScore.haversineMeters cLat cLon la lo ≤ HERE_M
    match winner with
    | some wp =>
      let placeLat := wp.cand.centroidLat
      let placeLon := wp.cand.centroidLon
      -- 3. Home and Work.
      if intent wp then
        withCity
          { seg with place := wp.displayName, focusPlaceId := some wp.cand.id
                     placeSource := wp.displayName.map fun n => ⟨n, n.toLower, some (placeLat, placeLon)⟩ }
          (reads.place placeLat placeLon true false)
      else
        -- 4. Named by the resolver. The election reaches past the place, so he is at
        -- the residence only within `HERE_M`.
        let atBed := wp.sleepHours ≥ RESIDENCE_SLEEP_THRESHOLD_H && (isSleepWindow || awayBy wp ≤ HERE_M)
        let (askLat, askLon) := if atBed then (placeLat, placeLon) else bed.getD (cLat, cLon)
        match reads.place askLat askLon (isSleepWindow || atBed || bed.isSome) true with
        | none => seg
        | some p =>
          withCity
            { seg with place := some p.label, focusPlaceId := some wp.cand.id
                       placeSource := some ⟨p.label, p.source, some (askLat, askLon)⟩
                       placeKind := some (p.category, p.type_), placeShare := p.share }
            (some p)
    | none =>
      -- 5b. Somewhere new.
      let (askLat, askLon) := bed.getD (cLat, cLon)
      match reads.place askLat askLon (isSleepWindow || bed.isSome) true with
      | none => seg
      | some p => withCity { seg with place := some p.label, placeSource := some ⟨p.label, p.source, some (askLat, askLon)⟩
                                      placeKind := some (p.category, p.type_), placeShare := p.share } (some p)

/-! ## Guards

The scorer, coherence gate, station picker and resolver are pinned in their
modules; here, the solar arithmetic and which arm fires at which coordinate. -/

section Guards

open Verified.Geo.PlacePrior (PlaceCandidate)

/-! ### Local solar time -/

-- Greenwich: solar hour is the UTC hour.
#guard localSolarHour 0 0 == 0
#guard localSolarHour 3600 0 == 1
#guard localSolarHour 86340 0 == 23
-- Seconds are dropped before the offset, not after: 59 s into the hour is
-- still the hour.
#guard localSolarHour 59 0 == 0
-- 15° east is one hour ahead, 15° west one hour behind — and the west case
-- wraps backwards across midnight, which is what the double `%` is for.
#guard localSolarHour 0 15.0 == 1
#guard localSolarHour 0 (-15.0) == 23
#guard localSolarHour 3600 (-30.0) == 23
-- London's longitude is a fraction of an hour and floors away.
#guard localSolarHour 0 (-0.1) == 23
#guard localSolarHour 3600 (-0.1) == 0

/-! ### The hour profile -/

-- A stay wholly inside one hour is that hour, at weight 1.
private def ONE_HOUR : List Float := hourProfileForRange 0 1500 0
#guard ONE_HOUR.length == 24
#guard ONE_HOUR[0]! == 1.0
#guard ONE_HOUR[1]! == 0.0
-- Inclusive of both ends, and stepped by half hours: 0..3600 is three samples
-- (0, 1800, 3600), two of them in hour 0. An exclusive end would give two, and
-- an hourly step would give two — so this one case separates both.
private def ONE_HOUR_SPAN : List Float := hourProfileForRange 0 3600 0
#guard ONE_HOUR_SPAN[0]! == 2.0 / 3.0
#guard ONE_HOUR_SPAN[1]! == 1.0 / 3.0
-- A zero-length stay still samples once, so the profile is never all-zero for
-- a real segment.
#guard (hourProfileForRange 0 0 0)[0]! == 1.0

/-! ### Overnight presence -/

-- One sample is half an hour and does not reach the bar; two do.
#guard hasOvernightPresence 0 0 0 == false
#guard hasOvernightPresence 0 1800 0 == true
-- 06:00 is outside the window (`h < 6`), so the 06:00 bucket is morning, not
-- night. A stay from 05:30 to 06:30 has one overnight sample.
#guard hasOvernightPresence (5 * 3600 + 1800) (6 * 3600 + 1800) 0 == false
#guard hasOvernightPresence (5 * 3600) (6 * 3600) 0 == true
-- Daytime never qualifies however long it runs.
#guard hasOvernightPresence (12 * 3600) (18 * 3600) 0 == false

/-! ### The cascade -/

private def LAT : Float := 51.52
private def LON : Float := -0.13

private def stay : Seg :=
  { startTs := 12 * 3600, endTs := 12 * 3600 + 3600, mode := "stationary", pointCount := 20 }

private def train : Seg := { stay with mode := "train" }

private def cand (id : Int) (lat lon : Float) (days : Float) : PlaceCandidate :=
  { id, centroidLat := lat, centroidLon := lon, radiusM := 50, uniqueDays := days,
    hourProfile := none }

private def home : NamedPlace :=
  { cand := cand 1 LAT LON 40, displayName := some "Home", sleepHours := 40 }

private def cafe : NamedPlace :=
  { cand := cand 2 LAT LON 40, displayName := some "Stay", sleepHours := 0 }

private def resid : NamedPlace :=
  { cand := cand 3 LAT LON 40, displayName := some "Stay", sleepHours := 40 }

/-- The same cafe seen on one day: the day count does not change the question. -/
private def cafe1day : NamedPlace := { cafe with cand := cand 5 LAT LON 1 }

/-- A resolver that reports which coordinate and which flags it was asked
about, so a guard can pin the question rather than only the answer. -/
private def spy : Reads :=
  { stations := fun _ _ _ => #[]
    place := fun lat lon slept withStay =>
      some { label := s!"{fx lat 3}|{fx lon 3}|{slept}|{withStay}", city := some "London" } }
  where fx (x : Float) (n : Nat) : String := (Verified.JsNum.toFixed x n).getD "?"

private def STATION : NearbyStation :=
  { name := "Finchley Road", lat := some LAT, lon := some LON, distanceM := 10 }

private def withStation : Reads :=
  { spy with stations := fun _ _ _ => #[STATION] }

private def run (reads : Reads) (places : List NamedPlace) (prev : Option Seg := none) : Seg :=
  enrichStay reads {} places prev stay LAT LON

-- 1. The alight arm wins over a focus place that would otherwise have taken it,
-- and asks the resolver with no stay.
#guard (run withStation [home] (some train)).place == some "Finchley Road"
#guard (run withStation [home] (some train)).city == some "London"
#guard (run withStation [home] (some train)).focusPlaceId == none
-- It fires on the preceding mode only: the same stay after a walk is named the
-- ordinary way.
#guard (run withStation [home] (some { stay with mode := "walking" })).place == some "Home"
#guard (run withStation [home] none).place == some "Home"

-- 3. Home wins outright, keeps the focus id, and asks at the place's centroid
-- as a place slept at.
#guard (run spy [home]).place == some "Home"
#guard (run spy [home]).focusPlaceId == some 1

-- 3, far: a stay 200 m from Home is not there, and is named where it was…
private def farHome : NamedPlace := { home with cand := cand 1 (LAT + 200 / 111195) LON 40 }
#guard (run spy [farHome]).place == some "51.520|-0.130|false|true"
#guard (run spy [farHome]).focusPlaceId == none
-- …while a night with its few fixes that far off is at Home.
#guard (enrichStay spy {} [farHome] none { stay with startTs := 0, endTs := 6 * 3600 } LAT LON).place == some "Home"
-- A learned place he does not sleep at is asked as any stay, seen on one day or
-- on many; one he sleeps at as such.
#guard (run spy [cafe]).place == some "51.520|-0.130|false|true"
#guard (run spy [cafe]).focusPlaceId == some 2
#guard (run spy [cafe1day]).place == some "51.520|-0.130|false|true"
#guard (run spy [cafe1day]).focusPlaceId == some 5
#guard (run spy [resid]).place == some "51.520|-0.130|true|true"
#guard (run spy [resid]).focusPlaceId == some 3
-- 4 asks where he was: a cafe 0.002° north of the stay does not pull it…
private def cafeNorth : NamedPlace := { cafe with cand := cand 7 (LAT + 0.002) LON 40 }
#guard (run spy [cafeNorth]).place == some "51.520|-0.130|false|true"
-- …and a residence by day is asked about at the place, as one slept at, only where
-- he was at it, not at the café 222 m off…
private def residNorth : NamedPlace := { resid with cand := cand 8 (LAT + 0.002) LON 40 }
#guard (run spy [residNorth]).place == some "51.520|-0.130|false|true"
#guard (run spy [{ resid with cand := cand 8 LAT (LON + 0.0006) 40 }]).place == some "51.520|-0.129|true|true"
-- …while a night at it is asked about at the place, however tight the fixes.
#guard (enrichStay spy {} [residNorth] none { stay with startTs := 0, endTs := 6 * 3600 } LAT LON).place
  == some "51.522|-0.130|true|true"

-- 5b. No mined place at all: where he was, and nothing known of this midday
-- stay.
#guard (run spy []).place == some "51.520|-0.130|false|true"
#guard (run spy []).focusPlaceId == none
-- The same stay with the night's sleep begun in it was slept, with a nap in it or
-- the night's last minutes not…
#guard (enrichStay spy { sleeps := [(12 * 3600 + 1800, 31 * 3600)] } [] none stay LAT LON).place
  == some "51.520|-0.130|true|true"
#guard (enrichStay spy { sleeps := [(12 * 3600 + 1800, 14 * 3600)] } [] none stay LAT LON).place
  == some "51.520|-0.130|false|true"
#guard (enrichStay spy { sleeps := [(0, 12 * 3600 + 600)] } [] none stay LAT LON).place
  == some "51.520|-0.130|false|true"
-- …and so was one overnight.
#guard (enrichStay spy {} [] none { stay with startTs := 0, endTs := 3600 } LAT LON).place
  == some "51.520|-0.130|true|true"

-- An afternoon 41 m from where he slept that night is at that bed; one 222 m off is not.
#guard (enrichStay spy { beds := [(LAT, LON + 0.0006)] } [] none stay LAT LON).place == some "51.520|-0.129|true|true"
#guard (enrichStay spy { beds := [(LAT + 0.002, LON)] } [] none stay LAT LON).place == some "51.520|-0.130|false|true"
#guard (enrichStay spy { beds := [(LAT, LON + 0.0006)] } [cafe] none stay LAT LON).place == some "51.520|-0.129|true|true"

-- A resolver with no answer leaves the segment unnamed rather than naming it
-- something empty.
private def silent : Reads := { spy with place := fun _ _ _ _ => none }
#guard (run silent []).place == none
#guard (run silent []).city == none

end Guards

end Verified.Geo.StayEnrich
