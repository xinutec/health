import Verified.Hsmm.FloatScore
import Verified.Geo.Velocity
import Verified.Geo.PlaceMap
import Verified.FloatConst
/-!
# The places he goes to

His stops as the app read them, with their fixes, into places: a visit is a stop and the middle of
its fixes, or as long about one spot in what was read as a walk, since he goes about in a shop
(`visitsOf`); visits at one spot are found by likelihood (`Verified.Geo.PlaceMap`); and spots near
each other that go by one name, or last as long as Work does, are one place (`joinSpots`), for an
office has more than one desk and a hospital more than one wing.

A day is read with the places his visits teach of the half year either side of it
(`placesAround`), so that an old day keeps the places of its time; and without its own, which
would vouch for themselves: an afternoon misread as one stay was learned as one place, and read
so ever after.

`detectStays` finds stays in the raw fixes alone; his habits are learned from those.

Time of day is solar, from longitude, so this needs no zone. Exact except haversine and the logs
(≤1 ULP). UNPROVEN but for `PlaceMap.drawn_perm`; pinned by the `#guard`s.
-/

namespace Verified.Geo.FocusPlaces

open Verified.Hsmm.FloatScore (haversineMeters)
open Verified.Geo.Velocity (localSolarHour)

/-! ## Calibration -/

def STAY_RADIUS_M : Float := 100
/-- How long a stop must last to be a visit: short enough for a café. Not a bar on whether
the track has a stay. -/
def FOCUS_VISIT_MIN_S : Int := 10 * 60
def ACCURACY_FILTER_M : Float := 200
/-- How far apart two spots of one name may be and still be one place: a hospital's wings, not
two branches of a chain. -/
def SITE_M : Float := 150
/-- How far from a day his visits still tell of it: half a year, as with his habits. -/
def VISITS_REACH_S : Int := 180 * 86400

structure RawPoint where
  ts : Int
  lat : Float
  lon : Float
  accuracy : Option Float := none
  deriving Inhabited, BEq

structure Stay where
  startTs : Int
  endTs : Int
  centroidLat : Float
  centroidLon : Float
  pointCount : Nat
  durationSec : Int
  deriving Inhabited, BEq

structure Cluster where
  id : Int
  centroidLat : Float
  centroidLon : Float
  stays : List Stay
  totalDwellSec : Int
  deriving Inhabited, BEq

/-- The generic display name for a sometime-sleep cluster we could not tie to
    a named place. Unlike Home/Work it names no specific place, so a mined
    venue name should outrank it in any human label. -/
def STAY_DISPLAY_NAME : String := "Stay"

/-! ## Solar time

`localSolarHour` is `Verified.Geo.Velocity`'s; the day is this module's.
-/

/-- Day-of-week in the cluster's local solar time. 0 = Monday, 6 = Sunday. -/
def localSolarDayOfWeek (ts : Int) (lon : Float) : Nat :=
  let offsetSec := Float.floor ((lon / 15) * 3600 + 0.5)
  let localTs := ts + offsetSec.toInt64.toInt
  -- Unix day 0 is a Thursday, which `getUTCDay` numbers 4 (Sun = 0).
  let utcDay := ((Int.fdiv localTs 86400) + 4).emod 7
  ((utcDay + 6).emod 7).toNat

/-- The local-solar day a timestamp falls in, as a day number: dates and day
    indices are in bijection, so distinct counts agree, and no civil-date
    conversion is needed. -/
def localDayIndex (ts : Int) (lon : Float) : Int :=
  let offsetSec := Float.floor ((lon / 15) * 3600 + 0.5)
  Int.fdiv (ts + offsetSec.toInt64.toInt) 86400

private def hourIdx (ts : Int) (lon : Float) : Nat := (localSolarHour ts lon).toUInt64.toNat

/-! ## Stay detection -/

/-- A fix good enough to say where he was. -/
def usable (p : RawPoint) : Bool :=
  match p.accuracy with | none => true | some a => decide (a ≤ ACCURACY_FILTER_M)

/-- Upper median: sorted ascending, indexed at `⌊n/2⌋`. -/
private def median (xs : List Float) : Float :=
  let sorted := xs.mergeSort (fun a b => decide (a ≤ b))
  sorted.getD (xs.length / 2) 0

private def medianCentroid (ps : List RawPoint) : Float × Float :=
  (median (ps.map (·.lat)), median (ps.map (·.lon)))

