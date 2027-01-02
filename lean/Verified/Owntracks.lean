import Verified.Hsmm.FloatScore
/-!
# Telling a phone how hard to look for itself

The Owntracks app posts each fix here on its way to PhoneTrack, and the response
carries a config patch: on every fix this trades battery against timeline
fidelity.

It never demotes: a missing journey is a hole in the record, a flat battery is
not, and standstill-gated demotion lost walks. The user sets Move mode by hand;
this picks the interval inside it and escalates a phone in Significant.

## The cascade, in priority order

1. High speed wins everywhere: one fix above the transit threshold escalates.
2. Significant → Move on any evidence of motion (only from Significant). With
   no evidence the answer is still a Move profile.
3. Refinement inside Move, once the trajectory tells walking from a bus.
4. Night: between `NIGHT_START_H` and `NIGHT_END_H` a still phone locates
   hourly, still in Move, so a night walk escalates at the next fix. It spares
   data, not battery.

Pure and total. UNPROVEN but for what the owner is told of the phone: that one missed fix is
no silence (`not_silent`), and that each trouble is told once (`told_once`) and taken back
only on a sign that it is over (`taken_back_on_a_sign`). The guards pin the thresholds and the
night window.
-/
namespace Verified.Owntracks

open Verified.Hsmm.FloatScore (haversineMeters)

def WALKING_MIN_KMH : Float := 2
def WALKING_MAX_KMH : Float := 8
/-- Net displacement over path length. Below this the trace is wandering, which
is a stationary phone's GPS noise rather than someone walking somewhere. -/
def WALKING_MIN_STRAIGHTNESS : Float := 0.5
def TRANSIT_KMH : Float := 30
def TRANSIT_FAST_KMH : Float := 80

/-- Trajectory needed before in-Move refinement engages. A short burst right
after escalation cannot support a confident profile. -/
def MIN_HISTORY_SPAN_FOR_REFINE_SEC : Float := 120

/-- In Significant mode Android schedules a fix roughly every 15 minutes and
emits extras when its motion sensor fires. Two fixes closer together than this
therefore mean motion, without any speed being reported. -/
def SIGNIFICANT_MODE_MOTION_GAP_SEC : Float := 300

/-- A motion regime inside Move mode: how often to locate. `none` is "no
opinion". There is no stationary profile: the backend never demotes. -/
inductive Profile where
  | transitFast
  | transit
  | walking
  /-- Not moving, at night: once an hour. -/
  | night
  deriving Repr, BEq, DecidableEq

/-- The wire name. These strings are the interface to the host. -/
def Profile.name : Profile → String
  | .transitFast => "transit-fast"
  | .transit => "transit"
  | .walking => "walking"
  | .night => "night"

/-- Local hours in which a still phone locates hourly: 23:00 up to 06:00. It ends
    early because the last hourly fix can land an hour later, and the day's
    cadence must be back before the first trip out. -/
def NIGHT_START_H : Int := 23
def NIGHT_END_H : Int := 6

def isNightHour (h : Int) : Bool := h ≥ NIGHT_START_H || h < NIGHT_END_H

/-- One retained fix. -/
structure Fix where
  ts : Int
  lat : Float
  lon : Float
  vel : Option Float := none
  trigger : Option String := none
  monitoringMode : Option Int := none
  deriving Inhabited, Repr

/-- What the predicates read. Every numeric signal is 0 when there is too little
data; `historySpanSec` is what says whether that 0 means anything. -/
structure Signals where
  reportedVelKmh : Float := 0
  computedVelKmh : Float := 0
  gapSinceLastFixSec : Float := 0
  effectiveSpeedKmh : Float := 0
  straightness : Float := 0
  historySpanSec : Float := 0
  trigger : Option String := none
  monitoringMode : Option Int := none
  /-- The hour of the day where the phone is, 0–23 local; `none` when the host
      could not resolve a zone, which reads as daytime. -/
  localHour : Option Int := none
  deriving Inhabited, Repr

private def pathDistanceM (history : List Fix) : Float :=
  match history with
  | [] => 0
  | first :: rest =>
    (rest.foldl (fun (acc, prev) f =>
      (acc + haversineMeters prev.lat prev.lon f.lat f.lon, f)) (0.0, first)).1

private def netDisplacementM (history : List Fix) : Float :=
  match history, history.getLast? with
  | first :: _ :: _, some last => haversineMeters first.lat first.lon last.lat last.lon
  | _, _ => 0

