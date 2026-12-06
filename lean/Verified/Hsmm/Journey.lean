import Verified.FloatConst

/-!
# The journey's inner pass

A journey is one outer-trellis segment whose cell is the best leg path over its
window: `Spec.bestEnd` of the leg problem (`T' = maxJ`, leg states, first-leg
prior, leg matrix, level-free segment cell). One forward sweep from `s0` gives
every end before `s0 + maxJ`; `best` sweeps from every start into a `maxJ × T`
table, and `legsOf` re-runs one window with back-pointers. Its specification is
`bestEnd`; the scores are `Float`s and their optimality is pinned by `#guard`s.

Proved, from the enumeration alone and whatever the scores compare as: a
back-pointer is a legal leg — no longer than `maxJ`, a station leg beginning at
one of its `reachStarts` (`legArg_legal`) — and every reconstructed journey
obeys the pair rules, each leg following only a leg `mayFollow` admits,
and is `legOk` where it lies; its last leg is one a journey may end in, never
a wait (`legsPathRev_legal`). The walk back tests each back-pointer with
`legOk` rather than trust the sweep's table, which an imperative loop fills.

A leg is an outer base state, or a line with its board station (`train L from
σ`). That shares its base's emissions, entry and transitions, may begin only
where the fixes reach σ (`reachStarts`), and prices its length by the along-line
path to the alight station (`expectedMin`) instead of the generic prior.
-/

namespace Verified.Hsmm.Journey

open Verified.FloatConst (negInf)

/-- The leg problem's tables. `L` legs, `B ≤ L` of them base legs; a leg is
    indexed by its position, its base by `baseOf`. -/