private def maxDistFromCentroid (ps : List RawPoint) (lat lon : Float) : Float :=
  ps.foldl (fun m p => max m (haversineMeters lat lon p.lat p.lon)) 0

/-- A number put in its place in an ascending list of them. -/
private def putIn (xs : FloatArray) (x : Float) : FloatArray := Id.run do
  let mut xs := xs.push x
  let mut k := xs.size - 1
  while k > 0 && xs.get! (k - 1) > x do
    xs := xs.set! k (xs.get! (k - 1))
    k := k - 1
  return xs.set! k x

/-- Nearer the edge than this (m) a window is measured anew rather than bounded. -/
private def EDGE_M : Float := 0.001

/--
Greedily extend a window while every point stays within `STAY_RADIUS_M` of its
median centroid. A window of two or more points spanning `FOCUS_VISIT_MIN_S`
becomes a stay and the scan resumes after it; otherwise the scan advances one.

A window's points are measured against its middle only when it could matter: none lies
farther from the new middle than from the last one measured from and the way between.
-/
def detectStays (points : List RawPoint) : List Stay := Id.run do
  let pts := points.toArray
  let n := pts.size
  let mut stays : Array Stay := #[]
  let mut i := 0
  while h : i < n do
    let first := pts[i]
    let mut lats := FloatArray.empty.push first.lat
    let mut lons := FloatArray.empty.push first.lon
    let mut from_ := (first.lat, first.lon)
    let mut farthest : Float := 0
    let mut last := first
    let mut j := i + 1
    while h : j < n do
      let p := pts[j]
      lats := putIn lats p.lat
      lons := putIn lons p.lon
      let middle := (lats.get! (lats.size / 2), lons.get! (lons.size / 2))
      farthest := max farthest (haversineMeters from_.1 from_.2 p.lat p.lon)
      if decide (farthest + haversineMeters from_.1 from_.2 middle.1 middle.2 > STAY_RADIUS_M - EDGE_M) then
        from_ := middle
        farthest := maxDistFromCentroid (pts.extract i (j + 1)).toList middle.1 middle.2
        if decide (farthest > STAY_RADIUS_M) then break
      last := p
      j := j + 1
    let duration := last.ts - first.ts
    if j ≥ i + 2 && decide (duration ≥ FOCUS_VISIT_MIN_S) then
      let (cLat, cLon) := medianCentroid (pts.extract i j).toList
      stays := stays.push ⟨first.ts, last.ts, cLat, cLon, j - i, duration⟩
      i := j
    else i := i + 1
  return stays.toList

/-- The stays in the raw fixes, which his habits are learned from. -/
def habitStays (points : List RawPoint) : List Stay := detectStays (points.filter usable)

/-! ## Visits and places -/

/-- How many points, in order of time, lie before `ts`. -/
private def before (points : Array RawPoint) (ts : Int) : Nat := Id.run do
  let mut lo := 0
  let mut hi := points.size
  for _ in [0:points.size] do
    if lo ≥ hi then break
    let mid := (lo + hi) / 2
    if decide ((points.getD mid default).ts < ts) then lo := mid + 1 else hi := mid
  return lo

/-- The fixes of `[fromTs, toTs]`, of points in order of time. -/
private def within (points : Array RawPoint) (fromTs toTs : Int) : List RawPoint :=
  (points.extract (before points fromTs) (before points (toTs + 1))).toList

/-- The visits his stops were, `(start, end)` in order of time: a stop that goes on over midnight is
    one. None of a stop shorter than `FOCUS_VISIT_MIN_S` or with fewer than two fixes. -/
def stopVisits (points : Array RawPoint) (stops : List (Int × Int)) : List Stay :=
  let whole := (stops.foldl (fun (acc : List (Int × Int)) s => match acc with
    | (a, b) :: rest => if b == s.1 then (a, s.2) :: rest else s :: acc
    | [] => [s]) []).reverse
  whole.filterMap fun (a, b) =>
    if decide (b - a < FOCUS_VISIT_MIN_S) then none else
    match (within points a b).filter usable with
    | ps@(_ :: _ :: _) =>
      let (lat, lon) := medianCentroid ps
      some ⟨a, b, lat, lon, ps.length, b - a⟩
    | _ => none

/-- His visits over some days, of the stops and the walks the app read there: also the stays within a
    walk (`detectStays`). Without those the shop he walks about in most is no place at all. -/