/-- Path distance over elapsed time. -/
def effectiveSpeedKmh (history : List Fix) : Float :=
  match history, history.getLast? with
  | first :: _ :: _, some last =>
    let dt := Float.ofInt (last.ts - first.ts)
    if dt ≤ 0 then 0 else (pathDistanceM history / dt) * 3.6
  | _, _ => 0

/-- Net displacement over path length, 0..1. -/
def straightnessRatio (history : List Fix) : Float :=
  match history with
  | _ :: _ :: _ =>
    let path := pathDistanceM history
    if path == 0 then 0 else netDisplacementM history / path
  | _ => 0

/-- Seconds covered by the history. -/
def historySpanSec (history : List Fix) : Float :=
  match history, history.getLast? with
  | first :: _ :: _, some last => Float.ofInt (last.ts - first.ts)
  | _, _ => 0

/-- Reduce a history to the signals the cascade consumes. -/
def computeSignals (history : List Fix) : Signals :=
  match history.getLast?, history.dropLast.getLast? with
  | none, _ => {}
  | some last, none =>
    -- One fix: the reported velocity is all there is. Every derived signal
    -- stays 0, and `historySpanSec = 0` is what stops a predicate trusting them.
    { reportedVelKmh := last.vel.getD 0
      trigger := last.trigger
      monitoringMode := last.monitoringMode }
  | some last, some prev =>
    let gap := Float.ofInt (last.ts - prev.ts)
    let distM := haversineMeters prev.lat prev.lon last.lat last.lon
    { reportedVelKmh := last.vel.getD 0
      -- Computed from displacement, so a missing `vel` field — which is
      -- common in Significant mode — does not read as "not moving".
      computedVelKmh := if gap > 0 then (distM / gap) * 3.6 else 0
      gapSinceLastFixSec := gap
      effectiveSpeedKmh := effectiveSpeedKmh history
      straightness := straightnessRatio history
      historySpanSec := historySpanSec history
      trigger := last.trigger
      monitoringMode := last.monitoringMode }

/-- Is the phone in Significant mode? Its own `m` field wins over what we last
pushed. Without it, a device we decided for has Move, an unseen one may be in
anything. -/
def isPhoneInSignificant (monitoringMode : Option Int) (prev : Option Profile) : Bool :=
  match monitoringMode with
  | some 1 => true
  | some 2 => false
  | _ => prev == none

/-- Predicate 1: a single fast reading escalates immediately, on the max of
reported and computed speed, so a phone omitting `vel` still escalates. -/
def escalateOnHighSpeed (s : Signals) : Option Profile :=
  let speed := max s.reportedVelKmh s.computedVelKmh
  if speed > TRANSIT_FAST_KMH then some .transitFast
  else if speed > TRANSIT_KMH then some .transit
  else none

/-- The refinement shared by predicates 2 and 3: what the trajectory says. -/
private def refineFromTrajectory (s : Signals) : Option Profile :=
  if s.effectiveSpeedKmh > TRANSIT_FAST_KMH then some .transitFast
  else if s.effectiveSpeedKmh > TRANSIT_KMH then some .transit
  else if s.effectiveSpeedKmh ≥ WALKING_MIN_KMH
       && s.effectiveSpeedKmh ≤ WALKING_MAX_KMH
       && s.straightness ≥ WALKING_MIN_STRAIGHTNESS then some .walking
  else none

/-- Predicate 2: in Significant mode, any evidence of motion escalates: the
button, a fix sooner than the Significant cadence (the motion sensor fired), or
displacement above walking pace.

Self-gated on `m = 2` rather than relying on the caller. Falls back to
`transit`: too eager costs battery, nothing costs the journey. -/
def escalateFromSignificant (s : Signals) : Option Profile :=
  if s.monitoringMode == some 2 then none
  else
    let speed := max s.reportedVelKmh s.computedVelKmh
    let motionEvidence :=
      s.trigger == some "u"
      || (s.gapSinceLastFixSec > 0 && s.gapSinceLastFixSec < SIGNIFICANT_MODE_MOTION_GAP_SEC)
      || speed > WALKING_MIN_KMH
    if !motionEvidence then none
    else if s.historySpanSec ≥ MIN_HISTORY_SPAN_FOR_REFINE_SEC then
      (refineFromTrajectory s).getD Profile.transit |> some
    else some .transit

