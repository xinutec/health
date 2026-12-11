import Verified.FloatConst
import Std.Data.HashMap

/-!
# When a battery runs out

From a device's readings over the past weeks: the level now, whether it is
charging, and when it runs out if nobody charges it, with a range.

* **Drain by hour.** Each pair of readings that does not rise spreads its drop
  over the local hours it spans; a pair that rises is charging and says nothing
  about drain.
* **Replay** (the phone). From each past day, at this hour, that day's drain hour by hour
  (the hour's median over the history where the day has none), on into the
  following days, until the level is spent. The trajectories' 5th, 50th and
  95th percentiles are the forecast.
* **Pace** (the phone: `usePace`). When it has drained without a charge for
  the whole last hour, that hour's pace gives the middle, and the replay's
  spread around its median the range.
* **The watch** uses the counting model below instead.

Backtested on 28 days of phone readings (time to drop 15 or 30 points): the
pace is typically ×1.3 off, the replay ×1.3 to ×1.5, and the range held the
truth 75 to 80 times in 100. The watch reports whole percent every 15 minutes,
so an hour's pace is mostly zero there.

Time zones stay with the caller: it hands over the local hours the window
spans, each with its UTC bounds.
-/

namespace Verified.Geo.BatteryForecast

open Verified.FloatConst (median)

structure Reading where
  ts : Int
  level : Float
  deriving Repr, Inhabited, BEq

/-- A local hour: `key / 24` is its local day, `key % 24` its hour of day;
`[start, stop)` in UTC. -/
structure Hour where
  key : Int
  start : Int
  stop : Int
  deriving Repr, Inhabited

/-- The share of the trajectories below the range, and below its top. -/
def LOW_Q : Float := 0.05
def MID_Q : Float := 0.5
def HIGH_Q : Float := 0.95
/-- Past days the range needs: the history the backtest measured it on. -/
def MIN_DAYS : Nat := 7
/-- How far a trajectory is followed: a battery that has not run out by then
is not forecast to. -/
def HORIZON_H : Nat := 24 * 30
def SECONDS_PER_HOUR : Float := 3600
def ZERO : Float := 0
def ONE : Float := 1
def FULL : Float := 100

/-- The hour holding `t`, by its index in `hours` (sorted by `start`). -/
def hourAt (hours : Array Hour) (t : Int) : Option Nat :=
  -- The last hour starting at or before `t`, when `t` is before its end.
  let rec go (lo hi : Nat) (fuel : Nat) : Nat :=
    match fuel with
    | 0 => lo
    | fuel + 1 =>
      if hi ≤ lo + 1 then lo
      else
        let mid := (lo + hi) / 2
        if (hours[mid]!).start ≤ t then go mid hi fuel else go lo mid fuel
  if hours.isEmpty then none
  else
    let i := go 0 hours.size 64
    let h := hours[i]!
    if h.start ≤ t && t < h.stop then some i else none

/-- Per local hour, the drain over its discharging stretches: `(points,
seconds)`. A pair that rises is charging and is left out; one that falls or
holds spreads evenly over the hours it spans. -/
def drainByHour (hours : Array Hour) (rs : Array Reading) : Std.HashMap Int (Float × Float) := Id.run do
  let mut acc : Std.HashMap Int (Float × Float) := {}
  for k in [1:rs.size] do
    let a := rs[k - 1]!
    let b := rs[k]!
    if b.level > a.level || b.ts ≤ a.ts then continue
    let rate := (a.level - b.level) / Float.ofInt (b.ts - a.ts)
    let mut t := a.ts
    let mut i? := hourAt hours t
    while t < b.ts do
      match i? with
      | none => t := b.ts
      | some i =>
        let h := hours[i]!
        let e := min b.ts h.stop
        let secs := Float.ofInt (e - t)
        let (d, s) := acc.getD h.key (ZERO, ZERO)
        acc := acc.insert h.key (d + rate * secs, s + secs)
        t := e
        i? := if i + 1 < hours.size then some (i + 1) else none
  return acc

/-- Per local hour, the drain in points an hour, where it has any time. -/
def ratesByHour (acc : Std.HashMap Int (Float × Float)) : Std.HashMap Int Float :=
  acc.fold (init := {}) fun m k (d, s) => if s > ZERO then m.insert k (d / s * SECONDS_PER_HOUR) else m

/-- The `q` quantile of sorted values: the value at `⌊q·n⌋`. -/
def quantile (sorted : Array Float) (q : Float) : Float :=
  let n := sorted.size
  let i := (q * Verified.FloatConst.natToFloat n).floor.toUInt64.toNat
  sorted[min (n - 1) i]!

/-- Hours until `spend` points are drained, replaying the history from day
`start` (an index into `days`) at hour of day `hod`, `frac` of that hour left;
`none` past `HORIZON_H`. -/
def replayHours (rates : Std.HashMap Int Float) (byHod : Array Float) (days : Array Int)
    (start hod : Nat) (frac spend : Float) : Option Float := Id.run do
  let mut need := spend
  let mut hours := ZERO
  let mut di := start
  let mut h := hod
  let mut step := frac
  for _ in [0:HORIZON_H] do
    let r := rates.getD (days[di]! * 24 + Int.ofNat h) (byHod[h]!)
    if r * step ≥ need then
      return some (hours + (if r > ZERO then need / r else ZERO))
    need := need - r * step
    hours := hours + step
    step := ONE
    h := h + 1
    if h == 24 then
      h := 0
      di := if di + 1 < days.size then di + 1 else 0
  return none

/-! ## The watch: a counting model

Every 1-point drop is an event. Its rate is `base × day × hour-of-day × level`,
the level in `BAND`-point bands, fitted by raking (a Poisson model with three
factors, each with `PRIOR` pseudo-drops so an unseen one stays at 1). The level
factor is what a charge leaves behind without being named: the reading falls
fast just below full, and that is the top band's factor, not a heavy day.

Today's factor is a gamma fitted to the past days' factors, updated by today's
drops; each following day draws a past day's factor. A trajectory counts whole
drops hour by hour (Poisson) until the level is spent, `SIMS` of them from a
fixed seed, so an answer is reproducible.

Backtested on 60 days of watch readings as the server reads them (each level's
first reading and the latest sync), time to drop 10, 20 or 30 points: typically
×1.23 to ×1.28 off where the replay was ×1.31 to ×1.44, its range holding the
truth 80 to 87 times in 100. On the phone it did worse than the
replay and the pace (×1.33 against ×1.28), so the phone keeps those. -/

def BAND : Nat := 5
def NBANDS : Nat := 20
def ITERS : Nat := 50
def PRIOR : Float := 1
def SIMS : Nat := 400
def SEED : UInt64 := 0x5EED
/-- The most drops one hour's Poisson draw counts. -/
def MAX_DROPS_PER_HOUR : Nat := 200
def HALF : Float := 0.5
def TWO : Float := 2
def THREE : Float := 3
def NINE : Float := 9
def NEG_TWO : Float := -2
def TINY_VARIANCE : Float := 1e-6

/-! ### SplitMix64 -/

@[noinline] def SM_GAMMA : UInt64 := 0x9E3779B97F4A7C15
@[noinline] def SM_MUL1 : UInt64 := 0xBF58476D1CE4E5B9
@[noinline] def SM_MUL2 : UInt64 := 0x94D049BB133111EB
/-- `2⁻⁵³`: a 53-bit integer times it is uniform in `[0, 1)`. -/
def INV_TWO_53 : Float := 1.1102230246251565e-16

structure Rng where
  s : UInt64

def Rng.next (r : Rng) : UInt64 × Rng :=
  let s := r.s + SM_GAMMA
  let z := (s ^^^ (s >>> 30)) * SM_MUL1
  let z := (z ^^^ (z >>> 27)) * SM_MUL2
  (z ^^^ (z >>> 31), ⟨s⟩)

/-- Uniform in `[0, 1)`. -/
def Rng.unit (r : Rng) : Float × Rng :=
  let (x, r) := r.next
  ((x >>> 11).toFloat * INV_TWO_53, r)

/-- A standard normal (Box–Muller). -/
def Rng.normal (r : Rng) : Float × Rng :=
  let (a, r) := r.unit
  let (b, r) := r.unit
  (Float.sqrt (NEG_TWO * Float.log (ONE - a)) * Float.cos (TWO * Verified.FloatConst.pi * b), r)

/-- A gamma of shape `a`, scale 1 (Marsaglia–Tsang; below shape 1 by its boost). -/
def Rng.gammaGe1 (r : Rng) (a : Float) : Float × Rng := Id.run do
  let d := a - ONE / THREE
  let c := ONE / Float.sqrt (NINE * d)
  let mut r := r
  for _ in [0:1000] do
    let (x, r1) := r.normal
    r := r1
    let v := ONE + c * x
    if v ≤ ZERO then continue
    let v := v * v * v
    let (u, r2) := r.unit
    r := r2
    if Float.log (ONE - u) < HALF * x * x + d - d * v + d * Float.log v then return (d * v, r)
  return (d, r)

def Rng.gamma (r : Rng) (a : Float) : Float × Rng :=
  if a < ONE then
    let (g, r) := r.gammaGe1 (a + ONE)
    let (u, r) := r.unit
    (g * Float.pow (ONE - u) (ONE / a), r)
  else r.gammaGe1 a

/-- A Poisson count (Knuth), at most `MAX_DROPS_PER_HOUR`. -/
def Rng.poisson (r : Rng) (lam : Float) : Nat × Rng := Id.run do
  let l := Float.exp (ZERO - lam)
  let (p0, r0) := r.unit
  let mut p := p0
  let mut r := r0
  let mut k := 0
  while p > l && k < MAX_DROPS_PER_HOUR do
    k := k + 1
    let (u, r1) := r.unit
    p := p * u
    r := r1
  return (k, r)

/-! ### The model -/

/-- The level band a level drains in. -/
def bandOf (level : Float) : Nat :=
  min ((if level > ZERO then level.floor.toUInt64.toNat else 0) / BAND) (NBANDS - 1)

/-- One `(day, hour of day, band)` cell: its drops and seconds, in the order
first met, with the days in that order. -/
structure Cell where
  day : Nat
  hour : Nat
  band : Nat
  drops : Float
  secs : Float

/-- The cells of the discharging pairs, each split over the local hours it
spans; `days` the local days, first met first. -/
def cellsOf (hours : Array Hour) (rs : Array Reading) : Array Int × Array Cell := Id.run do
  let mut days : Array Int := #[]
  let mut dayIdx : Std.HashMap Int Nat := {}
  let mut cells : Array Cell := #[]
  let mut cellAt : Std.HashMap (Nat × Nat × Nat) Nat := {}
  for k in [1:rs.size] do
    let a := rs[k - 1]!
    let b := rs[k]!
    if b.level > a.level || b.ts ≤ a.ts then continue
    let band := bandOf a.level
    let rate := (a.level - b.level) / Float.ofInt (b.ts - a.ts)
    let mut t := a.ts
    let mut i? := hourAt hours t
    while t < b.ts do
      match i? with
      | none => t := b.ts
      | some i =>
        let h := hours[i]!
        let e := min b.ts h.stop
        let secs := Float.ofInt (e - t)
        let day := h.key / 24
        let di ← match dayIdx.get? day with
          | some x => pure x
          | none =>
            let x := days.size
            days := days.push day
            dayIdx := dayIdx.insert day x
            pure x
        let key := (di, (h.key % 24).toNat, band)
        match cellAt.get? key with
        | some ci =>
          cells := cells.modify ci fun c => { c with drops := c.drops + rate * secs, secs := c.secs + secs }
        | none =>
          cellAt := cellAt.insert key cells.size
          cells := cells.push { day := di, hour := key.2.1, band, drops := rate * secs, secs }
        t := e
        i? := if i + 1 < hours.size then some (i + 1) else none
  return (days, cells)

/-- The fitted rate: `base` drops a second, and the day, hour and band factors. -/
structure Fit where
  base : Float
  day : Array Float
  hour : Array Float
  band : Array Float

/-- Raking over `cells` (of `nDays` days). -/
def fitRates (nDays : Nat) (cells : Array Cell) : Fit := Id.run do
  let kAll := cells.foldl (fun s c => s + c.drops) ZERO
  let eAll := cells.foldl (fun s c => s + c.secs) ZERO
  let mut base := if eAll > ZERO then kAll / eAll else ZERO
  let mut D := Array.replicate nDays ONE
  let mut H := Array.replicate 24 ONE
  let mut G := Array.replicate NBANDS ONE
  for _ in [0:ITERS] do
    for which in [0:3] do
      let size := if which == 0 then nDays else if which == 1 then 24 else NBANDS
      let mut num := Array.replicate size ZERO
      let mut den := Array.replicate size ZERO
      for c in cells do
        let key := if which == 0 then c.day else if which == 1 then c.hour else c.band
        let mu := base * D[c.day]! * H[c.hour]! * G[c.band]!
        let mu := mu / (if which == 0 then D[c.day]! else if which == 1 then H[c.hour]! else G[c.band]!)
        num := num.modify key (· + c.drops)
        den := den.modify key (· + mu * c.secs)
      let upd := (Array.range size).map fun x => (num[x]! + PRIOR) / (den[x]! + PRIOR)
      if which == 0 then D := upd else if which == 1 then H := upd else G := upd
    let mh := H.foldl (· + ·) ZERO / Verified.FloatConst.natToFloat H.size
    base := base * mh
    H := H.map (· / mh)
    let mg := G.foldl (· + ·) ZERO / Verified.FloatConst.natToFloat G.size
    base := base * mg
    G := G.map (· / mg)
  return { base, day := D, hour := H, band := G }

/-- Hours until `spend` points are spent from `level`, from the latest reading in
hour `hours[i]` (at `atTs`): the 5th, 50th and 95th percentiles of the trajectories, and
the past days fitted. `none` under `MIN_DAYS` or when most never run out. -/
def modelHours (hours : Array Hour) (rs : Array Reading) (i : Nat) (atTs : Int) (level spend : Float) :
    Option (Float × Float × Float × Nat) := Id.run do
  let h0 := hours[i]!
  let today := h0.key / 24
  let hod := (h0.key % 24).toNat
  let frac0 := Float.ofInt (h0.stop - atTs) / Float.ofInt (h0.stop - h0.start)
  let (days, cells) := cellsOf hours rs
  -- The past: the days before today, renumbered in their order.
  let pastIdx := (Array.range days.size).filter fun d => days[d]! < today
  let renum : Std.HashMap Nat Nat := pastIdx.zipIdx.foldl (fun m (d, j) => m.insert d j) {}
  let past := cells.filterMap fun c => (renum.get? c.day).map fun j => { c with day := j }
  let f := fitRates pastIdx.size past
  if pastIdx.size < MIN_DAYS then return none
  let dv := f.day
  let n := Verified.FloatConst.natToFloat dv.size
  let m := dv.foldl (· + ·) ZERO / n
  let v0 := dv.foldl (fun s x => s + (x - m) * (x - m)) ZERO / n
  let v := if v0 ≤ ZERO then TINY_VARIANCE else v0
  let todayCells := cells.filter fun c => days[c.day]! == today
  let a := m * m / v + todayCells.foldl (fun s c => s + c.drops) ZERO
  let b := m / v + todayCells.foldl (fun s c => s + f.base * f.hour[c.hour]! * f.band[c.band]! * c.secs) ZERO
  let mut rng : Rng := ⟨SEED⟩
  let mut out : Array Float := #[]
  for _ in [0:SIMS] do
    let (g, r1) := rng.gamma a
    rng := r1
    let mut u := g / b
    let mut lvl := level
    let mut hrs := ZERO
    let mut h := hod
    let mut frac := frac0
    let mut need := spend
    let mut done := false
    for _ in [0:HORIZON_H] do
      let lam := f.base * u * f.hour[h]! * f.band[bandOf lvl]! * SECONDS_PER_HOUR
      let (k, r2) := rng.poisson (lam * frac)
      rng := r2
      let kf := Verified.FloatConst.natToFloat k
      if kf ≥ need then
        hrs := hrs + frac * (need / kf)
        done := true
        break
      need := need - kf
      lvl := lvl - kf
      hrs := hrs + frac
      frac := ONE
      h := h + 1
      if h == 24 then
        h := 0
        let (x, r3) := rng.unit
        rng := r3
        u := dv[(x * n).floor.toUInt64.toNat]!
    if done then out := out.push hrs
  if out.size * 2 < SIMS then return none
  let sorted := out.qsort (· < ·)
  return some (quantile sorted LOW_Q, quantile sorted MID_Q, quantile sorted HIGH_Q, pastIdx.size)

/-- What the device is doing by its latest change of level. -/
inductive State where
  | draining
  | charging
  /-- It rose to full and has not dropped since. -/
  | full
  deriving Repr, BEq, Inhabited

def stateOf (rs : Array Reading) : State := Id.run do
  let some last := rs.back? | return .draining
  let mut k := rs.size - 1
  while k > 0 do
    let prev := rs[k - 1]!
    if prev.level != last.level then
      return if prev.level < last.level then (if last.level ≥ FULL then .full else .charging) else .draining
    k := k - 1
  return .draining

structure Forecast where
  level : Float
  /-- The latest reading's instant: the forecast counts from it. -/
  atTs : Int
  state : State
  /-- When it runs out, and the range; `none` while charging or without a
      forecast. The range needs `MIN_DAYS` of history. -/
  emptyAt : Option Int := none
  low : Option Int := none
  high : Option Int := none
  /-- `"pace"` or `"usual"`. -/
  basis : Option String := none
  days : Nat := 0
  deriving Repr, Inhabited

/-- The last hour's pace in points an hour, when the device drained without a
charge from a reading at least an hour before the latest. -/
def lastHourPace (rs : Array Reading) : Option Float := Id.run do
  let some last := rs.back? | return none
  let mut k := rs.size - 1
  while k > 0 do
    let a := rs[k - 1]!
    if a.level < rs[k]!.level then return none
    if a.ts ≤ last.ts - 3600 then
      return if a.level > last.level then
        some ((a.level - last.level) / Float.ofInt (last.ts - a.ts) * SECONDS_PER_HOUR)
      else none
    k := k - 1
  return none

/-- The forecast from `rs` (any order), over the local `hours` they span. -/
def forecast (hours : Array Hour) (rs : Array Reading) (usePace : Bool) : Option Forecast := do
  -- By time, then level: an instant reported twice reads in one order.
  let rs := rs.qsort fun a b => a.ts < b.ts || (a.ts == b.ts && a.level < b.level)
  let last ← rs.back?
  let base : Forecast := { level := last.level, atTs := last.ts, state := stateOf rs }
  if base.state != .draining then return base
  let i ← hourAt hours last.ts
  let h := hours[i]!
  let today := h.key / 24
  let hod := (h.key % 24).toNat
  let frac := Float.ofInt (h.stop - last.ts) / Float.ofInt (h.stop - h.start)
  let rates := ratesByHour (drainByHour hours rs)
  let past := rates.fold (init := ({} : Std.HashMap Int Unit)) fun m k _ =>
    if k / 24 < today then m.insert (k / 24) () else m
  let days := (past.fold (init := #[]) fun a d _ => a.push d).qsort (· < ·)
  let byHod : Array Float := (Array.range 24).map fun hd =>
    let xs := rates.fold (init := []) fun acc k r =>
      if k % 24 == Int.ofNat hd && k / 24 < today then r :: acc else acc
    if xs.isEmpty then ZERO else median xs
  let runs := ((Array.range days.size).filterMap fun d =>
    replayHours rates byHod days d hod frac last.level).qsort (· < ·)
  let enough := days.size ≥ MIN_DAYS && runs.size * 2 > days.size
  let atH := fun (hrs : Float) => last.ts + (hrs * SECONDS_PER_HOUR).round.toInt64.toInt
  if !usePace then
    let some (lo, mid, hi, nd) := modelHours hours rs i last.ts last.level last.level
      | return { base with days := days.size }
    return { base with emptyAt := some (atH mid), basis := some "usual", days := nd
                       low := some (atH lo), high := some (atH hi) }
  let pace := lastHourPace rs
  match pace with
  | some p =>
    let mid := last.level / p
    let spread := if enough then
        let m := quantile runs MID_Q
        if m > ZERO then some (quantile runs LOW_Q / m, quantile runs HIGH_Q / m) else none
      else none
    return { base with emptyAt := some (atH mid), basis := some "pace", days := days.size
                       low := spread.map fun s => atH (mid * s.1)
                       high := spread.map fun s => atH (mid * s.2) }
  | none =>
    if !enough then return { base with days := days.size }
    return { base with emptyAt := some (atH (quantile runs MID_Q)), basis := some "usual"
                       days := days.size
                       low := some (atH (quantile runs LOW_Q))
                       high := some (atH (quantile runs HIGH_Q)) }

/-! ## Guards -/

private def T0 : Int := 1765497600  -- a local midnight, UTC-aligned for the guards
private def hrs (n : Nat) : Array Hour :=
  (Array.range n).map fun i => { key := 1000 * 24 + Int.ofNat i, start := T0 + 3600 * Int.ofNat i,
                                 stop := T0 + 3600 * (Int.ofNat i + 1) }
private def r (t : Int) (l : Float) : Reading := { ts := t, level := l }

-- The hour holding an instant, and none outside the window.
#guard hourAt (hrs 48) (T0 + 3600 * 5 + 10) == some 5
#guard hourAt (hrs 48) (T0 - 1) == none
#guard hourAt (hrs 48) (T0 + 3600 * 48) == none

-- A pair falling 2 points across an hour boundary spreads over both hours.
#guard (drainByHour (hrs 4) #[r (T0 + 1800) 50, r (T0 + 5400) 48]).toList.length == 2
#guard (ratesByHour (drainByHour (hrs 4) #[r (T0 + 1800) 50, r (T0 + 5400) 48])).get? (24000) == some 2
-- A rise is charging and says nothing about drain.
#guard (drainByHour (hrs 4) #[r T0 40, r (T0 + 600) 45]).isEmpty

-- The latest change of level says what it is doing.
#guard stateOf #[r 0 50, r 10 49, r 20 49] == .draining
#guard stateOf #[r 0 50, r 10 60, r 20 60] == .charging
#guard stateOf #[r 0 99, r 10 100, r 20 100] == .full

-- The last hour's pace, only when it drained through the whole hour.
#guard lastHourPace #[r 0 60, r 1800 58, r 3600 56] == some 4
#guard lastHourPace #[r 0 60, r 1800 62, r 3600 56] == none
#guard lastHourPace #[r 1800 58, r 3600 56] == none

-- Ten days draining 2 points an hour: from 40 points, empty in 20 hours.
private def steady : Array Reading :=
  (Array.range (24 * 10 + 1)).map fun i => r (T0 + 3600 * Int.ofNat i) (FULL - Verified.FloatConst.natToFloat (2 * (i % 24)))
#guard ((forecast (hrs (24 * 11)) steady.pop false).map (·.state)) == some .draining
-- The watch's model on the same days: a forecast, inside its own range. (Here
-- level and hour of day always coincide, so no guard can pin its middle.)
#guard ((forecast (hrs (24 * 11)) (steady.pop.push (r (T0 + 3600 * 240) 40)) false).map fun f =>
  match f.low, f.emptyAt, f.high with
  | some lo, some mid, some hi => f.basis == some "usual" && f.days == 10 && decide (lo ≤ mid) && decide (mid ≤ hi)
  | _, _, _ => false) == some true

-- SplitMix64 against its published first output from seed 0.
#guard (Rng.next ⟨0⟩).1 == 0xE220A8397B1DCDAF
-- Draws average their parameter: 20 000 of them, within a few standard errors.
private def meanOf (draw : Rng → Float × Rng) (n : Nat) : Float := Id.run do
  let mut r : Rng := ⟨7⟩
  let mut s := ZERO
  for _ in [0:n] do
    let (x, r1) := draw r
    r := r1
    s := s + x
  return s / Verified.FloatConst.natToFloat n
#guard (meanOf (fun r => r.unit) 20000 - 0.5).abs < 0.01
#guard (meanOf (fun r => r.gamma 3) 20000 - 3).abs < 0.05
#guard (meanOf (fun r => r.gamma 0.5) 20000 - 0.5).abs < 0.02
#guard (meanOf (fun r => let (k, r) := r.poisson 2.5; (Verified.FloatConst.natToFloat k, r)) 20000 - 2.5).abs < 0.05

-- Raking recovers a day that drained twice as fast, whatever the hour.
private def twoDays : Array Cell :=
  #[{ day := 0, hour := 3, band := 10, drops := 10, secs := 36000 },
    { day := 1, hour := 3, band := 10, drops := 20, secs := 36000 },
    { day := 0, hour := 4, band := 10, drops := 10, secs := 36000 },
    { day := 1, hour := 4, band := 10, drops := 20, secs := 36000 }]
#guard let f := fitRates 2 twoDays; ((f.day[1]! / f.day[0]!) - 2).abs < 0.05
#guard ((forecast (hrs (24 * 11)) (steady.pop.push (r (T0 + 3600 * 240) 40)) false).bind (·.basis))
  == some "usual"
-- With under `MIN_DAYS` of history there is no forecast but the level.
#guard ((forecast (hrs 72) ((steady.extract 0 49).push (r (T0 + 3600 * 48) 40)) false).bind (·.emptyAt)) == none

end Verified.Geo.BatteryForecast