def visitsOf (points : Array RawPoint) (stops walks : List (Int × Int)) : List Stay :=
  (stopVisits points stops ++ walks.flatMap fun (a, b) => detectStays ((within points a b).filter usable)).mergeSort
    fun v w => decide (v.startTs ≤ w.startTs)

/-- Some visits as one place, its middle that of theirs. -/
def clusterOf (id : Int) (stays : List Stay) : Cluster :=
  let n := Verified.FloatConst.natToFloat stays.length
  { id, stays
    centroidLat := stays.foldl (fun a s => a + s.centroidLat) 0 / n
    centroidLon := stays.foldl (fun a s => a + s.centroidLon) 0 / n
    totalDwellSec := stays.foldl (fun a s => a + s.durationSec) 0 }

/-- His visits by the spot they were at, the most visited spot first. -/
def spotsOf (visits : List Stay) : List Cluster :=
  let groups := (Verified.Geo.PlaceMap.places (fun s => (s.centroidLat, s.centroidLon)) visits).mergeSort
    fun a b => decide (b.length ≤ a.length)
  groups.zipIdx.map fun (g, i) => clusterOf (Int.ofNat i + 1) g

def apartM (a b : Cluster) : Float :=
  haversineMeters a.centroidLat a.centroidLon b.centroidLat b.centroidLon

/-- The places a day `[fromUnix, toUnix)` is read with: where his visits were of the half year
    either side, its own left out. Each visit comes with its place's id. A lone day, without
    another in its half year, is read with them all. -/
def placesAround (visits : List (Int × Stay)) (fromUnix toUnix : Int) : List Cluster :=
  let others := visits.filter fun (_, s) => decide (s.endTs ≤ fromUnix) || decide (toUnix ≤ s.startTs)
  let near := others.filter fun (_, s) =>
    decide (fromUnix - VISITS_REACH_S ≤ s.endTs) && decide (s.startTs < toUnix + VISITS_REACH_S)
  let known := if near.isEmpty then others else near
  (known.map (·.1)).eraseDups.map fun id => clusterOf id ((known.filter (·.1 == id)).map (·.2))

/-! ## Hour profiles -/

def HOUR_BUCKETS : Nat := 24
private def HOUR_PROFILE_STEP_SEC : Int := 30 * 60

/-- Normalised 24-bucket dwell histogram over some time ranges, keyed by local
    solar hour and sampled every 30 min. Sums to 1 (all-zero only for
    genuinely empty input). -/
def hourHistogram (ranges : List (Int × Int)) (lon : Float) : List Float := Id.run do
  let mut buckets : Array Float := Array.replicate HOUR_BUCKETS 0
  for (startTs, endTs) in ranges do
    let mut t := startTs
    while t ≤ endTs do
      let h := hourIdx t lon
      buckets := buckets.set! h ((buckets[h]?.getD 0) + 1)
      t := t + HOUR_PROFILE_STEP_SEC
  let total := buckets.foldl (fun s b => s + b) 0
  if total == 0 then return buckets.toList
  return (buckets.map (fun b => b / total)).toList

/-- Where, across the local solar clock, this place's visits spend their time. -/
def hourProfileOf (c : Cluster) : List Float :=
  hourHistogram (c.stays.map (fun s => (s.startTs, s.endTs))) c.centroidLon

/-- The runtime counterpart of `hourProfileOf`, for scoring one stay against
    each place's mined profile. -/
def hourProfileForRange (startTs endTs : Int) (lon : Float) : List Float :=
  hourHistogram [(startTs, endTs)] lon

/-- 24 permille integers, comma-joined. -/
def serializeHourProfile (profile : List Float) : String :=
  String.intercalate "," (profile.map (fun x => toString (Float.floor (x * 1000 + 0.5)).toInt64.toInt))

/-! ## Sleep signals -/

private def DEEP_NIGHT_START_HOUR : Nat := 2
private def DEEP_NIGHT_END_HOUR : Nat := 6

private def stayCoversDeepNight (s : Stay) (lon : Float) : Bool := Id.run do
  let mut t := s.startTs
  while t ≤ s.endTs do
    let h := hourIdx t lon
    if h ≥ DEEP_NIGHT_START_HOUR && h < DEEP_NIGHT_END_HOUR then return true
    t := t + 1800
  return false

/-- Total dwell, in hours, of stays that cover any of 02:00–06:00 local solar
    time — the "you sleep here sometimes" signal. Robust to varied sleep
    schedules and to long café visits, which never cross deep night. -/
