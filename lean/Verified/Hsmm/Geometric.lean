import Verified.Hsmm.Emissions
/-!
# Geometric feasibility

What the fixes around a dark minute say about the state holding it, as
likelihoods: the gap term (whatever holds the minute covered the gap) and the
place term (a stay at a known place was reachable from the fixes either side).
Both read the modes' own speed distributions and the measured fix noise; the
fixes and `obs.ts` are passed in, and `placeCoord` is the resolved centroid for
`s.placeId`. UNPROVEN, pinned by the `#guard`s.
-/

namespace Verified.Hsmm.Geometric

open Verified.Hsmm.FloatScore (haversineMeters)
open Verified.Hsmm.Emissions (Mode State ModePrior modePriors)

structure GpsFix where
  ts : Float
  lat : Float
  lon : Float

/-! ## The gap term

The fixes bracketing a dark gap moved `d` metres in `dt` seconds, so the state
holding a minute in it must have covered that line. The term is the
probability it could: the mode's speed distribution (`ModePrior.speedMean` /
`speedStd`), truncated at zero, over `dt`, widened by both fixes' noise,
surviving `d`, mixed with an outlier tail that falls off with the distance an
outlier would explain.

The log-likelihood is shared over the gap's dark minutes. No gap-length
cutoff, per-mode ceiling or clamp: fix noise dominates short gaps, the speed
spread long ones. -/

/-! Measured on the decoder corpus's fixes, each against the midpoint of
neighbours that agree with each other: 99% lie within 31 m (a per-axis σ of
10 m), one in a thousand beyond 100 m, the excess past that falling off with a
scale of about 70 m, and none beyond 500 m. -/

/-- The per-axis noise of a fix. -/
def GPS_NOISE_M : Float := 10
/-- The chance a fix is an outlier. -/
def GAP_OUTLIER_P : Float := 1e-3
/-- How fast the outlier chance falls with the distance it must explain. -/
def GAP_OUTLIER_SCALE_M : Float := 70
/-- The share of gaps with a fix as far off as its reported accuracy allows, and that
    spread (per axis, squared) in units of the accuracy's square: the widest part of the
    fix noise fitted on the confirmed stays. Indoors a coarse fix 150 m off is the phone's,
    not a way he went. -/
def GAP_COARSE_P : Float := 0.3
def GAP_COARSE_VAR : Float := 0.34

/-- `log erfc x` for `x ≥ 0`: the Chebyshev fit of Numerical Recipes (`erfcc`),
    fractional error below `1.2e-7`, stable deep in the tail. -/
def logErfc (x : Float) : Float :=
  let t := 1 / (1 + 0.5 * x)
  Float.log t + (0 - x * x - 1.26551223 + t * (1.00002368 + t * (0.37409196 + t * (0.09678418
    + t * (-0.18628806 + t * (0.27886807 + t * (-1.13520398 + t * (1.48851587
    + t * (-0.82215223 + t * 0.17087277)))))))))

private def HALF : Float := 0.5
private def LOG_HALF : Float := Float.log 0.5
private def SQRT_2 : Float := Float.sqrt 2

/-- `log Φ z`, the standard normal CDF. -/
def logPhi (z : Float) : Float :=
  if z <= 0 then LOG_HALF + logErfc (0 - z / SQRT_2)
  else Float.log (1 - HALF * Float.exp (logErfc (z / SQRT_2)))

/-- log P(a mode with prior `pr` covers `d` metres in `dt` seconds), `acc2` the squared
    accuracies the two fixes report, together. -/
