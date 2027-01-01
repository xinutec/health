import Verified.Hsmm.Observation
import Verified.Hsmm.FloatScore
import Verified.Geo.GpsQuality

/-!
# A way nobody makes on foot

Two fixes in a row can lie so far apart that nobody runs from the one to the other in the
time between them: a vehicle carried him, and no walk holds both. A stray fix leaps too, and
the next ones are back: a leap counts where the fixes either side of it keep to their own end.
A phone that lost its way repeats its last place while he walks on: that time counts too.
And one that comes out of a tunnel late shows the last station while he walks at the next:
there the leap was the train's (`JourneyBuild.laggedOf`).

Without this a minute at train speed cost a walk as much as one a little too brisk, and a ride
that lost its last stop to steps aboard, or stood unseen between two stations of one evening,
read as a walk of a kilometre in half a minute.
-/

namespace Verified.Hsmm.Leap

open Verified.Hsmm.Observation (ObsRow ReportedFix)

/-- Nobody has run 100, 150 or 200 m faster than this on average (m/s), nor any longer way. -/
def FASTEST_MS : Float := 10.5

/-- A brisk walk (m/s). -/
def AFOOT_MS : Float := 2

/-- So many fixes either side keep to their own end. In his record a vehicle's leap has five
of them and more, a stray fix's two at most. -/
def KEPT : Nat := 3

/-- What a change of trains pays for a leap to its own station: in 2 of 129 he had walked a
whole minute there before the phone left the station before. -/
def LAGS : Float := -4.2

/-- What a fix that names no accuracy is granted (m). -/
def ACCURACY_M : Float := 30

def wayM (a b : ReportedFix) : Float := FloatScore.haversineMeters a.lat a.lon b.lat b.lon

/-- Since when the phone had shown the very place of fix `i`. -/
def shownSince (fixes : Array (Nat × ReportedFix)) (i : Nat) : Int :=
  match fixes[i]? with
  | none => 0
  | some (_, a) => ((List.range i).reverse.takeWhile fun k =>
      fixes[k]?.any fun (_, x) => wayM x a ≤ Geo.GpsQuality.FROZEN_RADIUS_M).foldl
        (fun since k => (fixes[k]?.map (·.2.ts)).getD since) a.ts

/-- Whether nobody runs from fix `i` to the next one in the time, however their accuracies lie,
nor after walking on while the phone showed the one. -/
def tooFast (fixes : Array (Nat × ReportedFix)) (i : Nat) : Bool := (do
  let (_, a) ← fixes[i]?
  let (_, b) ← fixes[i + 1]?
  let wayM := wayM a b - a.accuracyM.getD ACCURACY_M - b.accuracyM.getD ACCURACY_M
  let runM := FASTEST_MS * Float.ofInt (b.ts - a.ts)
  return wayM > runM && wayM > runM + AFOOT_MS * Float.ofInt (a.ts - shownSince fixes i)) |>.getD false

/-- Whether the fixes before `i` are nearer to it than to the next one, and those after that
one nearer to it. -/
def keeps (fixes : Array (Nat × ReportedFix)) (i : Nat) : Bool :=
  (List.range KEPT).all fun k => i > k && ((do
    let (_, a) ← fixes[i]?
    let (_, b) ← fixes[i + 1]?
    let (_, before) ← fixes[i - (k + 1)]?
    let (_, after) ← fixes[i + 2 + k]?
    return wayM before a < wayM before b && wayM after b < wayM after a) |>.getD false)

/-- The minutes no walk goes on into: a leap ends in it, from a fix of its own or of the minute
before. Over a longer silence the gap's law speaks (`Geometric.gapLogLikelihood`). -/
def into (obs : Array ObsRow) : Array Bool :=
  let fixes := (obs.zipIdx.map fun (o, t) => (o.reported.map (t, ·)).toArray).flatten
  (List.range (fixes.size - 1)).foldl (fun out i => match fixes[i]?, fixes[i + 1]? with
    | some (s, _), some (t, _) => if t ≤ s + 1 && tooFast fixes i && keeps fixes i then out.set! t true else out
    | _, _ => out) (Array.replicate obs.size false)

/-! ## Guards -/

/-- Minutes of two fixes each, 20 s apart, so many metres north. -/
private def minutes (north : List (Float × Float)) : Array ObsRow :=
  (north.zipIdx.map fun ((p, q), t) => { (default : ObsRow) with
    reported := [(p, 0), (q, 20)].map fun (m, s) => ⟨t * 60 + s, 51.5 + m / 111320, 0, some 20⟩ }).toArray

-- 840 m from one minute to the next, and there he stays.
#guard into (minutes [(0, 10), (20, 30), (870, 880), (890, 900)]) == #[false, false, true, false]
-- The same within a minute.
#guard into (minutes [(0, 10), (20, 30), (40, 880), (890, 900), (910, 920)]) == #[false, false, true, false, false]
-- A stray fix is back with the next, and one of two fixes with the one after them.
#guard into (minutes [(0, 10), (20, 30), (870, 40), (50, 60), (70, 80)]) == #[false, false, false, false, false]
#guard into (minutes [(0, 10), (20, 30), (870, 880), (50, 60), (70, 80)]) == #[false, false, false, false, false]
-- A walk is none, nor the fastest run, nor what two coarse fixes may hide.
#guard into (minutes [(0, 30), (80, 110), (160, 190), (240, 270)]) == #[false, false, false, false]
#guard into (minutes [(0, 10), (20, 30), (440, 450), (460, 470)]) == #[false, false, false, false]
-- Ten minutes at the very same place, and then 900 m on: he walked, and the phone did not
-- look; 3 km on he did not.
#guard into (minutes ((List.replicate 10 (0, 0)) ++ [(900, 920), (940, 960)])) == Array.replicate 12 false
#guard (into (minutes ((List.replicate 10 (0, 0)) ++ [(3000, 3020), (3040, 3060)])))[10]? == some true
-- At the day's end nothing shows yet that it stays.
#guard into (minutes [(0, 10), (20, 30), (870, 880)]) == #[false, false, false]
#guard into #[] == #[]

end Verified.Hsmm.Leap