structure Tables where
  T : Nat
  maxJ : Nat
  /-- The outer state index of the journey state. -/
  journey : Nat
  /-- Per leg, the outer state it is written back as. -/
  legs : Array Nat
  /-- Per leg, its name for the debugger: the base state's key, `@station`
      for a board-station leg. -/
  legName : Array String := #[]
  /-- The station a leg boards at (a wait's, a `train L@σ`'s), `none` for a
      leg without one; a decoded wait leaves the assembler named after it. -/
  legStation : Array (Option String) := #[]
  /-- Per leg, its station node's position, for the debugger's start-rule facts. -/
  legNode : Array (Option (Float × Float)) := #[]
  /-- Per leg, its position among the base legs (itself for a base leg). -/
  baseOf : Array Nat
  nBase : Nat
  /-- Per leg, its slot in `legDur`. -/
  legSlot : Array Nat
  nSlots : Nat
  /-- Per base `b`, `emitPre[b * (T + 1) + t]` sums its minute emissions before `t`. -/
  emitPre : FloatArray
  /-- Per base `b`, `entry[b * T + t]`: the entry prior of a leg starting at `t`
      (the train generator's vouching among them). -/
  entry : FloatArray
  /-- `legDur[(slot * maxJ + (d - 1)) * T + e]`: a leg of `d` minutes ending at
      `e`, its duration prior and segment terms WITHOUT the level. -/
  legDur : FloatArray
  /-- `trans[(t * B + a) * B + b]`: into base `b` from base `a` at minute `t`,
      `t` the new leg's first minute. -/
  trans : FloatArray
  /-- Per leg, `log P(first leg)` and `log P(last leg)`. -/
  first : Array Float
  last : Array Float
  /-- Per leg `l`, `firstCtx[l * T + t]`: the chain context of a journey
      beginning in `l` at `t` — a train's fix-anchored boarding term; what the
      flat model charges on a stay → train transition. -/
  firstCtx : FloatArray
  /-- Per leg, the minutes it may begin at, sorted; empty means every minute
      (a base leg). -/
  reachStarts : Array (Array Nat)
  /-- `reachMask[l * T + t]`: `reachStarts` as a lookup. -/
  reachMask : Array Bool
  /-- Per leg `l`, `expectedMin[l * T + e]`: the ride time the pair (its board
      station, the station the fixes put minute `e` at) implies; `−∞` where
      there is no such pair — then the leg keeps its base's duration prior. -/
  expectedMin : FloatArray
  /-- `durBaseF[slot * maxJ + (d - 1)]`: the slot's generic duration prior,
      which a paired leg replaces. -/
  durBaseF : FloatArray
  /-- `pairOk[a * L + b]`: leg `b` may follow leg `a` — the rule beside the base
      matrix (a wait at σ continues only into a ride boarding at σ). -/
  pairOk : Array Bool
  /-- Per leg, whether a journey may end in it: a wait may not. A leg the
      table does not reach (an empty table) may. -/
  mayEnd : Array Bool := #[]
  /-- `baseOk[a * B + b]`: base `b` may follow base `a`. A ride is not followed
      by a ride in another kind of vehicle: between a train and a car there is
      a moment on foot. A pair the table does not reach (an empty table) may. -/
  baseOk : Array Bool := #[]
  /-- Per leg `l`, `stopPre[l * (T + 1) + t]`: its line's calling evidence at
      the passes before minute `t`, its board station's left out
      (`StationStops`); empty without the record's `stops`. -/
  stopPre : FloatArray := FloatArray.empty
  /-- `stopAlight[l * T + e]`: the leg's alight station at `e` as an index into
      `stopAlightPre`, whose passes the leg leaves out too. -/
  stopAlight : Array (Option Nat) := #[]
  stopAlightPre : Array FloatArray := #[]
  /-- The (line, station) of each `stopAlightPre`, so two days' tables can be
      matched by what they are rather than by where they were filed. -/
  stopAlightKey : Array (String × String) := #[]
  /-- `alightName[l * T + e]`: the station the fixes put the leg's end at,
      `none` where no served station of its line is within reach. -/
  alightName : Array (Option String) := #[]
  /-- Per leg and end minute, the pair's path along the line in metres and its
      calls between (`−∞` unknown); debug only, read by nothing that decides. -/
  pairPathM : FloatArray := FloatArray.empty
  pairCalls : FloatArray := FloatArray.empty
  /-- `boardAt[l * T + t]`: a board-station leg's station against the previous
      minute's fix, relative to the best station at `t`, so it separates
      stations, never a ride from a walk; 0 for a base leg. Empty: no term. -/
  boardAt : FloatArray := FloatArray.empty
  /-- `stopActive[l * T + e]`: the evidence of the leg's passes under way at
      `e` and `stopActiveFirst` the earliest one's first minute
      (`StationStops.activeEvidence`): a pass that runs past the leg's end is
      its arrival, not a call. -/
  stopActive : FloatArray := FloatArray.empty
  stopActiveFirst : Array Nat := #[]
  /-- Per free-starting leg (a base leg: no board station), its slot in `own`
      (`withOwn`); empty until then, and a leg without one is scored by
      `candidate`. -/
  ownSlot : Array (Option Nat) := #[]
  /-- `own[(slot * T + e) * maxJ + (d - 1)]`: the leg's start-independent score
      over `d` minutes ending at `e` (emissions, entry, cell); `−∞` before the
      day. Ordered for the sweep's length loop. -/
  own : FloatArray := FloatArray.empty
  /-- Per board-station leg `l`, `pairOwn[l][k * maxJ + (d - 1)]`: its score over
      `d` minutes from its `k`-th start (emissions, entry, board term, cell);
      `−∞` past the day. Empty for a free leg. -/
  pairOwn : Array FloatArray := #[]
  /-- `best`'s table once computed (`cell[(d - 1) * T + e]`), for the path
      debugger; empty until then. -/
  cell : FloatArray := FloatArray.empty

/-- The ride-time density's width in minutes, shared with the station chain:
    fitted to the corpus's paired rides (rms 1.84 min). A width proportional to
    the expected time fits worse by likelihood
    (`lean/experiments/ride-time-fit.py`). -/
def RIDE_SIGMA_MIN : Float := 1.8
/-- `0`, once: a literal in a branch is converted on every call. -/
private def ZERO : Float := 0
def HALF : Float := 0.5
/-- `−½ log 2π`. -/
def NEG_HALF_LOG_TWO_PI : Float := -0.9189385332046727

/-- `log N(d; expected, RIDE_SIGMA_MIN)`. -/
def pairLogPdf (d expected : Float) : Float :=
  let z := (d - expected) / RIDE_SIGMA_MIN
  NEG_HALF_LOG_TWO_PI - Float.log RIDE_SIGMA_MIN - HALF * z * z

/-- The leg's calling evidence: passes wholly inside it, excluding its board
    and alight stations. A run touching its start is the wait, one touching
    its end the arrival. -/
@[inline] def stopTerm (tb : Tables) (l d e : Nat) : Float :=
  if tb.stopPre.size == 0 then ZERO else
  let start := e + 1 - d
  if e < start + 2 then ZERO else
  let T1 := tb.T + 1
  -- The runs begun inside, less those still under way at the end.
  let s0 := tb.stopPre.get! (l * T1 + e) - tb.stopPre.get! (l * T1 + start + 1)
  let s := if tb.stopActiveFirst[l * tb.T + e]! > start then s0 - tb.stopActive.get! (l * tb.T + e) else s0
  match tb.stopAlight[l * tb.T + e]? with
  | some (some k) =>
    let ap := tb.stopAlightPre[k]!
    s - (ap.get! e - ap.get! (start + 1))
  | _ => s

/-- The leg's cell: its slot's cell, with the generic duration prior replaced
    by the pair's ride-time density where the leg has a pair at `e`, and its
    calling evidence (`stopTerm`). -/
@[inline] def legCell (tb : Tables) (l d e : Nat) : Float :=
  let slot := tb.legSlot[l]!
  let base := tb.legDur.get! ((slot * tb.maxJ + (d - 1)) * tb.T + e)
  let exp := tb.expectedMin.get! (l * tb.T + e)
  let cell := if exp == negInf then base
    else base - tb.durBaseF.get! (slot * tb.maxJ + (d - 1)) + pairLogPdf (Verified.FloatConst.natToFloat d) exp
  cell + stopTerm tb l d e

/-- One candidate length for leg `l` ending at `s0 + i`: the path before it plus
    the leg's own score, summed in `withOwn`'s order so tabled and untabled
    sweeps agree to the bit. -/
@[inline] def candidate (tb : Tables) (m : FloatArray) (s0 i l d : Nat) : Float :=
  let L := tb.legs.size
  let T := tb.T
  let e := s0 + i
  let start := e + 1 - d
  let prev := if d == i + 1 then tb.first[l]! + tb.firstCtx.get! (l * T + s0)
    else m.get! (l * (m.size / L) + (i - d))
  if prev == negInf then negInf else
  let b := tb.baseOf[l]!
  let emit := tb.emitPre.get! (b * (T + 1) + e + 1) - tb.emitPre.get! (b * (T + 1) + start)
  let board := if tb.boardAt.size == 0 then ZERO else tb.boardAt.get! (l * T + start)
  prev + (emit + tb.entry.get! (b * T + start) + board + legCell tb l d e)

/-- `a[i]`, `0` past the end, at a machine index: the hot loops below index
    in `USize`, whose arithmetic is the machine's where `Nat`'s checks for
    overflow into a bignum on every step. -/
@[inline] def fgetU (a : FloatArray) (i : USize) : Float :=
  if h : i.toNat < a.size then a.uget i h else ZERO

/-- `bestOwn`'s lengths that read the path before them in `m`, `n` of them:
    `mi` and `oi` their cells in `m` and `own`, walking down and up. -/
partial def bestOwnGo (m own : FloatArray) (mi oi n : USize) (best : Float) : Float :=
  if n == 0 then best else
  let prev := fgetU m mi
  if prev == negInf then bestOwnGo m own (mi - 1) (oi + 1) (n - 1) best else
  let cand := prev + fgetU own oi
  bestOwnGo m own (mi - 1) (oi + 1) (n - 1) (if cand > best then cand else best)

/-- The free leg `l`'s best length ending at `s0 + i` over lengths `1 … dMax`;
    the full-window length is the first leg (`firstPrev`). `mBase` is `l * w`,
    `ownBase` is `(slot * T + e) * maxJ`. -/
def bestOwn (m own : FloatArray) (firstPrev : Float) (mBase ownBase i dMax : Nat) : Float :=
  let b := bestOwnGo m own (mBase + i - 1).toUSize ownBase.toUSize (min dMax i).toUSize negInf
  if dMax < i + 1 || firstPrev == negInf then b else
  let cand := firstPrev + fgetU own (ownBase + i).toUSize
  if cand > b then cand else b

/-- The paired leg `l`'s best length ending at `e = s0 + i`, over its tabled own
    scores (`withOwn`): its starts from the `k`-th on, while they are at or
    before `e`. `firstPrev` is the first-leg prior at `s0`; `mBase` is
    `l * w`; indices in `USize` (`fgetU`). -/
partial def bestPairedGo (m po : FloatArray) (starts : Array Nat) (firstPrev : Float)
    (mBase i e maxJ k : USize) (best : Float) : Float :=
  if h : k.toNat < starts.size then
    let s := starts[k.toNat].toUSize
    if s > e then best else
    let d := e + 1 - s
    if d > maxJ then bestPairedGo m po starts firstPrev mBase i e maxJ (k + 1) best else
    let prev := if d == i + 1 then firstPrev else fgetU m (mBase + (i - d))
    if prev == negInf then bestPairedGo m po starts firstPrev mBase i e maxJ (k + 1) best else
    let cand := prev + fgetU po (k * maxJ + (d - 1))
    bestPairedGo m po starts firstPrev mBase i e maxJ (k + 1) (if cand > best then cand else best)
  else best

/-- The hoisted transition's maximum over the bases `ba … B - 1` into leg
    `l`: each base's best free leg, its second where the best is `l` itself,
    plus the transition at `ti` (`trans[((e + 1) * B + ba) * B + bl]`, one
    row of `B` further per base). Indices in `USize` (`fgetU`). -/
partial def transGo (b1 b2 : FloatArray) (b1i : Array Nat) (trans : FloatArray) (l : Nat)
    (ba B ti : USize) (best : Float) : Float :=
  if ba ≥ B then best else
  let va := if b1i[ba.toNat]! == l then fgetU b2 ba else fgetU b1 ba
  if va == negInf then transGo b1 b2 b1i trans l (ba + 1) B (ti + B) best else
  let cand := va + fgetU trans ti
  transGo b1 b2 b1i trans l (ba + 1) B (ti + B) (if cand > best then cand else best)

/-- What the hoisted transition needs from `pairOk`: `restricted` legs (a wait,
    followed only by a ride from its station), `into[l]` the restricted legs
    that may precede `l`, and `startersAt[t]` the legs that may begin at `t`.
    Other pairs are priced by their bases alone. -/
structure Pre where
  restricted : Array Bool
  into : Array (Array Nat)
  startersAt : Array (Array Nat)

def prep (tb : Tables) : Pre := Id.run do
  let L := tb.legs.size
  let restricted := (Array.range L).map fun a => (Array.range L).any fun b => !tb.pairOk[a * L + b]!
  let mut into : Array (Array Nat) := Array.replicate L #[]
  for a in [0:L] do
    if !restricted[a]! then continue
    for b in [0:L] do
      if a != b && tb.pairOk[a * L + b]! then into := into.modify b (·.push a)
  let startersAt := (Array.range tb.T).map fun t =>
    (Array.range L).filter fun l => tb.reachMask[l * tb.T + t]!
  return { restricted, into, startersAt }

/-- The tables with `own` filled for the legs that begin at `fromStart` or
    later: before `bestFrom`, whose sweeps from `fromStart` on read no other.
    The rest stay `−∞`. -/
def withOwn (tb : Tables) (fromStart : Nat := 0) : Tables := Id.run do
  let L := tb.legs.size
  let T := tb.T
  let free := (Array.range L).filter fun l => tb.reachStarts[l]!.isEmpty
  let mut ownSlot : Array (Option Nat) := Array.replicate L none
  for (l, k) in free.zipIdx do ownSlot := ownSlot.set! l (some k)
  let mut own := Verified.FloatConst.floats (free.size * tb.maxJ * T) negInf
  for (l, k) in free.zipIdx do
    let b := tb.baseOf[l]!
    for d in [1 : tb.maxJ + 1] do
      for e in [fromStart + d - 1 : T] do
        let start := e + 1 - d
        let emit := tb.emitPre.get! (b * (T + 1) + e + 1) - tb.emitPre.get! (b * (T + 1) + start)
        let board := if tb.boardAt.size == 0 then ZERO else tb.boardAt.get! (l * T + start)
        own := own.set! ((k * T + e) * tb.maxJ + (d - 1))
          (emit + tb.entry.get! (b * T + start) + board + legCell tb l d e)
  let pairOwn := (Array.range L).map fun l => Id.run do
    let starts := tb.reachStarts[l]!
    let b := tb.baseOf[l]!
    let mut po := Verified.FloatConst.floats (starts.size * tb.maxJ) negInf
    for (start, k) in starts.zipIdx do
      if start < fromStart then continue
      for d in [1 : tb.maxJ + 1] do
        let e := start + d - 1
        if e ≥ T then break
        let emit := tb.emitPre.get! (b * (T + 1) + e + 1) - tb.emitPre.get! (b * (T + 1) + start)
        let board := if tb.boardAt.size == 0 then ZERO else tb.boardAt.get! (l * T + start)
        po := po.set! (k * tb.maxJ + (d - 1))
          (emit + tb.entry.get! (b * T + start) + board + legCell tb l d e)
    return po
  return { tb with ownSlot, own, pairOwn }

/-- Leg `l`'s candidate of length `d` ending at `e = s0 + i`, as the sweep
    weighs it: from the tabled own scores where there are some (`withOwn`),
    else `candidate`, which sums the same terms in the same order. `k` is the
    start's position among `l`'s starts, for a paired leg. -/
def legCand (tb : Tables) (m : FloatArray) (s0 w i l d k : Nat) : Float :=
  let T := tb.T
  let e := s0 + i
  let prev := if d == i + 1 then tb.first[l]! + tb.firstCtx.get! (l * T + s0)
    else m.get! (l * w + (i - d))
  let po := tb.pairOwn[l]?.getD FloatArray.empty
  match (tb.ownSlot[l]?.bind id), tb.reachStarts[l]!.isEmpty with
  | some slot, true =>
    if prev == negInf then negInf else prev + tb.own.get! ((slot * T + e) * tb.maxJ + (d - 1))
  | _, false =>
    if po.size == 0 then candidate tb m s0 i l d
    else if prev == negInf then negInf else prev + po.get! (k * tb.maxJ + (d - 1))
  | none, true => candidate tb m s0 i l d

/-- Leg `l`'s best length ending at `e = s0 + i` (`firstAt`: its first start
    in the window). -/
