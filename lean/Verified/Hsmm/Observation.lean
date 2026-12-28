import Verified.Fix
import Verified.FloatConst
/-!
# Per-minute observation tensor

One row per minute of a local day (1440, or 1380/1500 on DST days) from the
GPS, HR, step and sleep streams: median lat/lon, mean speed, mean HR, summed
cadence, `inBed`, watch-liveness cadence imputation, and nearest-fix scans.

Time zones stay in Rust: this takes `startUtc`, the day's minutes and a
per-minute `localCtx`. The rest is bit-exact (fixed-order float sums, no
transcendentals). UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Hsmm.Observation

open Verified.FloatConst (median)

def SECONDS_PER_MINUTE : Int := 60
def WATCH_LIVENESS_WINDOW_MIN : Nat := 5

structure GpsPoint where
  ts : Int
  lat : Float
  lon : Float
  speedKmh : Float
  /-- The fix's reported horizontal accuracy in metres, when the capture
      carries it. -/
  accuracyM : Option Float := none

/-- A fix as the phone reported it, before the Kalman moves it. -/
structure ReportedFix where
  ts : Int
  lat : Float
  lon : Float
  accuracyM : Option Float := none
  deriving BEq, Inhabited

structure HrPoint where
  ts : Int
  bpm : Float

structure StepPoint where
  ts : Int
  steps : Float

/-- A sleep-stage interval; the stage label is irrelevant to `inBed` (any
    overlap marks the minute). -/
structure SleepRec where
  startTs : Int
  endTs : Int

structure GpsAgg where
  lat : Float
  lon : Float
  speedKmh : Float
  /-- The median reported accuracy of the minute's fixes, when any carries one. -/
  accuracyM : Option Float := none
  deriving BEq

/-- A nearest GPS fix (top-of-minute ts + coordinates). -/
abbrev Fix := Verified.GeoFix

structure ObsRow where
  ts : Int
  gps : Option GpsAgg
  hr : Option Float
  cadence : Option Float
  hourLocal : Nat
  dayOfWeekLocal : Nat
  inBed : Bool
  roadDistM : Option Float
  railDistM : Option Float
  /-- The proximity table held this minute, so a `none` distance is "nothing in
      range"; without it `none` is "not asked". -/
  proxKnown : Bool := false
  /-- The nearest drivable road's limit (km/h), where the map tags one. -/
  roadMaxKmh : Option Float := none
  prevGpsFix : Option Fix
  nextGpsFix : Option Fix
  /-- The accuracy (m) those two fixes report, 0 where they carry none. -/
  prevAccM : Float := 0
  nextAccM : Float := 0
  /-- The minute's own first and last raw fix. `gps` is the minute's median,
      and on a minute straddling a ride's end that is a point between two
      stations; a boundary is read from the fix at it. -/
  firstFix : Option Fix := none
  lastFix : Option Fix := none
  /-- The minute's fixes as reported. `gps` is smoothed: where a tunnel leaves
      a fix a minute, the smoother carries it hundreds of metres off a track the
      fix itself lies on. -/
  reported : List ReportedFix := []
  /-- `gps` is of the fixes as reported, the smoother having kept none: enough to
      say where he passed, too coarse to say that he stood there. -/
  restored : Bool := false
  deriving Inhabited, BEq

/-- The squared accuracies (m²) of the fixes either side of the minute, together. -/
def ObsRow.gapAcc2 (o : ObsRow) : Float := o.prevAccM * o.prevAccM + o.nextAccM * o.nextAccM

/-- `mean` — sum in original (insertion) order / length. Empty → 0. Order is
    load-bearing: float addition is not associative. -/
def mean (values : List Float) : Float :=
  if values.isEmpty then 0 else (values.foldl (· + ·) 0.0) / values.length.toFloat

/-- Minute index of a ts within the local day, or none when outside `[start, end)`. -/
def bucketIndex (startUtc endUtc ts : Int) : Option Nat :=
  if ts < startUtc || ts ≥ endUtc then none
  else some ((ts - startUtc) / SECONDS_PER_MINUTE).toNat

/-- Bucket a stream into `minutes` per-minute arrays, preserving input order
    within each minute (so downstream `mean` folds are order-fixed). -/