def sleepHoursOf (c : Cluster) : Float :=
  Float.ofInt (c.stays.foldl (fun sec s => if stayCoversDeepNight s c.centroidLon then sec + s.durationSec else sec) 0)
  / 3600

/-- Each stay's actual overlap with the recorded sleep windows: better than the
    02:00–06:00 heuristic (it catches shifted nights and excludes a late
    evening awake). 0 with no windows, so the caller falls back. -/
def sleepHoursFromFitbit (stays : List Stay) (sleepWindows : List (Int × Int)) : Float :=
  if sleepWindows.isEmpty then 0
  else
    let totalSec := stays.foldl (fun acc s =>
      sleepWindows.foldl (fun a (ws, we) =>
        let overlapStart := max s.startTs ws
        let overlapEnd := min s.endTs we
        if overlapEnd > overlapStart then a + (overlapEnd - overlapStart) else a) acc) 0
    Float.ofInt totalSec / 3600

private def weekdayDaytimeHours (stays : List Stay) (lon : Float) : Float := Id.run do
  let mut hours : Float := 0
  for s in stays do
    let mut t := s.startTs
    while t ≤ s.endTs do
      let dow := localSolarDayOfWeek t lon
      let h := hourIdx t lon
      if dow ≤ 4 && h ≥ 9 && h < 17 then hours := hours + 0.5
      t := t + 1800
  return hours

/-- Distinct local-solar days on which this place was visited. -/
def uniqueDayCount (stays : List Stay) (lon : Float) : Nat :=
  (stays.map (fun s => localDayIndex s.startTs lon)).eraseDups.length

/-! ## Names -/

/--
At most one Home and one Work, then a "Stay" tier:

* Home: most deep-night hours, given ≥30 days span, ≥20 unique days and ≥30
  sleep-hours.
* Work: most weekday-daytime hours apart from Home, given ≥20 of them (a café
  visited 8× in two months gives ~6).
* Stay: deep-night presence without the history for Home (a friend's flat, a
  hotel).
-/
def assignDisplayNames (clusters : List Cluster) : List (Int × String) := Id.run do
  let mut names : Array (Int × String) := #[]
  let homeCandidates := (clusters.map (fun c =>
      let sorted := c.stays.mergeSort (fun a b => decide (a.startTs ≤ b.startTs))
      let span := Float.ofInt ((sorted.getLastD default).endTs - (sorted.headD default).startTs) / 86400
      (c, span, uniqueDayCount c.stays c.centroidLon, sleepHoursOf c))).filter
      (fun (_, span, days, sleep) => decide (span ≥ 30) && days ≥ 20 && decide (sleep ≥ 30))
    |>.mergeSort (fun a b => decide (b.2.2.2 ≤ a.2.2.2))
  let homeId := (homeCandidates.head?).map (fun x => x.1.id)
  match homeId with
  | some id => names := names.push (id, "Home")
  | none => pure ()
  let workCandidates := ((clusters.filter (fun c => homeId != some c.id)).map
      (fun c => (c, weekdayDaytimeHours c.stays c.centroidLon))).filter
      (fun (_, h) => decide (h ≥ 20))
    |>.mergeSort (fun a b => decide (b.2 ≤ a.2))
  match (workCandidates.head?).map (fun x => x.1.id) with
  | some id => names := names.push (id, "Work")
  | none => pure ()
  for c in clusters do
    if names.any (fun (id, _) => id == c.id) then continue
    if decide (sleepHoursOf c ≥ 5) && uniqueDayCount c.stays c.centroidLon ≥ 2 then
      names := names.push (c.id, STAY_DISPLAY_NAME)
  return names.toList

/-! ## From spots to places -/

/-- Mean and variance of the log minutes of some visits; `like` adds one visit as spread as that. -/
private def lengths (stays : List Stay) (like : Float := 0) : Float × Float :=
  let xs := stays.map fun s => Float.log (Float.ofInt (max 1 (s.durationSec / 60)))
  let n := Verified.FloatConst.natToFloat xs.length
  let mean := xs.foldl (· + ·) 0 / max 1 n
  (mean, (xs.foldl (fun a x => a + (x - mean) * (x - mean)) like) / max 1 (if like > 0 then n + 1 else n))