def legBest (tb : Tables) (m : FloatArray) (firstAt : Array Nat) (s0 w i l : Nat) : Float :=
  let T := tb.T
  let e := s0 + i
  let starts := tb.reachStarts[l]!
  let firstPrev := tb.first[l]! + tb.firstCtx.get! (l * T + s0)
  if starts.isEmpty then
    match tb.ownSlot[l]?.bind id with
    | some slot => bestOwn m tb.own firstPrev (l * w) ((slot * T + e) * tb.maxJ) i (min tb.maxJ (i + 1))
    | none => Id.run do
      let mut best := negInf
      for d in [1:min tb.maxJ (i + 1) + 1] do
        let cand := candidate tb m s0 i l d
        if cand > best then best := cand
      return best
  else
    let po := tb.pairOwn[l]?.getD FloatArray.empty
    if po.size != 0 then
      bestPairedGo m po starts firstPrev (l * w).toUSize i.toUSize e.toUSize tb.maxJ.toUSize
        firstAt[l]!.toUSize negInf
    else Id.run do
      let mut best := negInf
      let mut k := firstAt[l]!
      while k < starts.size && starts[k]! ≤ e do
        let d := e + 1 - starts[k]!
        if d ≤ tb.maxJ then
          let cand := candidate tb m s0 i l d
          if cand > best then best := cand
        k := k + 1
      return best

