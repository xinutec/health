import Verified.Hsmm.JourneyBuild
import Verified.HsmmSegments
/-!
# When a ride left and arrived, to the second

The decoder draws a ride in whole minutes. The fixes say more: between two of
them he was aboard or on foot, and each pair speaks for one or the other under
the pair laws the decode itself scores with (`Assemble.spanScore`). A ride is
the run of pairs that speaks most for being aboard, both its ends chosen at
once, so a train standing at a station before its last hop does not end there
and a one-minute ride's ends cannot cross.

The ends stay beside the decoder's minutes: it weighed steps and stations the
pairs know nothing of, and underground the phone repeats a position for
minutes, which reads as standing still. A ride shorter than any train makes it was
read off such a position, and its start comes from the line's usual time
(`leftInTime`).

UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Hsmm.RideEdges

open Observation (ReportedFix)

/-- How far (s) an end may lie from the decoder's minute: the grid is a minute
    wide. -/
def EDGE_WITHIN_S : Int := 60

private def ZERO : Float := 0
private def KMH_PER_MS : Float := 3.6

/-- A side of a ride with a walk or a stay beyond it: the decoder's minute for
    the end, and how far the end may go into that neighbour, its middle. -/
structure Side where
  minute : Int
  limit : Int
  deriving Inhabited

/-- `log P` of a pair of fixes `v` km/h apart, `noise` the squared speed their
    accuracies allow. -/
abbrev PairLaw := Float → Float → Float

private def accuracy (f : ReportedFix) : Float := f.accuracyM.getD Assemble.ACCURACY_DEFAULT_M

/-- A pair's distance (m) and what it says for being aboard rather than on foot. -/
private def weigh (aboard afoot : PairLaw) (a b : ReportedFix) : Float × Float :=
  let dM := FloatScore.haversineMeters a.lat a.lon b.lat b.lon
  let perS := KMH_PER_MS / Float.ofInt (b.ts - a.ts)
  let noise := (accuracy a * accuracy a + accuracy b * accuracy b) * perS * perS
  (dM, aboard (dM * perS) noise - afoot (dM * perS) noise)

/-- The least whole seconds a ride takes over `dM`. -/
private def way (dM : Float) : Int := (JourneyBuild.leastSeconds dM).ceil.toInt64.toInt

/-- A ride's start and end in seconds, for a ride of the decoder's from `from_`
    to `to_`; a side without a walk or stay beyond keeps its minute. `fixes` are
    in time order. He left after a pair's first fix and in time to reach the second,
    and between those the decoder's minute stands. He arrived by the fix that shows
    him there; where that is long in coming, at the decoder's minute, as far as the
    way leaves room. The pair the minute lies in is always one of the choices, held
    to the window: he moved in it whatever the decoder says of the time. -/
def edges (aboard afoot : PairLaw) (fixes : Array ReportedFix) (from_ to_ : Int)
    (before after : Option Side) : Int × Int := Id.run do
  let lo := (before.map (·.limit)).getD from_
  let hi := (after.map (·.limit)).getD to_
  -- The fixes between the limits and, past a limit, the one beyond: the pair
  -- across it can hold the ride.
  let first := (fixes.findIdx? fun f => decide (f.ts ≥ lo)).getD fixes.size
  let past := (fixes.findIdx? fun f => decide (f.ts > hi)).getD fixes.size
  let w := fixes.extract (if before.isSome then first - 1 else first) (if after.isSome then past + 1 else past)
  let pairs := (w.zip (w.extract 1 w.size)).filter fun (a, b) => decide (b.ts > a.ts)
  let said := pairs.map fun (a, b) => weigh aboard afoot a b
  -- `upTo[k]`: what the pairs before `k` say together.
  let upTo := said.foldl (fun acc (_, gain) => acc.push (acc.back! + gain)) #[ZERO]
  -- The moments a side can lie at, a pair each: `(what the pairs before it say, when)`.
  let moments := fun (side : Option Side) (k0 : Nat) (inPair : Int → Int → Int → Int → Int)
      (toLimit : Int → Int → Int) => match side with
    | none => #[]
    | some s => (pairs.zip said).zipIdx.filterMap fun (((a, b), dM, _), k) =>
      let t := inPair a.ts b.ts (way dM) s.minute
      let held := toLimit (max (s.minute - EDGE_WITHIN_S) (min (s.minute + EDGE_WITHIN_S) t)) s.limit
      if held == t || (a.ts ≤ s.minute && s.minute ≤ b.ts) then some (upTo[k + k0]!, held) else none
  let starts := moments before 0 (fun a b need m => min (max a m) (max a (b - need))) max
  let ends := moments after 1 (fun a b need m => if b ≤ m + EDGE_WITHIN_S then b else max m (a + need)) min
  -- A side nothing can move keeps its minute.
  let starts := if starts.isEmpty then #[(ZERO, from_)] else starts
  let ends := if ends.isEmpty then #[(upTo.back!, to_)] else ends
  let mut best : Option (Float × Int × Int) := none
  for (e, t1) in ends do
    for (s, t0) in starts do
      if t0 < t1 && best.all fun (v, _, _) => e - s > v then best := some (e - s, t0, t1)
  return (best.map (·.2)).getD (from_, to_)

/-- The laws of a day's model: a state's, and on foot as likely walking as
    standing. -/
def lawOf (c : Assemble.ModelContext) (st : Emissions.State) : PairLaw := fun v noise =>
  let g := Assemble.spanScore (Emissions.priorOf c.priors st) v noise
  g + SegmentEmission.speedRobust c.segEm.p st.mode g