def bucketize {α : Type} (startUtc : Int) (minutes : Nat) (tsOf : α → Int) (xs : List α) :
    Array (Array α) :=
  let endUtc := startUtc + Int.ofNat minutes * SECONDS_PER_MINUTE
  xs.foldl (fun buckets x =>
    match bucketIndex startUtc endUtc (tsOf x) with
    | none => buckets
    | some m => buckets.modify m (·.push x)) (Array.replicate minutes #[])

/-- How the day before ended: its decode's last segment and the learned place that was
    at, and the evening's last fix good enough to use. -/
structure DayBefore where
  mode : String
  since : Int
  fix : Option ReportedFix := none
  place : Option Int := none

/-- Whether he was at rest as the day began. -/
def DayBefore.rested (d : DayBefore) : Bool := d.mode == "stationary"

/-- Where he was as the day began, as a fix of its first instant: the last one before
    it, if the day before ended at rest and it is of that rest. Without it a day knows no
    place before its own first fix: his first walk began while he was still at home,
    pottering, and a night the phone was silent was spent at the next afternoon's café. -/
def atMidnight (startUtc : Int) (d : DayBefore) : Option ReportedFix :=
  (d.fix.filter fun f => d.rested && d.since ≤ f.ts).map ({ · with ts := startUtc })

private def lastFix : ReportedFix := ⟨85000, 51.5, -0.1, some 12⟩
#guard atMidnight 86400 { mode := "stationary", since := 80000, fix := lastFix } == some ⟨86400, 51.5, -0.1, some 12⟩
-- On his way at midnight, or silent since before he arrived: not known.
#guard atMidnight 86400 { mode := "train", since := 80000, fix := lastFix } == none
#guard atMidnight 86400 { mode := "stationary", since := 85500, fix := lastFix } == none

/-- How far ahead (s) the next fix may lie for a speed on to it. -/
def AHEAD_MAX_S : Int := 600
private def R_EARTH_M : Float := 6371000
private def KMH_PER_MS : Float := 3.6

/-- The fixes as reported, each with the speed on to the next (0 where none
    follows in time): what the smoother gives a fix it starts anew from. -/
def asPoints (reported : List ReportedFix) : List GpsPoint :=
  let on := fun (a : ReportedFix) (b? : Option ReportedFix) => match b? with
    | some b =>
      let dt := b.ts - a.ts
      if dt ≤ 0 || dt ≥ AHEAD_MAX_S then 0 else
      let rad := Verified.FloatConst.pi / 180
      let dy := (b.lat - a.lat) * rad * R_EARTH_M
      let dx := (b.lon - a.lon) * rad * R_EARTH_M * Float.cos (a.lat * rad)
      Float.sqrt (dy * dy + dx * dx) / Float.ofInt dt * KMH_PER_MS
    | none => 0
  (reported.zip (reported.tail.map some ++ [none])).map fun (a, b?) =>
    ⟨a.ts, a.lat, a.lon, on a b?, a.accuracyM⟩

private def ceilDiv (a b : Int) : Int := (a + b - 1) / b

/-- Per-minute `inBed`: true when any sleep record overlaps the minute. -/
def markInBed (startUtc : Int) (minutes : Nat) (sleep : List SleepRec) : Array Bool :=
  sleep.foldl (fun flags rec =>
    let startMin := max 0 ((rec.startTs - startUtc) / SECONDS_PER_MINUTE)
    let endMin := min (Int.ofNat minutes) (ceilDiv (rec.endTs - startUtc) SECONDS_PER_MINUTE)
    (List.range minutes).foldl (fun fs m =>
      if startMin ≤ (Int.ofNat m) && (Int.ofNat m) < endMin then fs.set! m true else fs) flags)
    (Array.replicate minutes false)

/-- Distance to the nearest alive minute at-or-before each index (0 if the
    minute itself is alive), or none when no alive minute precedes it. -/
private def prevAliveDist (alive : Array Bool) : Array (Option Nat) :=
  (List.range alive.size).foldl
    (fun (st : (Option Nat) × Array (Option Nat)) m =>
      let last := if alive[m]?.getD false then some m else st.1
      (last, st.2.push (last.map (fun l => m - l))))
    (none, #[]) |>.2

private def nextAliveDist (alive : Array Bool) : Array (Option Nat) :=
  ((List.range alive.size).reverse.foldl
    (fun (st : (Option Nat) × Array (Option Nat)) m =>
      let next := if alive[m]?.getD false then some m else st.1
      (next, st.2.push (next.map (fun nx => nx - m))))
    (none, #[]) |>.2).reverse

/-- Build the observation tensor, one row for each of the day's `minutes`.
    `localCtx m = (hourLocal, dayOfWeek)` and
    `proximityAt ts = some (roadDistM?, railDistM?, roadMaxKmh?)` (`none` for a
    minute not asked) are caller-resolved (tz / OSM);
    everything else is computed here. `raw` is `reported` as points (`asPoints`),
    cleaned like `points`. -/
def buildObservationTensor
    (startUtc : Int) (minutes : Nat)
    (points : List GpsPoint) (hr : List HrPoint) (steps : List StepPoint)
    (sleep : List SleepRec)
    (localCtx : Nat → Nat × Nat)
    (proximityAt : Int → Option (Option Float × Option Float × Option Float))
    (reported : List ReportedFix := []) (raw : List GpsPoint := []) : Array ObsRow :=
  let reportedB := bucketize startUtc minutes ReportedFix.ts reported
  let rawB := bucketize startUtc minutes GpsPoint.ts raw
  -- The smoother drops a fix it cannot follow, and those are the first out of a
  -- tunnel: a minute it leaves without a point is read as reported.
  let smoothB := bucketize startUtc minutes GpsPoint.ts points
  let gpsB := smoothB.mapIdx fun m rows => if rows.isEmpty then rawB[m]?.getD #[] else rows
  let ends := gpsB.mapIdx fun m rows => match rawB[m]? with
    | some raw => if raw.isEmpty then rows else raw
    | none => rows
  let hrB := bucketize startUtc minutes HrPoint.ts hr
  let stepB := bucketize startUtc minutes StepPoint.ts steps
  let inBed := markInBed startUtc minutes sleep
  -- Pass 1: per-minute aggregates.
  let gpsArr : Array (Option GpsAgg) := (List.range minutes).foldl (fun a m =>
    let rows := gpsB[m]?.getD #[]
    a.push (if rows.isEmpty then none else
      let accs := rows.toList.filterMap GpsPoint.accuracyM
      some ⟨median (rows.toList.map GpsPoint.lat), median (rows.toList.map GpsPoint.lon),
            mean (rows.toList.map GpsPoint.speedKmh),
            if accs.isEmpty then none else some (median accs)⟩)) #[]
  let hrArr : Array (Option Float) := (List.range minutes).foldl (fun a m =>
    let rows := hrB[m]?.getD #[]
    a.push (if rows.isEmpty then none else some (mean (rows.toList.map HrPoint.bpm)))) #[]
  let cad0 : Array (Option Float) := (List.range minutes).foldl (fun a m =>
    let rows := stepB[m]?.getD #[]
    a.push (if rows.isEmpty then none else some (rows.foldl (fun s x => s + x.steps) 0.0))) #[]
  -- Pass 2: watch-liveness cadence imputation.
  let alive : Array Bool := (List.range minutes).foldl (fun a m =>
    a.push (!(stepB[m]?.getD #[]).isEmpty || !(hrB[m]?.getD #[]).isEmpty)) #[]
  let dayHasStepRows := (List.range minutes).any (fun m => !(stepB[m]?.getD #[]).isEmpty)
  let cad : Array (Option Float) :=
    if dayHasStepRows then
      let pd := prevAliveDist alive
      let nd := nextAliveDist alive
      (List.range minutes).foldl (fun a m =>
        let c0 := cad0[m]?.getD none
        let impute := c0.isNone
          && (match pd[m]?.getD none with | some d => d ≤ WATCH_LIVENESS_WINDOW_MIN | none => false)
          && (match nd[m]?.getD none with | some d => d ≤ WATCH_LIVENESS_WINDOW_MIN | none => false)
        a.push (if impute then some 0 else c0)) #[]
    else cad0
  -- Pass 3: forward prev-fix, backward next-fix, each with its accuracy.
  let nearest := fun (st : Option (Fix × Float) × Array (Option (Fix × Float))) (m : Nat) =>
    let ts := startUtc + (Int.ofNat m) * SECONDS_PER_MINUTE
    let running := match gpsArr[m]?.getD none with
      | some g => some (⟨ts, g.lat, g.lon⟩, g.accuracyM.getD 0)
      | none => st.1
    (running, st.2.push running)
  let prevArr := ((List.range minutes).foldl nearest (none, #[])).2
  let nextArr := ((List.range minutes).reverse.foldl nearest (none, #[])).2.reverse
  -- Assemble.
  (List.range minutes).foldl (fun a m =>
    let ts := startUtc + (Int.ofNat m) * SECONDS_PER_MINUTE
    let (hour, dow) := localCtx m
    let prox := proximityAt ts
    let (road, rail, roadMax) := prox.getD (none, none, none)
    a.push {
      ts, gps := gpsArr[m]?.getD none, hr := hrArr[m]?.getD none, cadence := cad[m]?.getD none,
      hourLocal := hour, dayOfWeekLocal := dow, inBed := inBed[m]?.getD false,
      roadDistM := road, railDistM := rail, proxKnown := prox.isSome, roadMaxKmh := roadMax,
      prevGpsFix := (prevArr[m]?.getD none).map (·.1), nextGpsFix := (nextArr[m]?.getD none).map (·.1),
      prevAccM := ((prevArr[m]?.getD none).map (·.2)).getD 0, nextAccM := ((nextArr[m]?.getD none).map (·.2)).getD 0,
      reported := (reportedB[m]?.getD #[]).toList
      restored := (smoothB[m]?.getD #[]).isEmpty && (gpsArr[m]?.getD none).isSome,
      firstFix := (ends[m]?.getD #[]).foldl (fun (acc : Option Fix) p =>
        match acc with
        | some f => if p.ts < f.ts then some ⟨p.ts, p.lat, p.lon⟩ else acc
        | none => some ⟨p.ts, p.lat, p.lon⟩) none,
      lastFix := (ends[m]?.getD #[]).foldl (fun (acc : Option Fix) p =>
        match acc with
        | some f => if p.ts > f.ts then some ⟨p.ts, p.lat, p.lon⟩ else acc
        | none => some ⟨p.ts, p.lat, p.lon⟩) none }) #[]

/-- The first minute whose row differs between two tensors, `none` when every
    row agrees: where a decode of the later one stops matching the earlier. -/
def firstDiff (a b : Array ObsRow) : Option Nat :=
  (List.range (max a.size b.size)).find? fun m => a[m]? != b[m]?

/-- The newest instant inside `[startUtc, endUtc)` any stream reports: a fix, a
    heart-rate sample or a step count. -/
def lastObservation (startUtc endUtc : Int) (points : List GpsPoint) (hr : List HrPoint)
    (steps : List StepPoint) : Option Int :=
  (points.map (·.ts) ++ hr.map (·.ts) ++ steps.map (·.ts)).foldl
    (fun (acc : Option Int) t =>
      if t < startUtc || t ≥ endUtc then acc
      else match acc with
        | some m => some (max m t)
        | none => some t) none

/-- How many of the day's `minutes` a decode may read at `nowTs`: all of them
    once the day is over (`none`), else through the minute of the `last`
    observation. Past it nothing has been observed, and a decode there is the
    model's guess at the future, served as if it had happened. -/
def observedMinutes (startUtc : Int) (minutes : Nat) (nowTs : Int) (last : Option Int) :
    Option Nat :=
  if nowTs ≥ startUtc + Int.ofNat minutes * SECONDS_PER_MINUTE then none
  else some (match last with
    | none => 0
    | some t => ((t - startUtc) / SECONDS_PER_MINUTE).toNat + 1)

-- `buildObservationTensor`'s reference values.
private def gp (relTs : Int) (lat lon spd : Float) : GpsPoint := ⟨1784156400 + relTs, lat, lon, spd, none⟩
private def hp (relTs : Int) (bpm : Float) : HrPoint := ⟨1784156400 + relTs, bpm⟩
private def sp (relTs : Int) (n : Float) : StepPoint := ⟨1784156400 + relTs, n⟩

private def pts : List GpsPoint :=
  [gp 5 51.5 (-0.1) 4, gp 40 51.52 (-0.12) 6, gp 70 51.53 (-0.13) 5,
   gp 430 51.6 (-0.2) 3, gp 490 51.61 (-0.21) 2]
private def hrs : List HrPoint := [hp 20 60, hp 50 70, hp 210 80, hp 425 72]
private def stps : List StepPoint := [sp 60 50, sp 480 30]

private def tensor : Array ObsRow :=
  buildObservationTensor 1784156400 1440 pts hrs stps [] (fun _ => (0, 0)) (fun _ => none)

/-- Project a minute to the fields the reference pins (fix ts shown relative to
    startUtc). -/
private def proj (o : ObsRow) :
    Option (Float × Float × Float) × Option Float × Option Float
      × Option (Int × Float × Float) × Option (Int × Float × Float) :=
  (o.gps.map (fun g => (g.lat, g.lon, g.speedKmh)), o.hr, o.cadence,
   o.prevGpsFix.map (fun f => (f.ts - 1784156400, f.lat, f.lon)),
   o.nextGpsFix.map (fun f => (f.ts - 1784156400, f.lat, f.lon)))

#guard proj tensor[0]! ==
  (some (51.510000000000005, -0.11, 5), some 65, some 0,
   some (0, 51.510000000000005, -0.11), some (0, 51.510000000000005, -0.11))
#guard proj tensor[1]! ==
  (some (51.53, -0.13, 5), none, some 50, some (60, 51.53, -0.13), some (60, 51.53, -0.13))
#guard proj tensor[2]! ==
  (none, none, some 0, some (60, 51.53, -0.13), some (420, 51.6, -0.2))
#guard proj tensor[3]! ==
  (none, some 80, some 0, some (60, 51.53, -0.13), some (420, 51.6, -0.2))
#guard proj tensor[6]! ==
  (none, none, some 0, some (60, 51.53, -0.13), some (420, 51.6, -0.2))
#guard proj tensor[7]! ==
  (some (51.6, -0.2, 3), some 72, some 0, some (420, 51.6, -0.2), some (420, 51.6, -0.2))
#guard proj tensor[8]! ==
  (some (51.61, -0.21, 2), none, some 30, some (480, 51.61, -0.21), some (480, 51.61, -0.21))
#guard proj tensor[9]! ==
  (none, none, none, some (480, 51.61, -0.21), none)

-- The smoother kept nothing of minutes 2 and 3: they are read as reported, each
-- fix with its speed on to the next; minute 7 keeps its point, and its last fix
-- is the reported one.
private def said : List ReportedFix :=
  [⟨1784156400 + 130, 51.5, -0.1, some 20⟩, ⟨1784156400 + 160, 51.501, -0.1, some 30⟩,
   ⟨1784156400 + 190, 51.501, -0.1, none⟩, ⟨1784156400 + 430, 51.7, -0.3, none⟩]
private def tensorRaw : Array ObsRow :=
  buildObservationTensor 1784156400 1440 pts hrs stps [] (fun _ => (0, 0)) (fun _ => none) said (asPoints said)
#guard (asPoints said).map (fun p => (p.speedKmh * 10).round / 10) == [13.3, 0, 391.5, 0]
#guard tensorRaw[2]!.gps.map (fun g => (g.lat, g.accuracyM)) == some (51.5005, some 25)
#guard tensorRaw[3]!.gps.map (·.accuracyM) == some none
#guard tensorRaw[3]!.restored && !tensorRaw[7]!.restored && !tensorRaw[4]!.restored
#guard tensorRaw[7]!.gps == tensor[7]!.gps && tensorRaw[7]!.lastFix.map (·.lat) == some 51.7
#guard tensorRaw[4]!.prevGpsFix.map (·.ts) == some (1784156400 + 180)

-- The same day before its last two fixes arrived: the fix at minute 7 reaches
-- back over the dark minutes 2–6 (`nextGpsFix`), so they are the first to move.
private def tensorEarly : Array ObsRow :=
  buildObservationTensor 1784156400 1440 (pts.take 3) hrs stps [] (fun _ => (0, 0)) (fun _ => none)
#guard firstDiff tensor tensor == none
#guard firstDiff tensorEarly tensor == some 2

-- inBed marking: a record covering [start+90s, start+150s] marks minutes 1 and 2.
#guard (markInBed 1784156400 1440 [⟨1784156400 + 90, 1784156400 + 150⟩])[1]! == true
#guard (markInBed 1784156400 1440 [⟨1784156400 + 90, 1784156400 + 150⟩])[2]! == true
#guard (markInBed 1784156400 1440 [⟨1784156400 + 90, 1784156400 + 150⟩])[0]! == false
#guard (markInBed 1784156400 1440 [⟨1784156400 + 90, 1784156400 + 150⟩])[3]! == false

-- A DST day's tensor is as long as the day: a 25-hour day keeps its last hour.
#guard (buildObservationTensor 1784156400 1500 [gp 89940 51.5 (-0.1) 4] [] [] []
          (fun _ => (0, 0)) (fun _ => none)).size == 1500
#guard ((buildObservationTensor 1784156400 1500 [gp 89940 51.5 (-0.1) 4] [] [] []
          (fun _ => (0, 0)) (fun _ => none))[1499]!.gps).isSome

-- A day in progress ends with the minute of its last observation, whichever
-- stream holds it; one that is over is read whole.
#guard lastObservation 1784156400 (1784156400 + 86400) pts hrs stps == some (1784156400 + 490)
#guard lastObservation 1784156400 (1784156400 + 86400) [gp 86400 51.5 (-0.1) 4] [hp (-1) 60] [] == none
#guard observedMinutes 1784156400 1440 (1784156400 + 600) (some (1784156400 + 490)) == some 9
#guard observedMinutes 1784156400 1440 (1784156400 + 600) (some 1784156400) == some 1
#guard observedMinutes 1784156400 1440 (1784156400 + 600) none == some 0
#guard observedMinutes 1784156400 1440 (1784156400 + 86399) (some (1784156400 + 86399)) == some 1440
#guard observedMinutes 1784156400 1440 (1784156400 + 86400) (some (1784156400 + 490)) == none

end Verified.Hsmm.Observation