/-! ## Back-pointers, in a form that can be reasoned about

`legBest` is the hot loop and compares `Float`s. Which length it chose is
recovered here by structural recursion over the candidates it could have
taken, so what a back-pointer can be follows from the enumeration alone,
whatever the comparisons answer. -/

/-- The first length from `d` up to `dMax` that `hit`s; `0` when none. -/
def freeArg (dMax : Nat) (hit : Nat → Bool) (d : Nat) : Nat :=
  if d ≤ dMax then (if hit d then d else freeArg dMax hit (d + 1)) else 0
termination_by dMax + 1 - d

/-- The first start of `starts` from position `k`, at or before `e`, whose leg
    is no longer than `maxJ` and `hit`s: the leg's length; `0` when none. -/
def startArg (starts : Array Nat) (e maxJ : Nat) (hit : Nat → Nat → Bool) (k : Nat) : Nat :=
  if h : k < starts.size then
    if starts[k] ≤ e then
      let d := e + 1 - starts[k]
      if d ≤ maxJ && hit d k then d else startArg starts e maxJ hit (k + 1)
    else 0
  else 0
termination_by starts.size - k

theorem freeArg_range {dMax : Nat} {hit : Nat → Bool} {d : Nat}
    (h : freeArg dMax hit d ≠ 0) : d ≤ freeArg dMax hit d ∧ freeArg dMax hit d ≤ dMax := by
  induction d using freeArg.induct dMax hit with
  | case1 d hd hhit =>
    have eq : freeArg dMax hit d = d := by rw [freeArg]; simp only [hd, hhit, if_true]
    rw [eq]; exact ⟨Nat.le_refl d, hd⟩
  | case2 d hd hhit ih =>
    have eq : freeArg dMax hit d = freeArg dMax hit (d + 1) := by
      rw [freeArg]; simp only [hd, hhit, if_true, if_false, Bool.false_eq_true]
    rw [eq] at h ⊢
    have := ih h; omega
  | case3 d hd =>
    have eq : freeArg dMax hit d = 0 := by rw [freeArg]; simp only [hd, if_false]
    exact absurd eq h

/-- A length `startArg` returns is a start of `starts`, and fits `maxJ`. -/
theorem startArg_reach {starts : Array Nat} {e maxJ : Nat} {hit : Nat → Nat → Bool} {k : Nat}
    (h : startArg starts e maxJ hit k ≠ 0) :
    e + 1 - startArg starts e maxJ hit k ∈ starts ∧ startArg starts e maxJ hit k ≤ maxJ := by
  induction k using startArg.induct starts e maxJ hit with
  | case1 k hk hle d hhit =>
    have eq : startArg starts e maxJ hit k = e + 1 - starts[k] := by
      rw [startArg]; simp only [hk, dite_true, hle, if_true]; exact if_pos hhit
    have hfit : e + 1 - starts[k] ≤ maxJ := by
      have := hhit; simp only [Bool.and_eq_true, decide_eq_true_eq] at this; exact this.1
    rw [eq]
    refine ⟨?_, hfit⟩
    have : e + 1 - (e + 1 - starts[k]) = starts[k] := by omega
    rw [this]; exact Array.getElem_mem hk
  | case2 k hk hle d hhit ih =>
    have eq : startArg starts e maxJ hit k = startArg starts e maxJ hit (k + 1) := by
      rw [startArg]; simp only [hk, dite_true, hle, if_true]; exact if_neg hhit
    rw [eq] at h ⊢
    exact ih h
  | case3 k hk hle =>
    have eq : startArg starts e maxJ hit k = 0 := by
      rw [startArg]; simp only [hk, dite_true, hle, if_false]
    exact absurd eq h
  | case4 k hk =>
    have eq : startArg starts e maxJ hit k = 0 := by rw [startArg]; simp only [hk, dite_false]
    exact absurd eq h

/-- The length `legBest` chose: the first, in its order, whose candidate is the
    best (lengths ascending for a free leg, starts ascending for a paired one);
    `0` where every candidate is `−∞`. -/
def legArg (tb : Tables) (m : FloatArray) (firstAt : Array Nat) (s0 w i l : Nat) (best : Float) : Nat :=
  if best == negInf then 0 else
  let starts := tb.reachStarts[l]!
  if starts.isEmpty then
    freeArg (min tb.maxJ (i + 1)) (fun d => legCand tb m s0 w i l d 0 == best) 1
  else
    startArg starts (s0 + i) tb.maxJ (fun d k => legCand tb m s0 w i l d k == best) firstAt[l]!

/-- A back-pointer is a legal leg, whatever the scores were: no longer than
    `maxJ`; a station leg begins at one of its `reachStarts` (where the fixes
    reach its station), a free leg inside the window. -/
theorem legArg_legal {tb : Tables} {m : FloatArray} {firstAt : Array Nat} {s0 w i l : Nat}
    {best : Float} (h : legArg tb m firstAt s0 w i l best ≠ 0) :
    legArg tb m firstAt s0 w i l best ≤ tb.maxJ ∧
    (if (tb.reachStarts[l]!).isEmpty then legArg tb m firstAt s0 w i l best ≤ i + 1
     else s0 + i + 1 - legArg tb m firstAt s0 w i l best ∈ tb.reachStarts[l]!) := by
  unfold legArg at h ⊢
  by_cases hb : (best == negInf) = true
  · simp only [hb, if_true] at h; exact absurd rfl h
  · simp only [hb, if_false, Bool.false_eq_true] at h ⊢
    by_cases he : (tb.reachStarts[l]!).isEmpty = true
    · simp only [he, if_true] at h ⊢
      have := freeArg_range h
      omega
    · simp only [he, if_false, Bool.false_eq_true] at h ⊢
      have := startArg_reach h
      exact ⟨this.2, this.1⟩

/-- The sweep from `s0` over `w` minutes: `V[i * L + l]`, the best path over
    `[s0, s0 + i]` ending in leg `l`, and its back-pointers (the leg's length;
    a length of `i + 1` is the first leg, and the leg before is `argFrom`). -/