/-- How much likelier the lengths of some visits are at a place of such lengths than elsewhere. -/
private def lastsAsAt (at_ elsewhere : Float × Float) (stays : List Stay) : Float :=
  let one := fun (x : Float) (m, v) => 0 - 0.5 * Float.log v - (x - m) * (x - m) / (2 * v)
  stays.foldl (fun a s =>
    let x := Float.log (Float.ofInt (max 1 (s.durationSec / 60)))
    a + one x at_ - one x elsewhere) 0

/-- What his places are to him on a day read with `places`: as they were around it, and Home and
    Work as they are `now` where its half year has none, as on a lone day years back. -/
def namesAround (places : List Cluster) (now : List (Int × String)) : List (Int × String) :=
  let names := assignDisplayNames places
  names ++ now.filter fun (id, n) => n != STAY_DISPLAY_NAME && places.any (·.id == id)
    && names.all fun (i, m) => i != id && m != n

/-- What was Home and what Work at any time: he moves, and his visits of years ago stand. Asked
    of every quarter with the half year either side of it. -/
def homesAndWorks (spots : List Cluster) : List (Int × String) :=
  let visits := spots.flatMap fun c => c.stays.map ((c.id, ·))
  let first := visits.foldl (fun a v => min a v.2.startTs) ((visits.head?.map (·.2.startTs)).getD 0)
  let last := visits.foldl (fun a v => max a v.2.endTs) first
  let quarter := VISITS_REACH_S / 2
  ((List.range ((last - first) / quarter + 1).toNat).flatMap fun k =>
    let t := first + Int.ofNat k * quarter
    (assignDisplayNames (placesAround visits t t)).filter (·.2 != STAY_DISPLAY_NAME)).eraseDups

/-- The homes and works among the spots, each with the spots within `SITE_M` where his visits last
    as they do there: the other desks of the office, and not the café next door. -/
def intentSpots (spots : List Cluster) : List (Int × String) :=
  let mains := homesAndWorks spots
  let mainOf := fun (id : Int) => spots.find? (·.id == id)
  let far := spots.filter fun s => mains.all fun (id, _) => (mainOf id).all fun m => decide (apartM m s > SITE_M)
  let elsewhere := lengths (far.flatMap (·.stays))
  mains ++ (spots.filter fun s => mains.all (·.1 != s.id)).filterMap fun s =>
    mains.findSome? fun (id, name) => (mainOf id).bind fun m =>
      if elsewhere.2 > 0 && decide (apartM m s ≤ SITE_M)
        && lastsAsAt (lengths m.stays elsewhere.2) elsewhere s.stays > 0 then some (s.id, name) else none

/-- The places the spots make up, `names` holding what each goes by: a spot joins the first before
    it within `SITE_M` of the same name. The most visited come first, so a place's middle one. -/
def joinSpots (names : List (Int × String)) (spots : List Cluster) : List (List Cluster) :=
  let nameOf := fun (s : Cluster) => (names.find? (·.1 == s.id)).map (·.2)
  spots.foldl (fun (out : List (List Cluster)) s =>
    let mine := fun (p : List Cluster) => match p with
      | lead :: _ => (nameOf s).isSome && nameOf lead == nameOf s && decide (apartM lead s ≤ SITE_M)
      | [] => false
    if out.any mine then
      (out.foldl (fun (acc : List (List Cluster) × Bool) p =>
        if !acc.2 && mine p then (acc.1 ++ [p ++ [s]], true) else (acc.1 ++ [p], acc.2)) ([], false)).1
    else out ++ [[s]]) []

/-! ## Guards -/

open Verified.FloatConst (approx)

/-- Midnight UTC on a Monday. -/
private def DAY0 : Int := 1778457600
private def HOME_LAT : Float := 51.5205
private def HOME_LON : Float := -0.1275

/-! ### Solar time -/

#guard localSolarHour DAY0 0 == 0
#guard localSolarHour (DAY0 + 9 * 3600) 0 == 9
#guard localSolarHour (DAY0 + 9 * 3600) (-0.1275) == 8
#guard localSolarHour (DAY0 + 9 * 3600) (-122) == 0
#guard localSolarHour (DAY0 + 9 * 3600) 139 == 18
#guard localSolarDayOfWeek (DAY0 + 12 * 3600) HOME_LON == 0
#guard (List.range 8).map (fun d => localSolarDayOfWeek (DAY0 + Int.ofNat d * 86400 + 12 * 3600) HOME_LON)
       == [0, 1, 2, 3, 4, 5, 6, 0]
