import Verified.FloatConst
import Std.Data.HashMap

/-!
# When a battery runs out

From a device's readings over the past weeks: the level now, whether it is
charging, and when it runs out if nobody charges it, with a range.

* **Drain by hour.** Each pair of readings that does not rise spreads its drop
  over the local hours it spans; a pair that rises is charging and says nothing
  about drain.
* **Replay.** From each past day, at this hour, that day's drain hour by hour
  (the hour's median over the history where the day has none), on into the
  following days, until the level is spent. The trajectories' 5th, 50th and
  95th percentiles are the forecast.
* **Pace** (the phone: `usePace`). When it has drained without a charge for
  the whole last hour, that hour's pace gives the middle, and the replay's
  spread around its median the range.

Backtested on 28 days of phone and 60 of watch readings (time to drop 15 or
30 points): the phone's pace is typically ×1.3 off, the replay ×1.3 to ×1.5,
and the range held the truth 75 to 80 times in 100; the watch's replay ×1.3 to
×1.4, holding 91 to 93. The watch reports whole percent every 15 minutes, so an
hour's pace is mostly zero there and it uses the replay alone.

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
  let pace := if usePace then lastHourPace rs else none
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
#guard ((forecast (hrs (24 * 11)) (steady.pop.push (r (T0 + 3600 * 240) 40)) false).bind (·.emptyAt))
  == some (T0 + 3600 * 260)
#guard ((forecast (hrs (24 * 11)) (steady.pop.push (r (T0 + 3600 * 240) 40)) false).bind (·.basis))
  == some "usual"
-- With under `MIN_DAYS` of history there is no forecast but the level.
#guard ((forecast (hrs 72) ((steady.extract 0 49).push (r (T0 + 3600 * 48) 40)) false).bind (·.emptyAt)) == none

end Verified.Geo.BatteryForecast