def sweepWith (tb : Tables) (pre : Pre) (s0 w : Nat) (withBp : Bool := true) :
    FloatArray × Array Nat := Id.run do
  let L := tb.legs.size
  let B := tb.nBase
  let mut v := Verified.FloatConst.floats (w * L) negInf
  -- `m[l * w + k]`: the best path ending at `s0 + k` in a leg other than `l`,
  -- plus the transition into `l` at `s0 + k + 1` — by leg then minute, so a
  -- leg's length loop walks it backwards in order.
  let mut m := Verified.FloatConst.floats (w * L) negInf
  let mut bpD := Array.replicate (w * L) 0
  -- Per paired leg, the first of its sorted starts at or after `s0`: the
  -- sweep reads only the starts inside its window, in the same order.
  let firstAt : Array Nat := tb.reachStarts.map fun starts => Id.run do
    let mut lo := 0
    let mut hi := starts.size
    while lo < hi do
      let mid := (lo + hi) / 2
      if starts[mid]! < s0 then lo := mid + 1 else hi := mid
    return lo
  -- The legs this sweep can reach, ascending: every free leg, and a paired
  -- leg with a start inside the window. Any other leg stays `−∞` throughout,
  -- as its initial value, and adds nothing to a maximum.
  let live := (Array.range L).filter fun l =>
    let starts := tb.reachStarts[l]!
    starts.isEmpty || (firstAt[l]! < starts.size && starts[firstAt[l]!]! < s0 + w)
  for i in [0:w] do
    let e := s0 + i
    for l in live do
      v := v.set! (i * L + l) (legBest tb m firstAt s0 w i l)
    if withBp then
      for l in live do
        bpD := bpD.set! (i * L + l) (legArg tb m firstAt s0 w i l (v.get! (i * L + l)))
    -- The hoisted transition into each leg that may begin at `e + 1`. The price
    -- depends on bases alone, so each base's best and second-best free leg
    -- stand for all (`x ↦ x + t` is monotone); restricted legs only where
    -- they may precede.
    if i + 1 < w then
      let mut b1 := Verified.FloatConst.floats B negInf
      let mut b1i : Array Nat := Array.replicate B L
      let mut b2 := Verified.FloatConst.floats B negInf
      for a in live do
        if pre.restricted[a]! then continue
        let va := v.get! (i * L + a)
        if va == negInf then continue
        let ba := tb.baseOf[a]!
        if va > b1.get! ba then
          b2 := b2.set! ba (b1.get! ba)
          b1 := b1.set! ba va
          b1i := b1i.set! ba a
        else if va > b2.get! ba then
          b2 := b2.set! ba va
      for l in pre.startersAt[e + 1]! do
        let bl := tb.baseOf[l]!
        let mut best := transGo b1 b2 b1i tb.trans l 0 B.toUSize ((e + 1) * B * B + bl).toUSize negInf
        for a in pre.into[l]! do
          let va := v.get! (i * L + a)
          if va == negInf then continue
          let cand := va + tb.trans.get! (((e + 1) * B + tb.baseOf[a]!) * B + bl)
          if cand > best then best := cand
        m := m.set! (l * w + i) best
  return (v, bpD)

def sweep (tb : Tables) (s0 w : Nat) : FloatArray × Array Nat := sweepWith tb (prep tb) s0 w

/-- The first of `xs` whose candidate beats every one before it: what a
    left-to-right scan keeping a strict `>` returns. `none` when none beats `−∞`. -/
def firstBest (xs : List Nat) (cand : Nat → Float) : Option Nat :=
  (xs.foldl (fun (st : Float × Option Nat) a =>
    if cand a > st.1 then (cand a, some a) else st) (negInf, none)).2