/-- Predicate 3: inside Move, pick the precise profile once there is enough
trajectory. `none` when history is too thin, or when a mid-range speed has no
walking signature. -/
def refineInMove (s : Signals) : Option Profile :=
  if s.historySpanSec < MIN_HISTORY_SPAN_FOR_REFINE_SEC then none
  else refineFromTrajectory s

/-- Predicate 4: at night a still phone locates hourly; a moving one (max of
every speed, so a missing `vel` still counts) gets the walking cadence at once. -/
def nightProfile (s : Signals) : Option Profile :=
  match s.localHour with
  | some h =>
    if !isNightHour h then none
    else
      let speed := max (max s.reportedVelKmh s.computedVelKmh) s.effectiveSpeedKmh
      if speed ≥ WALKING_MIN_KMH then some .walking else some .night
  | none => none

/-- The outcome of the cascade. `keep` means no transition this fix. -/
inductive Transition where
  | to (p : Profile)
  | keep
  deriving Repr, BEq

/-- Run the cascade in priority order. Nothing here ever demotes. -/
def decideTransition (s : Signals) (prev : Option Profile) : Transition :=
  match escalateOnHighSpeed s with
  | some p => .to p
  | none =>
    if isPhoneInSignificant s.monitoringMode prev then
      match escalateFromSignificant s with
      | some p => .to p
      | none => .keep
    else
      match refineInMove s with
      | some p => .to p
      | none =>
        match nightProfile s with
        | some p => .to p
        | none => .keep

/-- The profile for an unseen device or one with no evidence: the gentlest Move
profile. Not Significant, or the first fix after a restart would push it onto a
walking phone. -/
def DEFAULT_PROFILE : Profile := .walking

/-- The Owntracks settings for a profile: monitoring mode (always 2, Move), and
how often to locate. -/
def configFor : Profile → (Int × Option Int)
  | .transitFast => (2, some 10)
  | .transit => (2, some 15)
  | .walking => (2, some 30)
  | .night => (2, some 3600)

/-- The longest any profile lets a phone wait between two fixes (s). -/
def LONGEST_INTERVAL_S : Int := 3600

/-- The last fix of a phone that has gone silent since: two of the longest intervals have
passed without another. One fix may come late, or not at all. -/
def silentSince (last now : Int) : Option Int :=
  if now - last > 2 * LONGEST_INTERVAL_S then some last else none

/-- A phone that misses one fix, whatever its profile asks of it, is not called silent. -/
theorem not_silent (p : Profile) (last now : Int)
    (h : now - last ≤ 2 * ((configFor p).2.getD 0)) : silentSince last now = none := by
  cases p <;> simp [configFor, silentSince, LONGEST_INTERVAL_S] at h ⊢ <;> omega

/-- So many walks in a row without any speed say that the phone's GPS is dead: a position by
Wi-Fi or cell has none, and goes on coming. With a live one 8 of 754 walks had none, never two
in a row. -/
def WALKS_WITHOUT_SPEED : Nat := 3

/-- The last speed of a phone whose GPS counts as dead since. `walks` are those after it. -/
def noGpsSince (lastSpeed : Int) (walks : Nat) : Option Int :=
  if walks ≥ WALKS_WITHOUT_SPEED then some lastSpeed else none

/-- What the owner is told of a trouble with the phone that only they can mend. -/
inductive Word where
  /-- It is there since; `quiet`: without a sound. -/
  | tell (since : Int) (quiet : Bool)
  /-- It is over: what was said of it goes. -/
  | takeBack
  | nothing
  deriving Repr, BEq, DecidableEq

/-- A trouble is told once, at night without a sound, and taken back when it is over. `last` is
the last sign that all was well and names the trouble after it, `trouble` whether there is one,
`told` the one last told of and not taken back, `hour` the local one. -/
def wordFor (last : Int) (trouble : Bool) (hour told : Option Int) : Word :=
  if told = some last then .nothing
  else if trouble then .tell last (hour.any isNightHour)
  else if told.isSome then .takeBack
  else .nothing

/-- The word about a phone that sends nothing: a fix is the sign that it does. -/
def silenceWord (lastFix now : Int) (hour told : Option Int) : Word :=
  wordFor lastFix (silentSince lastFix now).isSome hour told

/-- The word about its GPS: a speed is the sign that it works. -/
def gpsWord (lastSpeed : Int) (walks : Nat) (hour told : Option Int) : Word :=
  wordFor lastSpeed (noGpsSince lastSpeed walks).isSome hour told

