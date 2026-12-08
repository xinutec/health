import Verified.Hsmm.Emissions
import Verified.FloatConst
/-!
# Duration log-probabilities

Per-mode segment-duration model in Lean `Float`: a Gamma log-pdf evaluated via
a Lanczos `log Γ` (with the `z < 0.5` reflection), and the per-mode
physical-floor override. UNPROVEN; pinned bit-for-bit by the `#guard`s on
`logDurationProb`.
-/

namespace Verified.Hsmm.Duration

open Verified.Hsmm.Emissions (Mode)

/-- `HARD_FLOOR_LOG_PROB`: what a segment shorter than `minDurationByMode`
    scores. A hand number standing in for a term: at the fitted one-minute
    shares a stepped minute inside a stay becomes a one-minute walk, so the
    floor masks the stay's inside, not a duration fact. -/
def HARD_FLOOR_LOG_PROB : Float := -10

/-- `DEFAULT_MIN_DURATION_BY_MODE` (minutes). -/
def minDurationByMode : Mode → Float
  | .stationary => 2
  | .walking    => 2
  | .cycling    => 2
  | .driving    => 2
  | .train      => 2
  | .plane      => 30
  | .unknown    => 1

structure GammaFit where
  alpha : Float
  beta : Float
  sampleCount : Nat

open Verified.FloatConst (pi)

/-- `LANCZOS_C` (g = 7). -/
def lanczosC : Array Float :=
  #[0.99999999999980993, 676.5203681218851, -1259.1392167224028, 771.32342877765313,
    -176.61502916214059, 12.507343278686905, -0.13857109526572012, 9.9843695780195716e-6,
    1.5056327351493116e-7]

/-- Lanczos approximation to `log Γ(z)` for `z ≥ 0.5`. -/
def logGammaLanczos (z : Float) : Float :=
  let zm1 := z - 1
  -- `c₀ + Σ_(i=1..8) cᵢ / (z - 1 + i)`, walking the table once, in place.
  let x := Id.run do
    let mut acc := lanczosC[0]!
    for i in [1:lanczosC.size] do
      acc := acc + lanczosC[i]! / (zm1 + Verified.FloatConst.natToFloat i)
    return acc
  let t := zm1 + 7 + 0.5
  0.5 * Float.log (2 * pi) + (zm1 + 0.5) * Float.log t - t + Float.log x

/-- `log Γ(z)` with the `z < 0.5` reflection `Γ(z)Γ(1−z) = π / sin(πz)`. -/
def logGamma (z : Float) : Float :=
  if z < 0.5 then Float.log (pi / Float.sin (pi * z)) - logGammaLanczos (1 - z)
  else logGammaLanczos z

/-- Log Gamma pdf: `α log β − log Γ(α) + (α−1) log d − β d`. -/
def logGammaPdf (d alpha beta : Float) : Float :=
  if alpha <= 0 || beta <= 0 || d <= 0 then HARD_FLOOR_LOG_PROB
  else alpha * Float.log beta - logGamma alpha + (alpha - 1) * Float.log d - beta * d

/-- Duration log-probability, with `floorLog` below `minDuration`: the hand
    floor, or a mode's fitted log-share of narrated rows a minute long. -/
def logDurationProbWith (d : Float) (fit : GammaFit) (minDuration floorLog : Float) : Float :=
  if d < minDuration then floorLog
  else if d <= 0 then HARD_FLOOR_LOG_PROB
  else logGammaPdf d fit.alpha fit.beta

/-- Duration log-probability, with the physical floor below `minDuration`. -/
def logDurationProb (d : Float) (fit : GammaFit) (minDuration : Float) : Float :=
  logDurationProbWith d fit minDuration HARD_FLOOR_LOG_PROB

/-- Terms of the incomplete gamma's series and steps of its continued
    fraction: a fixed count, so a value is the same on every machine. -/
def GAMMA_Q_STEPS : Nat := 200
/-- The continued fraction's guard against a zero denominator. -/
def GAMMA_Q_TINY : Float := 1e-300
/-- `1`, once: a literal in a branch is converted on every call. -/
def GAMMA_Q_ONE : Float := 1