/-- Whatever the scores, the choice is one of the candidates offered. -/
theorem firstBest_mem {xs : List Nat} {cand : Nat → Float} {a : Nat}
    (h : firstBest xs cand = some a) : a ∈ xs := by
  have key : ∀ (xs : List Nat) (st : Float × Option Nat),
      (xs.foldl (fun (st : Float × Option Nat) a =>
        if cand a > st.1 then (cand a, some a) else st) st).2 = some a →
      st.2 = some a ∨ a ∈ xs := by
    intro xs
    induction xs with
    | nil => intro st h; exact Or.inl h
    | cons x xs ih =>
      intro st h
      rw [List.foldl_cons] at h
      rcases ih _ h with h' | h'
      · by_cases hc : cand x > st.1
        · rw [if_pos hc] at h'
          exact Or.inr (by simp only [Option.some.injEq] at h'; simp [h'])
        · rw [if_neg hc] at h'; exact Or.inl h'
      · exact Or.inr (List.mem_cons_of_mem _ h')
  rcases key xs (negInf, none) h with h' | h'
  · exact absurd h' (by simp)
  · exact h'

/-- Whether leg `l` may come straight after leg `a`: the pair rule between the
    legs (`pairOk`: a wait continues only into a ride from its station) and the
    rule between their bases (`baseOk`: no ride straight into a ride in another
    kind of vehicle). -/
def mayFollow (tb : Tables) (a l : Nat) : Bool :=
  tb.pairOk[a * tb.legs.size + l]! &&
    tb.baseOk.getD (tb.baseOf[a]! * tb.nBase + tb.baseOf[l]!) true

/-- The legs that may come straight before `l`: any other leg that `mayFollow`
    admits. -/
def preds (tb : Tables) (l : Nat) : List Nat :=
  (List.range tb.legs.size).filter fun a => a != l && mayFollow tb a l

/-- The leg before `l` in the best path ending at `s0 + k` that continues into
    `l` at `s0 + k + 1`: `m`'s argmax, recomputed from `v` over `preds`; `none`
    when no leg that may precede `l` ends there. -/
def argFrom (tb : Tables) (v : FloatArray) (s0 k l : Nat) : Option Nat :=
  let L := tb.legs.size
  let B := tb.nBase
  let bl := tb.baseOf[l]!
  firstBest (preds tb l) fun a =>
    let va := v.get! (k * L + a)
    if va == negInf then negInf
    else va + tb.trans.get! (((s0 + k + 1) * B + tb.baseOf[a]!) * B + bl)

/-- The leg a path is traced back to may precede the one it leads into. -/
theorem argFrom_mayFollow {tb : Tables} {v : FloatArray} {s0 k l a : Nat}
    (h : argFrom tb v s0 k l = some a) :
    a < tb.legs.size ∧ a ≠ l ∧ mayFollow tb a l = true := by
  have hm := firstBest_mem h
  simp only [preds, List.mem_filter, List.mem_range, Bool.and_eq_true, bne_iff_ne, ne_eq] at hm
  exact ⟨hm.1, hm.2.1, hm.2.2⟩

/-- `best`'s table with the sweeps from `start` on, the cells of earlier starts
    taken from `prev` (an earlier day's table of the same shape; otherwise `−∞`):
    every journey ending at `f` or later starts at `f + 1 − maxJ` or later. -/
def bestFrom (tb : Tables) (start : Nat) (prev : FloatArray) : FloatArray := Id.run do
  let L := tb.legs.size
  let T := tb.T
  let mut out := if start == 0 || prev.size != tb.maxJ * T
    then Verified.FloatConst.floats (tb.maxJ * T) negInf else prev
  let pre := prep tb
  for s0 in [start:T] do
    let w := min tb.maxJ (T - s0)
    let (v, _) := sweepWith tb pre s0 w (withBp := false)
    for i in [0:w] do
      let mut b := negInf
      for l in [0:L] do
        let c := v.get! (i * L + l) + tb.last[l]!
        if c > b then b := c
      out := out.set! (i * T + (s0 + i)) b
  return out

/-- `best[(d - 1) * T + e]`: the best leg path over the journey of `d` minutes
    ending at `e`, with the last-leg prior; `−∞` where none fits. -/
def best (tb : Tables) : FloatArray := bestFrom tb 0 FloatArray.empty

/-- Whether a leg `l` of `d` minutes ending at offset `i` of the sweep from
    `s0` is one the tables admit: at least a minute, no longer than `maxJ`,
    inside the window; a station leg beginning at one of its `reachStarts`. -/
def legOk (tb : Tables) (s0 i l d : Nat) : Bool :=
  d != 0 && decide (d ≤ tb.maxJ) && decide (d ≤ i + 1) &&
    ((tb.reachStarts[l]!).isEmpty || (tb.reachStarts[l]!).contains (s0 + i + 1 - d))

/-- The legs of the path walked back from leg `l` ending at offset `i`, last
    leg first, as `(leg, length)`: each length the sweep's back-pointer, each
    earlier leg the best that may precede the one after it (`argFrom`). At most
    `fuel` legs. A back-pointer that is no legal leg ends the walk: `legArg`
    writes none (`legArg_legal`), and the path never carries one. -/
def backLegs (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 : Nat) :
    Nat → Nat → Nat → List (Nat × Nat)
  | 0, _, _ => []
  | fuel + 1, i, l =>
    let d := bpD[i * tb.legs.size + l]!
    if !legOk tb s0 i l d then []
    else if d ≥ i + 1 then [(l, d)]
    else match argFrom tb v s0 (i - d) l with
      | some a => (l, d) :: backLegs tb v bpD s0 fuel (i - d) a
      | none => [(l, d)]

/-- A path, last leg first, in which every leg may follow the one before it
    in time: the pair rule along the whole journey. -/
def pairsOk (tb : Tables) : List (Nat × Nat) → Bool
  | (l, _) :: (a, d) :: rest => mayFollow tb a l && pairsOk tb ((a, d) :: rest)
  | _ => true

/-- A path, last leg first and ending at offset `i`, whose every leg is
    `legOk` where it lies. -/
def legsOk (tb : Tables) (s0 : Nat) : Nat → List (Nat × Nat) → Bool
  | _, [] => true
  | i, (l, d) :: rest => legOk tb s0 i l d && legsOk tb s0 (i - d) rest

/-- A walked-back path is empty or begins with the leg it was asked for. -/
theorem backLegs_head (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 fuel i l : Nat) :
    backLegs tb v bpD s0 fuel i l = [] ∨
    ∃ rest, backLegs tb v bpD s0 fuel i l = (l, bpD[i * tb.legs.size + l]!) :: rest := by
  cases fuel with
  | zero => exact Or.inl rfl
  | succ fuel =>
    unfold backLegs
    by_cases hok : legOk tb s0 i l bpD[i * tb.legs.size + l]! = true
    · right
      by_cases hd : bpD[i * tb.legs.size + l]! ≥ i + 1
      · exact ⟨[], by simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, if_true]⟩
      · cases ha : argFrom tb v s0 (i - bpD[i * tb.legs.size + l]!) l with
        | none => exact ⟨[], by simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha]⟩
        | some a =>
          exact ⟨backLegs tb v bpD s0 fuel (i - bpD[i * tb.legs.size + l]!) a,
            by simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha]⟩
    · left; simp only [hok, Bool.not_false, if_true]

/-- **The pair rules hold along every reconstructed journey.** No leg follows
    one it may not: a wait is followed only by a ride boarding at its station,
    and no ride runs straight into a ride in another kind of vehicle. From the
    enumeration alone; no score is compared. -/
theorem backLegs_pairsOk (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 : Nat) :
    ∀ fuel i l, pairsOk tb (backLegs tb v bpD s0 fuel i l) = true := by
  intro fuel
  induction fuel with
  | zero => intro i l; simp [backLegs, pairsOk]
  | succ fuel ih =>
    intro i l
    unfold backLegs
    by_cases hok : legOk tb s0 i l bpD[i * tb.legs.size + l]! = true
    · by_cases hd : bpD[i * tb.legs.size + l]! ≥ i + 1
      · simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, if_true, pairsOk]
      · cases ha : argFrom tb v s0 (i - bpD[i * tb.legs.size + l]!) l with
        | none => simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha, pairsOk]
        | some a =>
          simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha]
          have hih := ih (i - bpD[i * tb.legs.size + l]!) a
          rcases backLegs_head tb v bpD s0 fuel (i - bpD[i * tb.legs.size + l]!) a with hnil | ⟨rest, hrest⟩
          · rw [hnil]; simp [pairsOk]
          · rw [hrest] at hih ⊢
            simp only [pairsOk, Bool.and_eq_true]
            exact ⟨(argFrom_mayFollow ha).2.2, hih⟩
    · simp only [hok, Bool.not_false, if_true, pairsOk]

/-- **Every leg of a reconstructed journey is one the tables admit**, where it
    lies: a station leg begins where the fixes reach its station. -/
theorem backLegs_legsOk (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 : Nat) :
    ∀ fuel i l, legsOk tb s0 i (backLegs tb v bpD s0 fuel i l) = true := by
  intro fuel
  induction fuel with
  | zero => intro i l; simp [backLegs, legsOk]
  | succ fuel ih =>
    intro i l
    unfold backLegs
    by_cases hok : legOk tb s0 i l bpD[i * tb.legs.size + l]! = true
    · by_cases hd : bpD[i * tb.legs.size + l]! ≥ i + 1
      · simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, if_true, legsOk,
          Bool.and_self]
      · cases ha : argFrom tb v s0 (i - bpD[i * tb.legs.size + l]!) l with
        | none =>
          simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha, legsOk, Bool.and_self]
        | some a =>
          simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha, legsOk,
            Bool.true_and]
          exact ih _ a
    · simp only [hok, Bool.not_false, if_true, legsOk]