def gapLogLikelihood (pr : ModePrior) (d dt : Float) (acc2 : Float := 0) : Float :=
  let mu := pr.speedMean / 3.6 * dt
  let sdMove := pr.speedStd / 3.6 * dt
  let survive := fun (noise : Float) =>
    let sd := Float.sqrt (sdMove * sdMove + noise)
    Float.exp (logPhi ((mu - d) / sd) - logPhi (mu / sd))
  let noise := 2 * GPS_NOISE_M * GPS_NOISE_M
  let survives := if acc2 ≤ 0 then survive noise
    else (1 - GAP_COARSE_P) * survive noise + GAP_COARSE_P * survive (noise + GAP_COARSE_VAR * acc2)
  let excess := max 0 (d - mu)
  Float.log (GAP_OUTLIER_P * Float.exp (0 - excess / GAP_OUTLIER_SCALE_M)
    + (1 - GAP_OUTLIER_P) * survives)

/-- This dark minute's share of its gap's log-likelihood under `s`; `acc2` as in
    `gapLogLikelihood`. -/
def gapTerm (s : State) (hasFix : Bool) (prevFix nextFix : Option GpsFix)
    (priors : Mode → ModePrior := modePriors) (acc2 : Float := 0) : Float :=
  if hasFix then 0.0
  else match prevFix, nextFix with
    | some p, some n =>
      let dt := n.ts - p.ts
      let dark := Float.round (dt / 60) - 1
      if dark < 1 then 0.0
      else gapLogLikelihood (Verified.Hsmm.Emissions.priorOf priors s) (haversineMeters p.lat p.lon n.lat n.lon) dt acc2 / dark
    | _, _ => 0.0

/-! ## The place term

A stay at a known place in a dark minute: the day reached the place from the
previous fix and the next fix from the place in the time available. Each leg
takes the best mode's survival (the travel minutes pay for which mode); the two
multiply. Ground modes only: with planes a far-away Home is reachable overnight
with no flight decoded. -/

private def TRAVEL_MODES : Array Mode := #[.walking, .cycling, .driving, .train]

/-- log P(the best travel mode covers `d` metres in `dt` seconds); `0` for `dt ≤ 0`. -/
def reachLogLikelihood (priors : Mode → ModePrior) (d dt : Float) : Float :=
  if dt <= 0 then 0.0
  else TRAVEL_MODES.foldl (fun best m => max best (gapLogLikelihood (priors m) d dt))
    (max (gapLogLikelihood (priors .walking) d dt)
      (gapLogLikelihood (Verified.Hsmm.Emissions.mainlinePrior priors) d dt))

def geometricFeasibility (s : State) (obsTs : Float) (prevFix nextFix : Option GpsFix)
    (placeCoord : Option (Float × Float)) (priors : Mode → ModePrior := modePriors) : Float :=
  if s.mode != .stationary || s.placeId.isNone then 0.0
  else match placeCoord with
    | none => 0.0
    | some (plat, plon) =>
      let leg (f : Option GpsFix) (dt : GpsFix → Float) := match f with
        | some f => reachLogLikelihood priors (haversineMeters f.lat f.lon plat plon) (dt f)
        | none => 0.0
      leg prevFix (fun f => obsTs - f.ts) + leg nextFix (fun f => f.ts - obsTs)

#guard Float.abs (logPhi 0 - Float.log 0.5) < 1e-6
#guard Float.abs (logPhi (-5) - Float.log 2.866515718791939e-7) < 1e-6
#guard Float.abs (logPhi 1.5 - Float.log 0.9331927987311419) < 1e-6
-- 2.0 km in two minutes, one dark minute: a walk cannot, and no outlier
-- explains 1.8 km; a train can, and pays a few hundredths a minute.
#guard gapTerm ⟨.walking, none, none⟩ false (some ⟨0, 51.5226, -0.1571⟩) (some ⟨120, 51.5067, -0.1428⟩) < -25
-- A walk 150 m ahead of its pace is an outlier's reach.
#guard gapTerm ⟨.walking, none, none⟩ false (some ⟨0, 51.5000, -0.10⟩) (some ⟨120, 51.5028, -0.10⟩) > -12
#guard gapTerm ⟨.train, none, some "Jubilee Line"⟩ false (some ⟨0, 51.5226, -0.1571⟩) (some ⟨300, 51.5067, -0.1428⟩) > -0.05
-- Five minutes, four dark: each pays a quarter of the gap.
#guard Float.abs (4 * gapTerm ⟨.walking, none, none⟩ false (some ⟨0, 51.5226, -0.1571⟩) (some ⟨300, 51.5067, -0.1428⟩)
  - gapLogLikelihood (modePriors .walking) (haversineMeters 51.5226 (-0.1571) 51.5067 (-0.1428)) 300) < 1e-9