-- The lon offset can push an instant into the previous/next solar day.
#guard localSolarDayOfWeek (DAY0 + 23 * 3600 + 1800) 15 == 1

/-! ### Stay detection -/

private def stationaryPoints (lat lon : Float) (from_ to : Int) (accuracy : Option Float := some 20) :
    List RawPoint := Id.run do
  let mut out : Array RawPoint := #[]
  let mut t := from_
  while t < to do
    out := out.push ⟨t, lat, lon, accuracy⟩
    t := t + 300
  return out.toList

#guard match detectStays (stationaryPoints HOME_LAT HOME_LON (DAY0 + 3600) (DAY0 + 3600 + 5400)) with
       | [s] => s.startTs == DAY0 + 3600 && s.endTs == DAY0 + 8700 && s.pointCount == 18
                && s.durationSec == 5100 && s.centroidLat == HOME_LAT && s.centroidLon == HOME_LON
       | _ => false
-- Under FOCUS_VISIT_MIN_S, a single point, and nothing at all.
#guard (detectStays (stationaryPoints HOME_LAT HOME_LON DAY0 (DAY0 + 400))).length == 0
#guard (detectStays [⟨DAY0, HOME_LAT, HOME_LON, some 10⟩]).length == 0
#guard (detectStays []).length == 0
-- A jump beyond STAY_RADIUS_M breaks the window into two stays.
#guard match detectStays (stationaryPoints HOME_LAT HOME_LON (DAY0 + 3600) (DAY0 + 7200)
                          ++ stationaryPoints (HOME_LAT + 0.02) HOME_LON (DAY0 + 9000) (DAY0 + 12600)) with
       | [a, b] => a.startTs == DAY0 + 3600 && a.durationSec == 3300
                   && b.startTs == DAY0 + 9000 && b.durationSec == 3300
                   && approx b.centroidLat 51.540500000000002
       | _ => false

/-! ### Visits and spots -/

private def mkStay (lat lon : Float) (startTs durationSec : Int) : Stay :=
  ⟨startTs, startTs + durationSec, lat, lon, 10, durationSec⟩

private def evening : Array RawPoint :=
  (stationaryPoints HOME_LAT HOME_LON (DAY0 + 20 * 3600) (DAY0 + 30 * 3600)
    ++ stationaryPoints (HOME_LAT + 0.02) HOME_LON (DAY0 + 31 * 3600) (DAY0 + 32 * 3600)).toArray
-- A stop that goes on over midnight is one visit; one of five minutes is none, nor is one in the dark.
#guard match stopVisits evening [(DAY0 + 20 * 3600, DAY0 + 86400), (DAY0 + 86400, DAY0 + 30 * 3600),
                                 (DAY0 + 31 * 3600, DAY0 + 31 * 3600 + 300), (DAY0 + 31 * 3600 + 600, DAY0 + 32 * 3600),
                                 (DAY0 + 33 * 3600, DAY0 + 34 * 3600)] with
       | [a, b] => a.startTs == DAY0 + 20 * 3600 && a.endTs == DAY0 + 30 * 3600 && a.centroidLat == HOME_LAT
                   && b.startTs == DAY0 + 31 * 3600 + 600 && approx b.centroidLat (HOME_LAT + 0.02)
       | _ => false
-- Fixes worse than `ACCURACY_FILTER_M` say nothing of where he was.
#guard (visitsOf (stationaryPoints HOME_LAT HOME_LON DAY0 (DAY0 + 5400) (some 500)).toArray
  [(DAY0, DAY0 + 5400)] [(DAY0, DAY0 + 5400)]).isEmpty

/-- He walks 900 m north in a quarter of an hour, is `minutes` about a shop there, and walks on. -/
private def shopping (minutes : Nat) : Array RawPoint := ((List.range (30 + minutes)).map fun m =>
  let num := Verified.FloatConst.natToFloat
  let north := if m < 15 then 60 * num m else if m < 15 + minutes then 900 + 20 * num (m % 3)
    else 900 + 60 * num (m - 14 - minutes)
  (⟨DAY0 + 60 * Int.ofNat m, HOME_LAT + north / 111194.9, HOME_LON, some 20⟩ : RawPoint)).toArray