/-- A reconstructed journey never runs past its window: its legs' minutes sum
    to at most the minutes up to where it ends. With every journey minute
    holding a leg (the assembler refuses a day where one does not), the legs
    tile the window exactly. -/
theorem backLegs_len (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 : Nat) :
    ∀ fuel i l, ((backLegs tb v bpD s0 fuel i l).map (·.2)).sum ≤ i + 1 := by
  intro fuel
  induction fuel with
  | zero => intro i l; simp [backLegs]
  | succ fuel ih =>
    intro i l
    unfold backLegs
    by_cases hok : legOk tb s0 i l bpD[i * tb.legs.size + l]! = true
    · have hle : bpD[i * tb.legs.size + l]! ≤ i + 1 := by
        have := hok
        simp only [legOk, Bool.and_eq_true, decide_eq_true_eq] at this
        exact this.1.2
      by_cases hd : bpD[i * tb.legs.size + l]! ≥ i + 1
      · simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, if_true, List.map_cons,
          List.map_nil, List.sum_cons, List.sum_nil]
        omega
      · cases ha : argFrom tb v s0 (i - bpD[i * tb.legs.size + l]!) l with
        | none =>
          simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha, List.map_cons,
            List.map_nil, List.sum_cons, List.sum_nil]
          omega
        | some a =>
          simp only [hok, Bool.not_true, Bool.false_eq_true, if_false, hd, ha, List.map_cons,
            List.sum_cons]
          have := ih (i - bpD[i * tb.legs.size + l]!) a
          omega
    · simp only [hok, Bool.not_false, if_true, List.map_nil, List.sum_nil]; omega

/-- The leg a journey over a window of `w` minutes ends in: the best, with the
    last-leg prior, among the legs a journey may end in (`mayEnd`). -/
def lastLeg (tb : Tables) (v : FloatArray) (w : Nat) : Option Nat :=
  let L := tb.legs.size
  firstBest ((List.range L).filter fun c => tb.mayEnd.getD c true)
    fun c => v.get! ((w - 1) * L + c) + tb.last[c]!

/-- A journey ends in a leg it may end in: never a wait. -/
theorem lastLeg_mayEnd {tb : Tables} {v : FloatArray} {w l : Nat}
    (h : lastLeg tb v w = some l) : tb.mayEnd.getD l true = true := by
  have hm := firstBest_mem h
  simp only [List.mem_filter] at hm
  exact hm.2

/-- The walk back over a window of `w` minutes from its last leg; empty
    where no leg may end the journey. -/
def pathFrom (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 w : Nat) :
    Option Nat → List (Nat × Nat)
  | some l => backLegs tb v bpD s0 w (w - 1) l
  | none => []

theorem pathFrom_legal (tb : Tables) (v : FloatArray) (bpD : Array Nat) (s0 w : Nat)
    (o : Option Nat) (ho : ∀ l, o = some l → tb.mayEnd.getD l true = true) :
    pairsOk tb (pathFrom tb v bpD s0 w o) = true ∧
    legsOk tb s0 (w - 1) (pathFrom tb v bpD s0 w o) = true ∧
    (∀ l d rest, pathFrom tb v bpD s0 w o = (l, d) :: rest → tb.mayEnd.getD l true = true) := by
  cases o with
  | none => exact ⟨rfl, rfl, fun l d rest h => by simp [pathFrom] at h⟩
  | some l0 =>
    refine ⟨backLegs_pairsOk tb v bpD s0 w (w - 1) l0, backLegs_legsOk tb v bpD s0 w (w - 1) l0, ?_⟩
    intro l d rest hpath
    simp only [pathFrom] at hpath
    rcases backLegs_head tb v bpD s0 w (w - 1) l0 with hnil | ⟨r, hr⟩
    · rw [hnil] at hpath; exact absurd hpath (by simp)
    · rw [hr] at hpath
      have hl : l0 = l := by
        have := congrArg (fun p => p.headD (0, 0)) hpath
        simpa using congrArg Prod.fst this
      exact hl ▸ ho l0 rfl

/-- The decoded journey over `[s0, e]`, last leg first: the sweep, its last
    leg, then the walk back. Empty where no leg path fits the window. -/
def legsPathRev (tb : Tables) (s0 e : Nat) : List (Nat × Nat) :=
  let w := e + 1 - s0
  let r := sweep tb s0 w
  pathFrom tb r.1 r.2 s0 w (lastLeg tb r.1 w)

/-- The decoded journey over `[s0, e]` as its legs, first to last: `(leg,
    length)`. -/
def legsPath (tb : Tables) (s0 e : Nat) : Array (Nat × Nat) :=
  (legsPathRev tb s0 e).reverse.toArray

/-- **Every decoded journey is legal**, whatever the scores were:

* each leg follows only a leg that `mayFollow` admits (a wait is followed only
  by a ride boarding at its station; no ride runs straight into a ride in
  another kind of vehicle);
* each leg is at least a minute, no longer than `maxJ` and inside the window, a
  station leg beginning where the fixes reach its station;
* its last leg is one a journey may end in — never a wait. -/
theorem legsPathRev_legal (tb : Tables) (s0 e : Nat) :
    pairsOk tb (legsPathRev tb s0 e) = true ∧
    legsOk tb s0 (e + 1 - s0 - 1) (legsPathRev tb s0 e) = true ∧
    (∀ l d rest, legsPathRev tb s0 e = (l, d) :: rest → tb.mayEnd.getD l true = true) :=
  pathFrom_legal tb _ _ s0 _ _ fun _ h => lastLeg_mayEnd h

/-- The decoded journey over `[s0, e]` as a state per minute: the outer indices
    of its legs. -/
def legsOf (tb : Tables) (s0 e : Nat) : Array Nat := Id.run do
  let mut out := Array.replicate (e + 1 - s0) 0
  let mut k := 0
  for (l, d) in legsPath tb s0 e do
    for _ in [0:d] do
      if k < out.size then out := out.set! k tb.legs[l]!
      k := k + 1
  return out

/-- One leg's terms along a given leg path. -/
structure LegScore where
  leg : Nat
  start : Nat
  d : Nat
  /-- The first-leg prior with its context, or the transition from the leg before. -/
  prev : Float
  emit : Float
  entry : Float
  /-- The board station against the fix before the leg (`Tables.boardAt`). -/
  board : Float
  cell : Float
  expectedMin : Float
  /-- The cell's parts: the duration term (the pair's density where the leg
      has a pair, else the slot's generic prior), the segment terms, and the
      calling evidence (`stopTerm`). -/
  cellDur : Float
  cellSeg : Float
  cellStop : Float
  deriving Repr