/-- Nothing is said of a phone that misses one fix, whatever its profile asks of it. -/
theorem no_word_of_one_missed_fix (p : Profile) (last now : Int) (hour : Option Int)
    (h : now - last ≤ 2 * ((configFor p).2.getD 0)) : silenceWord last now hour none = .nothing := by
  simp [silenceWord, wordFor, not_silent p last now h]

/-- Nothing is said of the GPS for two walks without a speed. -/
theorem no_word_of_two_walks (lastSpeed : Int) (walks : Nat) (hour : Option Int)
    (h : walks ≤ 2) : gpsWord lastSpeed walks hour none = .nothing := by
  have few : ¬ 3 ≤ walks := by omega
  simp [gpsWord, wordFor, noGpsSince, WALKS_WITHOUT_SPEED, few]

/-- A trouble told of is neither told again nor taken back until there is a sign that it is
over, however it looks meanwhile. -/
theorem told_once (last since : Int) (trouble later : Bool) (hour hour' told : Option Int)
    (quiet : Bool) (said : wordFor last trouble hour told = .tell since quiet) :
    wordFor last later hour' (some since) = .nothing := by
  have same : since = last := by
    unfold wordFor at said
    split at said
    · cases said
    · split at said
      · injection said with e _
        exact e.symm
      · split at said <;> cases said
  simp [wordFor, same]

/-- It is taken back only on a sign that came after it, with no trouble since. -/
theorem taken_back_on_a_sign (last : Int) (trouble : Bool) (hour told : Option Int)
    (h : wordFor last trouble hour told = .takeBack) :
    trouble = false ∧ ∃ since, told = some since ∧ since ≠ last := by
  unfold wordFor at h
  split at h
  · cases h
  · rename_i other
    split at h
    · cases h
    · rename_i well
      cases told with
      | none => simp at h
      | some since => exact ⟨by simpa using well, since, rfl, fun e => other (by rw [e])⟩

/-- The whole decision: signals in, a concrete profile out, never "no change".
The full config is pushed on every fix and applied idempotently, so no anti-flap
timer or per-device state is needed and a failure recovers on the next fix. -/
def decideRemoteConfig (s : Signals) (prev : Option Profile) : Profile :=
  match decideTransition s prev with
  | .to p => p
  | .keep =>
    match prev with
    -- Night expires with the window, not with motion: the morning's cadence
    -- comes back on the first fix after 06:00 whether or not anything moved,
    -- because the hourly fix is the one that would otherwise miss him going out.
    | some .night => if s.localHour.any isNightHour then .night else DEFAULT_PROFILE
    | some p => p
    | none => DEFAULT_PROFILE

/-! ## Guards -/

-- A single fast reading escalates with no history at all.
#guard escalateOnHighSpeed { reportedVelKmh := 100 } == some Profile.transitFast
#guard escalateOnHighSpeed { reportedVelKmh := 50 } == some Profile.transit
#guard escalateOnHighSpeed { reportedVelKmh := 10 } == none
-- …and it escalates on computed speed too, so a missing `vel` does not read
-- as standing still.
#guard escalateOnHighSpeed { computedVelKmh := 100 } == some Profile.transitFast

-- The phone's own report beats our memory.
#guard isPhoneInSignificant (some 1) (some Profile.walking) == true
#guard isPhoneInSignificant (some 2) (some Profile.walking) == false
#guard isPhoneInSignificant none none == true
#guard isPhoneInSignificant none (some Profile.walking) == false

-- The user pressed the button: escalate even with no speed at all.
#guard escalateFromSignificant { trigger := some "u" } == some Profile.transit
-- A fix sooner than the Significant cadence means motion.
#guard escalateFromSignificant { gapSinceLastFixSec := 60 } == some Profile.transit
-- A gap of 0 is "no previous fix", not "arrived instantly" — it must not read
-- as motion evidence.
#guard escalateFromSignificant { gapSinceLastFixSec := 0 } == none
#guard escalateFromSignificant { gapSinceLastFixSec := 900 } == none
-- Already in Move: nothing to escalate.
#guard escalateFromSignificant { trigger := some "u", monitoringMode := some 2 } == none
-- With enough trajectory, the profile is refined rather than guessed.
#guard escalateFromSignificant
  { trigger := some "u", historySpanSec := 200, effectiveSpeedKmh := 5, straightness := 0.9 }
  == some Profile.walking

-- Refinement needs trajectory.
#guard refineInMove { historySpanSec := 60, effectiveSpeedKmh := 5, straightness := 0.9 } == none
#guard refineInMove { historySpanSec := 200, effectiveSpeedKmh := 5, straightness := 0.9 }
       == some Profile.walking
-- Walking pace without straightness is GPS noise at a desk, not a walk.
#guard refineInMove { historySpanSec := 200, effectiveSpeedKmh := 5, straightness := 0.1 } == none
#guard refineInMove { historySpanSec := 200, effectiveSpeedKmh := 50 } == some Profile.transit
#guard refineInMove { historySpanSec := 200, effectiveSpeedKmh := 100 } == some Profile.transitFast

-- The cascade's priority: speed beats everything.
#guard decideTransition { reportedVelKmh := 100, monitoringMode := some 1 } none
       == Transition.to Profile.transitFast
-- No evidence at all: keep whatever we had.
#guard decideTransition { monitoringMode := some 1 } (some Profile.walking) == Transition.keep
-- A first-ever fix is put in Move, never left in Significant.
#guard decideRemoteConfig {} none == Profile.walking
#guard (configFor (decideRemoteConfig {} none)).1 == 2
#guard decideRemoteConfig { monitoringMode := some 2 } (some Profile.walking) == Profile.walking
-- Never demotes: ten minutes of standstill in Move, at any place, with any
-- history, answers a Move profile.
#guard decideRemoteConfig { historySpanSec := 600, effectiveSpeedKmh := 0, monitoringMode := some 2 }
         (some Profile.walking) == Profile.walking
-- A phone reporting itself in Significant with no motion evidence is still
-- answered with Move: every answer is a push.
#guard (configFor (decideRemoteConfig { monitoringMode := some 1, gapSinceLastFixSec := 900 } none)).1 == 2

-- The patches: monitoring is Move on every profile.
#guard configFor Profile.transitFast == (2, some 10)
#guard (configFor Profile.walking).1 == 2
#guard configFor Profile.night == (2, some 3600)

-- Night: a still phone at 02:00 locates hourly; the same phone at 06:00 does
-- not, and a night fix that shows motion is walking cadence at once.
#guard isNightHour 23 && isNightHour 2 && !isNightHour 6 && !isNightHour 12
#guard decideRemoteConfig { localHour := some 2, monitoringMode := some 2 } (some Profile.walking)
       == Profile.night
#guard decideRemoteConfig { localHour := some 6, monitoringMode := some 2 } (some Profile.night)
       == Profile.walking   -- the window closed: the day's cadence, moving or not
#guard decideRemoteConfig { localHour := some 2, monitoringMode := some 2, computedVelKmh := 4 }
         (some Profile.night) == Profile.walking
-- A train at night is still a train: speed wins everywhere.
#guard decideRemoteConfig { localHour := some 2, monitoringMode := some 2, reportedVelKmh := 60 }
         (some Profile.night) == Profile.transit

-- Two hours without a word, to the second.
#guard silentSince 1000 (1000 + 7200) == none
#guard silentSince 1000 (1000 + 7201) == some 1000

-- Told at the first look after two hours, by night without a sound; then not again.
#guard silenceWord 1000 (1000 + 7200) (some 14) none == Word.nothing
#guard silenceWord 1000 (1000 + 7201) (some 14) none == Word.tell 1000 false
#guard silenceWord 1000 (1000 + 7201) (some 3) none == Word.tell 1000 true
#guard silenceWord 1000 (1000 + 90000) (some 15) (some 1000) == Word.nothing
-- It sends again, and falls silent again: another silence.
#guard silenceWord 90000 90010 (some 15) (some 1000) == Word.takeBack
#guard silenceWord 90000 90010 (some 15) none == Word.nothing
#guard silenceWord 90000 99000 (some 15) (some 1000) == Word.tell 90000 false

-- The third walk without a speed says it, the next one not again.
#guard gpsWord 1000 2 (some 14) none == Word.nothing
#guard gpsWord 1000 3 (some 14) none == Word.tell 1000 false
#guard gpsWord 1000 4 (some 14) (some 1000) == Word.nothing
-- The day read again has one walk less: no sign that the GPS works.
#guard gpsWord 1000 2 (some 14) (some 1000) == Word.nothing
-- A speed is one.
#guard gpsWord 9000 0 (some 14) (some 1000) == Word.takeBack

end Verified.Owntracks