def footLaw (c : Assemble.ModelContext) : PairLaw :=
  let walk := lawOf c ⟨.walking, none, none⟩
  let stand := lawOf c ⟨.stationary, none, none⟩
  fun v noise => Float.log (Journey.HALF * (Float.exp (walk v noise) + Float.exp (stand v noise)))

/-- A ride's way between its stations: the line, the metres along it, the calls between. -/
structure Way where
  line : String
  pathM : Float
  calls : Float

private def S_PER_MIN : Float := 60

/-- The least seconds a train takes for the way. -/
def Way.least (w : Way) : Float :=
  JourneyBuild.leastSeconds w.pathM + StationStops.CALL_LEAST_S * w.calls

/-- What a ride takes on top of its line's law, which is fitted on whole minutes from
    the last fix at the station and knows no pulling away. The 37 rides shorter than any
    train makes them lay 70 s off TfL's timetable, with it 17. -/
def PULL_AWAY_S : Float := 30

/-- The seconds a ride usually takes for the way. -/
def Way.usual (w : Way) : Float :=
  (StationChain.rideLaw w.line (some w.calls.toUInt64.toNat) w.pathM).1 * S_PER_MIN + PULL_AWAY_S

/-- When he left, `left` by the fixes: underground the phone goes on showing the station,
    so where no train makes the way in the time he left as long before he arrived as the
    ride usually takes, no further than `limit`. -/
def leftInTime (w : Way) (limit left arrived : Int) : Int :=
  if Float.ofInt (arrived - left) ≥ w.least then left
  else max limit (min left (arrived - w.usual.toInt64.toInt))

/-- When each ride among the day's segments left and arrived, where a walk or a
    stay stands beside it: the decode's `leftTs` and `arrivedTs`. `stateAt` is a
    minute's decoded state, `wayOf` a named ride's way. -/
def times (c : Assemble.ModelContext) (segs : Array HsmmSegments.Segment)
    (stateAt : Int → Option Emissions.State)
    (wayOf : HsmmSegments.Segment → Option Way := fun _ => none) : Array (Option Int × Option Int) :=
  let fixes : Array ReportedFix := c.obs.foldl (fun acc o => acc ++ o.reported.toArray) #[]
  let foot := footLaw c
  let onFoot := fun (s : HsmmSegments.Segment) => s.mode == "walking" || s.mode == "stationary"
  segs.mapIdx fun i s =>
    match (if s.mode == "train" || s.mode == "driving" then stateAt s.startTs else none) with
    | none => (none, none)
    | some st =>
      let before := (if i == 0 then none else segs[i - 1]?).bind fun p =>
        if p.endTs == s.startTs && onFoot p then
          -- A second past the middle: a walk between two rides keeps one.
          some { minute := s.startTs, limit := s.startTs - (s.startTs - p.startTs - 1) / 2 }
        else none
      let after := (segs[i + 1]?).bind fun n =>
        if n.startTs == s.endTs && onFoot n then
          some { minute := s.endTs, limit := s.endTs + (n.endTs - s.endTs) / 2 }
        else none
      let (left, arrived) := edges (lawOf c st) foot fixes s.startTs s.endTs before after
      let left := match before, wayOf s with
        | some b, some w => leftInTime w b.limit left arrived
        | _, _ => left
      (before.map fun _ => left, after.map fun _ => arrived)

/-! ## Guards -/

-- A train's pair speaks for it from 12 km/h, standing still against it.
private def rides : PairLaw := fun v _ => if v > 12 then 0 else -2
private def walks : PairLaw := fun v _ => if v > 12 then -6 else 0
private def fix (ts : Int) (m : Float) : ReportedFix := { ts, lat := 51.5 + m / 111195, lon := -0.1, accuracyM := some 10 }
-- A platform till 60, a hop of 900 m by 140, half a minute there, 600 m by 215,
-- then out on foot.
private def hops : Array ReportedFix :=
  #[fix 0 0, fix 20 0, fix 40 0, fix 60 0, fix 140 900, fix 155 900, fix 170 900, fix 215 1500, fix 230 1505, fix 245 1512, fix 260 1520]
private def side (m l : Int) : Option Side := some ⟨m, l⟩
-- The stop on the way ends nothing: he left after 60 and was there at 215.
#guard edges rides walks hops 120 180 (side 120 60) (side 180 300) == (92, 215)
-- Nor do a one-minute ride's two ends cross.
#guard let (s, e) := edges rides walks hops 120 180 (side 120 60) (side 180 300); s < e
-- In the dark the decoder's minutes stand, as far as the way leaves room.
private def dark : Array ReportedFix := #[fix 0 0, fix 60 0, fix 420 3000, fix 435 3000]
#guard edges rides walks dark 120 300 (side 120 0) (side 300 500) == (120, 300)
-- Three kilometres take two minutes, so he left at 288; a minute from 360 is 300.
#guard edges rides walks dark 360 420 (side 360 100) (side 420 500) == (300, 420)
-- An end stays before the middle of its neighbour, and a side without one keeps its minute.
#guard (edges rides walks hops 120 180 (side 120 60) (side 180 190)).2 ≤ 190
#guard edges rides walks hops 60 180 none (side 180 300) == (60, 215)
#guard edges rides walks #[] 60 120 (side 60 0) (side 120 300) == (60, 120)
-- Two stops of 1.5 km in 71 s no train makes: he left three minutes before he arrived,
-- but not before the middle of the wait. A ride in time stays.
private def twoStops : Way := ⟨"Metropolitan Line", 1500, 1⟩
#guard let t := leftInTime twoStops 0 1000 1071; 850 < t && t < 900
#guard leftInTime twoStops 940 1000 1071 == 940
#guard leftInTime twoStops 0 1000 1180 == 1000

end Verified.Hsmm.RideEdges