/-- `legCell`'s parts, in its order: duration, segment terms, calling evidence. -/
def legCellParts (tb : Tables) (l d e : Nat) : Float × Float × Float :=
  let slot := tb.legSlot[l]!
  let base := tb.legDur.get! ((slot * tb.maxJ + (d - 1)) * tb.T + e)
  let generic := tb.durBaseF.get! (slot * tb.maxJ + (d - 1))
  let exp := tb.expectedMin.get! (l * tb.T + e)
  let dur := if exp == negInf then generic else pairLogPdf (Verified.FloatConst.natToFloat d) exp
  (dur, base - generic, stopTerm tb l d e)

/-- The legs of a path from `s0`, each with its terms, and the total with the
    last-leg prior: the debugger's view of a journey, decoded or forced. -/
def scoreLegs (tb : Tables) (s0 : Nat) (legs : Array (Nat × Nat)) : Array LegScore × Float := Id.run do
  let B := tb.nBase
  let T := tb.T
  let mut out : Array LegScore := #[]
  let mut total := HALF - HALF
  let mut start := s0
  let mut prevLeg : Option Nat := none
  for (l, d) in legs do
    let e := start + d - 1
    let prev := match prevLeg with
      | none => tb.first[l]! + tb.firstCtx.get! (l * T + s0)
      | some a => if a == l then negInf else tb.trans.get! ((start * B + tb.baseOf[a]!) * B + tb.baseOf[l]!)
    let b := tb.baseOf[l]!
    let emit := tb.emitPre.get! (b * (T + 1) + e + 1) - tb.emitPre.get! (b * (T + 1) + start)
    let entry := tb.entry.get! (b * T + start)
    let cell := legCell tb l d e
    let (cellDur, cellSeg, cellStop) := legCellParts tb l d e
    let board := if tb.boardAt.size == 0 then HALF - HALF else tb.boardAt.get! (l * T + start)
    out := out.push { leg := l, start, d, prev, emit, entry, board, cell, expectedMin := tb.expectedMin.get! (l * T + e),
                      cellDur, cellSeg, cellStop }
    total := total + prev + emit + entry + board + cell
    start := e + 1
    prevLeg := some l
  match prevLeg with
  | some l => total := total + tb.last[l]!
  | none => pure ()
  return (out, total)

/-- The outer path with every journey segment replaced by its legs; `isJ`
    names the journey states (two, so a long journey can be two in a row). -/
def expand (tb : Tables) (path : Array Nat) (isJ : Nat → Bool := (· == tb.journey)) : Array Nat := Id.run do
  let mut out := path
  let mut i := 0
  while i < path.size do
    if isJ path[i]! then
      let mut j := i
      while j + 1 < path.size && isJ path[j + 1]! && path[j + 1]! == path[i]! do j := j + 1
      let legs := legsOf tb i j
      for k in [0:legs.size] do
        out := out.set! (i + k) legs[k]!
      i := j + 1
    else
      i := i + 1
  return out

/-- The leg each minute inside a journey came from (`none` outside one), the
    companion of `expand` for what a leg knows and its base state does not. -/
def expandLegs (tb : Tables) (path : Array Nat) (isJ : Nat → Bool := (· == tb.journey)) : Array (Option Nat) := Id.run do
  let mut out : Array (Option Nat) := Array.replicate path.size none
  let mut i := 0
  while i < path.size do
    if isJ path[i]! then
      let mut j := i
      while j + 1 < path.size && isJ path[j + 1]! && path[j + 1]! == path[i]! do j := j + 1
      let mut k := i
      for (l, n) in legsPath tb i j do
        for _ in [0:n] do
          if k ≤ j then out := out.set! k (some l)
          k := k + 1
      i := j + 1
    else
      i := i + 1
  return out

-- One leg state, three minutes, emissions 1 a minute, a flat cell of 0: the
-- journey of three minutes scores first + 3 + last, and its legs are the leg.
private def one : Tables :=
  { T := 3, maxJ := 3, journey := 9, legs := #[4], baseOf := #[0], nBase := 1
    legSlot := #[0], nSlots := 1
    emitPre := FloatArray.mk #[0, 1, 2, 3]
    entry := FloatArray.mk #[0, 0, 0]
    legDur := Verified.FloatConst.floats 9 0
    trans := Verified.FloatConst.floats 3 negInf
    first := #[-1], last := #[-2], firstCtx := FloatArray.mk #[0, 0, 0]
    reachStarts := #[#[]], reachMask := Array.replicate 3 true
    expectedMin := Verified.FloatConst.floats 3 negInf
    durBaseF := Verified.FloatConst.floats 3 0
    pairOk := #[true] }
#guard (best one).get! (2 * 3 + 2) == 0
#guard legsOf one 0 2 == #[4, 4, 4]
#guard expandLegs one #[9, 9, 9] == #[some 0, some 0, some 0]
#guard expandLegs one #[4, 9, 9] (· == 9) == #[none, some 0, some 0]
#guard expand one #[9, 9, 9] == #[4, 4, 4]
-- A paired leg on the same base, reachable only at minute 1: a journey over
-- all three minutes cannot use it; over minutes 1–2 it can, and its cell is
-- the pair's density at its expected time in place of the generic prior (−5).
private def paired : Tables :=
  { one with
    legs := #[4, 4]
    baseOf := #[0, 0]
    legSlot := #[0, 0]
    first := #[-1, -1]
    last := #[-2, -2]
    firstCtx := Verified.FloatConst.floats 6 0
    reachStarts := #[#[], #[1]]
    reachMask := #[true, true, true, false, true, false]
    expectedMin := FloatArray.mk #[negInf, negInf, negInf, negInf, negInf, 2]
    durBaseF := FloatArray.mk #[-5, -5, -5]
    pairOk := Array.replicate 4 true }
#guard (legsOf paired 0 2) == #[4, 4, 4]
#guard Float.abs ((best paired).get! (1 * 3 + 2) - (-1 + 2 - 2 + 5 + pairLogPdf 2 2)) < 1e-9
-- The same with the own scores tabled, as the server runs it.
#guard (legsOf (withOwn paired) 0 2) == #[4, 4, 4]
#guard Float.abs ((best (withOwn paired)).get! (1 * 3 + 2) - (-1 + 2 - 2 + 5 + pairLogPdf 2 2)) < 1e-9

end Verified.Hsmm.Journey