private def walked (minutes : Nat) : List (Int × Int) := [(DAY0, DAY0 + 60 * Int.ofNat (30 + minutes))]
-- The shop is a visit though all was read as one walk; a walk alone holds none, nor a shop of three minutes.
#guard match visitsOf (shopping 20) [] (walked 20) with
       | [v] => decide (v.durationSec ≥ 19 * 60) && decide (v.durationSec ≤ 24 * 60)
                && decide (haversineMeters v.centroidLat v.centroidLon (HOME_LAT + 920 / 111194.9) HOME_LON < 15)
       | _ => false
#guard (visitsOf (shopping 20) [] []).isEmpty && (visitsOf (shopping 3) [] (walked 3)).isEmpty

/-- So many visits of `minutes` at a spot `north` metres of home, a day each from day `d` on. -/
private def spot (north : Float) (n : Nat) (minutes : Int) (d : Nat := 0) (hour : Int := 13) : List Stay :=
  (List.range n).map fun i =>
    mkStay (HOME_LAT + north / 111194.9) HOME_LON (DAY0 + Int.ofNat (d + 7 * i) * 86400 + hour * 3600) (minutes * 60)

-- Two shops 32 m apart, three times each, are two spots, the most visited first.
#guard (spotsOf (spot 0 3 20 ++ spot 32 4 20 30)).map (·.stays.length) == [4, 3]

/-! ### The places of a day -/

private def learned : List (Int × Stay) :=
  (spot 0 3 20).map ((1, ·)) ++ (spot 300 1 20 7 18).map ((2, ·)) ++ (spot 900 1 20 400).map ((3, ·))
-- Day 7 is read with the other visits to its café, without the place it was at alone, and not
-- with next year's.
#guard (placesAround learned (DAY0 + 7 * 86400) (DAY0 + 8 * 86400)).map (fun c => (c.id, c.stays.length)) == [(1, 2)]
#guard (placesAround learned (DAY0 + 30 * 86400) (DAY0 + 31 * 86400)).map (·.id) == [1, 2]
#guard (placesAround learned (DAY0 + 399 * 86400) (DAY0 + 400 * 86400)).map (·.id) == [3]
-- A day two years on has nothing else to go by than all of them.
#guard (placesAround learned (DAY0 + 1100 * 86400) (DAY0 + 1101 * 86400)).map (·.id) == [1, 2, 3]
-- A night spent over its midnight is its own on both sides of it.
#guard [0, 1].all fun d => (placesAround [(1, mkStay HOME_LAT HOME_LON (DAY0 + 22 * 3600) (8 * 3600))]
  (DAY0 + d * 86400) (DAY0 + (d + 1) * 86400)).isEmpty

/-! ### Day counting and sleep -/

private def nightStays : List Stay :=
  [mkStay HOME_LAT HOME_LON (DAY0 + 22 * 3600) (8 * 3600),
   mkStay HOME_LAT HOME_LON (DAY0 + 86400 + 22 * 3600) (8 * 3600),
   mkStay HOME_LAT HOME_LON (DAY0 + 2 * 86400 + 13 * 3600) (5 * 3600)]

private def nightCluster : Cluster :=
  ⟨1, HOME_LAT, HOME_LON, nightStays, nightStays.foldl (fun a s => a + s.durationSec) 0⟩

#guard uniqueDayCount nightStays HOME_LON == 3
-- The solar offset moves the day boundary: at lon 139 two stays share a day.
#guard uniqueDayCount nightStays 139 == 2
#guard approx (sleepHoursOf nightCluster) 16
#guard approx (sleepHoursFromFitbit nightStays
        [(DAY0 + 23 * 3600, DAY0 + 30 * 3600), (DAY0 + 86400 + 23 * 3600, DAY0 + 86400 + 29 * 3600)]) 13
#guard sleepHoursFromFitbit nightStays [] == 0

/-! ### Hour profiles -/

#guard serializeHourProfile (hourProfileForRange (DAY0 + 9 * 3600) (DAY0 + 12 * 3600) HOME_LON)
       == "0,0,0,0,0,0,0,0,143,286,286,286,0,0,0,0,0,0,0,0,0,0,0,0"
#guard serializeHourProfile (hourProfileOf nightCluster)
       == "89,89,89,89,89,89,0,0,0,0,0,0,22,44,44,44,44,44,0,0,0,44,89,89"
-- A zero-length range still samples its single instant.
#guard serializeHourProfile (hourProfileForRange DAY0 DAY0 HOME_LON)
       == "0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1000"
/-! ### Home and Work -/

private def mkCluster (id : Int) (lat lon : Float) (stays : List Stay) : Cluster :=
  ⟨id, lat, lon, stays, stays.foldl (fun a s => a + s.durationSec) 0⟩