-- A stay, placed or not, is held to the same gap.
#guard gapTerm ⟨.stationary, some 5, none⟩ false (some ⟨0, 51.5226, -0.1571⟩) (some ⟨300, 51.5067, -0.1428⟩) < -1.5
-- A stay that did not move pays nothing; a walk at its own pace pays little.
#guard gapTerm ⟨.stationary, none, none⟩ false (some ⟨0, 51.5, -0.1⟩) (some ⟨300, 51.5, -0.1⟩) == 0
#guard gapTerm ⟨.walking, none, none⟩ false (some ⟨0, 51.5000, -0.10⟩) (some ⟨600, 51.5060, -0.10⟩) > -0.1
-- A jump of 150 m between fixes good to 11 and 115 m may be the phone's; between sharp
-- ones a stay cannot make it.
private def fitted : Mode → ModePrior := fun m => { modePriors m with speedMean := 0.16, speedStd := 1 }
#guard gapTerm ⟨.stationary, none, none⟩ false (some ⟨0, 51.5, -0.1⟩) (some ⟨120, 51.50135, -0.1⟩) fitted (11 * 11 + 115 * 115)
  > gapTerm ⟨.stationary, none, none⟩ false (some ⟨0, 51.5, -0.1⟩) (some ⟨120, 51.50135, -0.1⟩) fitted (11 * 11 + 11 * 11) + 3
-- A minute with a fix, or a gap with no dark minute, asserts nothing.
#guard gapTerm ⟨.walking, none, none⟩ true (some ⟨0, 51.5226, -0.1571⟩) (some ⟨300, 51.5067, -0.1428⟩) == 0
#guard gapTerm ⟨.walking, none, none⟩ false (some ⟨0, 51.5226, -0.1571⟩) (some ⟨60, 51.5067, -0.1428⟩) == 0

private def fx (ts lat lon : Float) : GpsFix := ⟨ts, lat, lon⟩
private def stt (m : Mode) (pid : Option Int) : State := ⟨m, pid, none⟩
private def home : Option (Float × Float) := some (51.55, 2.22)

-- 17 km in three minutes (340 km/h) to reach the place: only the far tail of
-- the mainline's speeds.
#guard geometricFeasibility (stt .stationary (some 5)) 1180 (some (fx 1000 51.53 2.39)) none home < -4
-- Four minutes after a fix 15 m away: reachable on foot.
#guard geometricFeasibility (stt .stationary (some 5)) 1240 (some (fx 1000 51.5501 2.2198)) none home > -0.01
-- An hour after a fix 12 km away: reachable.
#guard geometricFeasibility (stt .stationary (some 5)) 4600 (some (fx 1000 51.53 2.39)) none home > -0.5
-- Only a stay at a known place is this term's; a minute with its own fix asserts nothing.
#guard geometricFeasibility (stt .walking none) 1180 (some (fx 1000 51.53 2.39)) none home == 0
#guard geometricFeasibility (stt .stationary (some 9)) 1180 (some (fx 1000 51.53 2.39)) none none == 0
#guard geometricFeasibility (stt .stationary (some 5)) 1000 (some (fx 1000 51.53 2.39)) none home == 0
-- Both legs count: the way back out costs too.
#guard geometricFeasibility (stt .stationary (some 5)) 1180 (some (fx 1000 51.53 2.39)) (some (fx 1300 51.60 2.20)) home
  < geometricFeasibility (stt .stationary (some 5)) 1180 (some (fx 1000 51.53 2.39)) none home

end Verified.Hsmm.Geometric
