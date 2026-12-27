/-!
# A train's stops, as a likelihood

The slowest stretch between two fixes at a station a train passes says whether it
called (`StationStops`). One mixture, standing (exponential on speed) or running
(normal), with a share for the lines that call there and one for the others. By
likelihood on 844 passes of the narrated rides; the stands where a line runs
through are nearly all at one station, where its trains are held at a signal.
-/

namespace Verified.Hsmm.StopCalls

/-- The share of calls, and of a line's stations it runs through, that show a stand. -/
def STANDS_CALLING : Float := 0.958
def STANDS_THROUGH : Float := 0.017
/-- A stand's speed: exponential, its rate per km/h. -/
def STAND_RATE : Float := 0.425
/-- A running train's speed (km/h) and its spread. -/
def RUN_KMH : Float := 72.5
def RUN_SD_KMH : Float := 18.8

/-- `½ log 2π`. -/
def HALF_LOG_TWO_PI : Float := 0.9189385332046727
def HALF : Float := 0.5
def ONE : Float := 1

/-- `log` of the mixture's density at `v` km/h with standing share `share`. -/
def logMix (share v : Float) : Float :=
  let z := (v - RUN_KMH) / RUN_SD_KMH
  -- log(share·e^a + (1−share)·e^b), from the larger term.
  let a := Float.log share + Float.log STAND_RATE - STAND_RATE * v
  let b := Float.log (ONE - share) - HALF_LOG_TWO_PI - Float.log RUN_SD_KMH - HALF * z * z
  let m := if a > b then a else b
  m + Float.log (Float.exp (a - m) + Float.exp (b - m))

/-- What a train pays at a pass of `v` km/h that calls there, and one that runs
    through: how much less likely that makes the speed than the other does, nothing
    where it explains it as well. -/
def calling (v : Float) : Float := min 0 (logMix STANDS_CALLING v - logMix STANDS_THROUGH v)
def through (v : Float) : Float := min 0 (logMix STANDS_THROUGH v - logMix STANDS_CALLING v)
/-- One of which nothing is known calls at every other station. -/
def unsaid (v : Float) : Float := Float.log (HALF * Float.exp (calling v) + HALF * Float.exp (through v))

-- A stand is a call's, a run through as surely none; in between, the speed of a train
-- that brakes says less.
#guard calling 0 == 0 && through 0 < -3.9 && calling 70 < -3 && through 70 == 0
#guard calling 22 > -3 && through 22 > -3
#guard unsaid 0 < -0.6 && unsaid 0 > -0.7

end Verified.Hsmm.StopCalls