/-- `n` nightly 22:00→06:00 stays on consecutive days. -/
private def nightly (n : Nat) (lat : Float := HOME_LAT) (lon : Float := HOME_LON) (startDay : Nat := 0) : List Stay :=
  (List.range n).map (fun i => mkStay lat lon (DAY0 + Int.ofNat (startDay + i) * 86400 + 22 * 3600) (8 * 3600))

/-- `n` weekday 09:00→17:00 stays, skipping weekends. -/
private def workdays (n : Nat) (lat lon : Float) : List Stay := Id.run do
  let mut out : Array Stay := #[]
  let mut d : Nat := 0
  while out.size < n do
    if localSolarDayOfWeek (DAY0 + Int.ofNat d * 86400 + 12 * 3600) lon ≤ 4 then
      out := out.push (mkStay lat lon (DAY0 + Int.ofNat d * 86400 + 9 * 3600) (8 * 3600))
    d := d + 1
  return out.toList

private def homeC : Cluster := mkCluster 1 HOME_LAT HOME_LON (nightly 40)
private def workC : Cluster := mkCluster 2 51.53 (-38.13) (workdays 25 51.53 (-38.13))

/-! ### Display names -/

#guard assignDisplayNames [homeC, workC, mkCluster 7 52.1 4.3 (nightly 3 52.1 4.3 5)]
       == [(1, "Home"), (2, "Work"), (7, "Stay")]
#guard assignDisplayNames [homeC] == [(1, "Home")]
-- A handful of afternoon visits earns no name at all.
#guard assignDisplayNames [mkCluster 9 51.51 (-38.12)
        ((List.range 4).map (fun i => mkStay 51.51 (-38.12) (DAY0 + Int.ofNat i * 2 * 86400 + 13 * 3600) 5400))]
       == []

/-! ### From spots to places -/

/-- An office of two desks 35 m apart, a café 30 m from one of them, a hospital's two wings, and
    shops elsewhere. -/
private def OFFICE_LON : Float := -38.13
private def town : List Cluster :=
  [clusterOf 1 (workdays 25 51.53 OFFICE_LON), clusterOf 2 (spot 1092 6 400 1 9), clusterOf 3 (spot 1027 5 25 2),
   clusterOf 4 (spot 5000 4 90), clusterOf 5 (spot 5070 2 60 3), clusterOf 6 (spot 7000 3 20), clusterOf 7 (spot 7100 2 35 2)]
private def office : List Cluster := (town.drop 1).map fun c =>
  if c.id ≤ 3 then { c with centroidLon := OFFICE_LON } else c
#guard (intentSpots (town.take 1 ++ office)).filter (·.2 == "Work") == [(1, "Work"), (2, "Work")]
-- He moves: each flat was home in its time, and the longer one is not home for ever.
private def moved : List Cluster := [clusterOf 1 (nightly 300), clusterOf 2 (nightly 40 (HOME_LAT + 0.1) HOME_LON 700)]
#guard homesAndWorks moved == [(1, "Home"), (2, "Home")]
private def homeOn (day : Int) (now : List (Int × String)) : List (Int × String) :=
  namesAround (placesAround (moved.flatMap fun c => c.stays.map ((c.id, ·)))
    (DAY0 + day * 86400) (DAY0 + (day + 1) * 86400)) now
#guard homeOn 720 [(2, "Home")] == [(2, "Home")] && homeOn 50 [(2, "Home")] == [(1, "Home")]
-- A lone day at the flat long before he is known to live there.
#guard namesAround [clusterOf 1 (nightly 1)] [(1, "Home"), (2, "Work")] == [(1, "Home")]
#guard (joinSpots [(1, "Work"), (2, "Work"), (4, "St Elsewhere"), (5, "St Elsewhere"), (6, "Shop"), (7, "Cafe")]
    (town.take 1 ++ office)).map (·.map (·.id)) == [[1, 2], [3], [4, 5], [6], [7]]
-- Two branches of a chain are two places, and two spots without a name are not one.
#guard (joinSpots [(1, "Chain"), (2, "Chain")] [clusterOf 1 (spot 0 2 20), clusterOf 2 (spot 400 1 20)]).length == 2
#guard (joinSpots [] [clusterOf 1 (spot 0 2 20), clusterOf 2 (spot 60 1 20)]).length == 2

end Verified.Geo.FocusPlaces