/-- `log Q(a, x)`, the regularised upper incomplete gamma: the log-probability
    that a Gamma(`a`, 1) exceeds `x`. The series below `a + 1`, Lentz's
    continued fraction from there on. -/
def logGammaQ (a x : Float) : Float :=
  if a <= 0 then HARD_FLOOR_LOG_PROB
  else if x <= 0 then 0
  else if x < a + 1 then
    -- `P = xᵃ e⁻ˣ / Γ(a + 1) · Σ xⁿ / ((a + 1) … (a + n))`.
    let sum := ((List.range GAMMA_Q_STEPS).foldl (fun (acc : Float × Float) n =>
      let term := acc.2 * x / (a + Verified.FloatConst.natToFloat (n + 1))
      (acc.1 + term, term)) (GAMMA_Q_ONE, GAMMA_Q_ONE)).1
    let logP := a * Float.log x - x - logGamma (a + 1) + Float.log sum
    Float.log (1 - Float.exp logP)
  else
    let tiny := GAMMA_Q_TINY
    let b0 := x + 1 - a
    let h := ((List.range GAMMA_Q_STEPS).foldl (fun (st : Float × Float × Float × Float) n =>
      let (b, c, d, h) := st
      let i := Verified.FloatConst.natToFloat (n + 1)
      let an := -i * (i - a)
      let b := b + 2
      let d := an * d + b
      let d := if d.abs < tiny then tiny else d
      let c := b + an / c
      let c := if c.abs < tiny then tiny else c
      let d := 1 / d
      (b, c, d, h * (d * c))) (b0, 1 / tiny, 1 / b0, 1 / b0)).2.2.2
    a * Float.log x - x - logGamma a + Float.log h

/-- The log-probability that a segment still under way lasts `d` minutes or
    more: what an open segment is scored by, where one that ended is scored by
    the density at its length. `d` stands for the minute around it, so the
    tail starts half a minute before. Below `minDuration` the floor, as for
    one that ended: it stands for a term that is no fact about durations. -/
def logDurationOpenWith (d : Float) (fit : GammaFit) (minDuration floorLog : Float) : Float :=
  if d < minDuration then floorLog
  else if fit.alpha <= 0 || fit.beta <= 0 then HARD_FLOOR_LOG_PROB
  else logGammaQ fit.alpha (fit.beta * (d - 0.5))

-- `logDurationProb`'s reference values:
private def gf (a b : Float) : GammaFit := ⟨a, b, 10⟩
#guard logDurationProb 30 (gf 4 0.13333333333333333) 2 == -3.6477794064106472
#guard logDurationProb 1 (gf 4 0.1333) 2 == -10
#guard logDurationProb 10 (gf 1.5 0.1) 2 == -3.1818028553588005
#guard logDurationProb 45 (gf 5 0.11) 30 == -3.937778437215269
#guard logDurationProb 10 (gf 0.3 0.1) 2 == -4.398383087812121   -- exercises z<0.5 reflection

-- `logGammaQ` against its closed forms (`Q(1, x) = e⁻ˣ`, `Q(2, x) = e⁻ˣ (1 + x)`)
-- and reference values on both branches.
private def near (a b : Float) : Bool := (a - b).abs < 1e-9
#guard near (logGammaQ 1 2) (-2)
#guard near (logGammaQ 2 3) (-1.6137056388801092)
#guard near (logGammaQ 0.7436 1.13715) (-1.5154546559494837)
#guard near (logGammaQ 0.0404 0.000625) (-1.4219216883276438)
#guard near (logGammaQ 1.963 0.410675) (-0.07150797525634627)
#guard near (logGammaQ 3.8517 5.31164) (-1.596701456226418)
#guard near (logGammaQ 1.963 9.774065) (-7.469824585227989)
-- A long stay still under way is far likelier than one that ended this minute.
#guard logDurationOpenWith 200 (gf 0.7436 0.0057) 2 HARD_FLOOR_LOG_PROB
  > logDurationProb 200 (gf 0.7436 0.0057) 2 + 5
#guard logDurationOpenWith 1 (gf 0.7436 0.0057) 2 HARD_FLOOR_LOG_PROB == HARD_FLOOR_LOG_PROB

end Verified.Hsmm.Duration
