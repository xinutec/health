import Verified.FloatConst

/-!
# The journey's inner pass

A journey is one outer-trellis segment whose cell is the best leg path over its
window: `Spec.bestEnd` of the leg problem (`T' = maxJ`, leg states, first-leg
prior, leg matrix, level-free segment cell). One forward sweep from `s0` gives
every end before `s0 + maxJ`; `best` sweeps from every start into a `maxJ × T`
table, the journey cells the outer decoder reads.

This is the fast program: `Float` scores, tabled own scores, a hoisted
transition, machine indices. It carries no theorem. `JourneyPath` holds the
pass that names a decoded journey's legs, proved sound, and every decoded
journey's score here is held against its score there.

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
      `t` the new leg's first minute. No base follows itself: the diagonal is
      `−∞`, which the sweep's hoisted transition relies on. -/
  trans : FloatArray
  /-- Per leg, `log P(first leg)` and `log P(last leg)`. -/
  first : Array Float
  last : Array Float
  /-- Per leg `l`, `firstCtx[l * T + t]`: the chain context of a journey
      beginning in `l` at `t` — a train's fix-anchored boarding term; what the
      flat model charges on a stay → train transition. -/
  firstCtx : FloatArray
  /-- Per leg, whether it boards at a station (a wait's, a `train L@σ`'s).
      Such a leg begins only at its `reachStarts` — nowhere, when it has
      none; any other leg begins at any minute. -/
  stationLeg : Array Bool
  /-- Per station leg, the minutes it may begin at, sorted; unread for any
      other leg. -/
  reachStarts : Array (Array Nat)
  /-- `reachMask[l * T + t]`: whether leg `l` may begin at `t`. -/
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
  /-- `best`'s table once computed (`cell[(d - 1) * T + e]`), for the path
      debugger; empty until then. -/
  cell : FloatArray := FloatArray.empty
  /-- The day is in progress and ends at its last observation: a leg ending
      there is still under way, and `legDur` there holds the duration prior of
      one that is (`Assemble.durPriorOpen`). -/
  openEnd : Bool := false
  /-- `durOpenF[slot * maxJ + (d - 1)]`: that prior, for the debugger's parts. -/
  durOpenF : FloatArray := FloatArray.empty

/-- Whether leg `l` may begin at any minute: it boards at no station. -/
@[inline] def Tables.free (tb : Tables) (l : Nat) : Bool := !tb.stationLeg[l]!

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

/-- Whether a leg ending at `e` is still under way: the last minute of a day
    in progress. -/
@[inline] def Tables.openAt (tb : Tables) (e : Nat) : Bool := tb.openEnd && e + 1 == tb.T

/-- What a leg still under way takes back: the last-leg prior its journey's
    cell adds, as a journey under way has no last leg yet. A leg no journey
    ends in keeps its `−∞`. -/
@[inline] def openTerm (tb : Tables) (l e : Nat) : Float :=
  if tb.openAt e then
    let p := tb.last[l]!
    if p == negInf then ZERO else ZERO - p
  else ZERO

/-- The leg's cell: its slot's cell, with the generic duration prior replaced
    by the pair's ride-time density where the leg has a pair at `e`, and its
    calling evidence (`stopTerm`). A leg still under way has no pair: where
    the fixes put it now is not where the ride ends. -/
@[inline] def legCell (tb : Tables) (l d e : Nat) : Float :=
  let slot := tb.legSlot[l]!
  let base := tb.legDur.get! ((slot * tb.maxJ + (d - 1)) * tb.T + e)
  let exp := tb.expectedMin.get! (l * tb.T + e)
  let cell := if exp == negInf || tb.openAt e then base
    else base - tb.durBaseF.get! (slot * tb.maxJ + (d - 1)) + pairLogPdf (Verified.FloatConst.natToFloat d) exp
  cell + stopTerm tb l d e + openTerm tb l e

/-- Leg `l`'s own score over the `d` minutes ending at `e`, whatever came
    before it: its emissions, entry prior, board term and cell. -/
@[inline] def ownScore (tb : Tables) (l d e : Nat) : Float :=
  let T := tb.T
  let start := e + 1 - d
  let b := tb.baseOf[l]!
  let emit := tb.emitPre.get! (b * (T + 1) + e + 1) - tb.emitPre.get! (b * (T + 1) + start)
  let board := if tb.boardAt.size == 0 then ZERO else tb.boardAt.get! (l * T + start)
  emit + tb.entry.get! (b * T + start) + board + legCell tb l d e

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
    `ownBase` is `(slot * T + e) * maxJ` in `Own.free`. -/
def bestOwn (m own : FloatArray) (firstPrev : Float) (mBase ownBase i dMax : Nat) : Float :=
  let b := bestOwnGo m own (mBase + i - 1).toUSize ownBase.toUSize (min dMax i).toUSize negInf
  if dMax < i + 1 || firstPrev == negInf then b else
  let cand := firstPrev + fgetU own (ownBase + i).toUSize
  if cand > b then cand else b

/-- The paired leg `l`'s best length ending at `e = s0 + i`, over its tabled own
    scores (`Own.paired`): its starts from the `k`-th on, while they are at or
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

/-- The hoisted transition's maximum over the bases `ba … B - 1` into a leg:
    each base's best free leg (`b1`) plus the transition at `ti`
    (`trans[((e + 1) * B + ba) * B + bl]`, one row of `B` further per base).
    The leg's own base adds nothing: no base follows itself, `trans`'s
    diagonal is `−∞`. Indices in `USize` (`fgetU`). -/
partial def transGo (b1 trans : FloatArray) (ba B ti : USize) (best : Float) : Float :=
  if ba ≥ B then best else
  let va := fgetU b1 ba
  if va == negInf then transGo b1 trans (ba + 1) B (ti + B) best else
  let cand := va + fgetU trans ti
  transGo b1 trans (ba + 1) B (ti + B) (if cand > best then cand else best)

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

/-- The legs' own scores (`ownScore`), tabled for the sweeps: read once per
    candidate where the terms would be summed again. -/
structure Own where
  /-- Per free-starting leg (a base leg: no board station), its slot in
      `free`; unread for a station leg. -/
  slot : Array Nat
  /-- `free[(slot * T + e) * maxJ + (d - 1)]`: the leg's own score over `d`
      minutes ending at `e`; `−∞` before the day. Ordered for the sweep's
      length loop. -/
  free : FloatArray
  /-- Per board-station leg `l`, `paired[l][k * maxJ + (d - 1)]`: its own score
      over `d` minutes from its `k`-th start; `−∞` past the day. Empty for a
      free leg. -/
  paired : Array FloatArray

/-- The own scores of the legs that begin at `fromStart` or later, which is
    all the sweeps from `fromStart` on read. The rest stay `−∞`. -/
def Own.of (tb : Tables) (fromStart : Nat) : Own := Id.run do
  let L := tb.legs.size
  let T := tb.T
  let freeLegs := (Array.range L).filter tb.free
  let mut slot : Array Nat := Array.replicate L 0
  for (l, k) in freeLegs.zipIdx do slot := slot.set! l k
  let mut free := Verified.FloatConst.floats (freeLegs.size * tb.maxJ * T) negInf
  for (l, k) in freeLegs.zipIdx do
    for d in [1 : tb.maxJ + 1] do
      for e in [fromStart + d - 1 : T] do
        free := free.set! ((k * T + e) * tb.maxJ + (d - 1)) (ownScore tb l d e)
  let paired := (Array.range L).map fun l => Id.run do
    let starts := tb.reachStarts[l]!
    let mut po := Verified.FloatConst.floats (starts.size * tb.maxJ) negInf
    for (start, k) in starts.zipIdx do
      if start < fromStart then continue
      for d in [1 : tb.maxJ + 1] do
        let e := start + d - 1
        if e ≥ T then break
        po := po.set! (k * tb.maxJ + (d - 1)) (ownScore tb l d e)
    return po
  return { slot, free, paired }

/-- Leg `l`'s best length ending at `e = s0 + i` (`firstAt`: its first start
    in the window). -/
def legBest (tb : Tables) (own : Own) (m : FloatArray) (firstAt : Array Nat) (s0 w i l : Nat) : Float :=
  let e := s0 + i
  let starts := tb.reachStarts[l]!
  let firstPrev := tb.first[l]! + tb.firstCtx.get! (l * tb.T + s0)
  if tb.free l then
    bestOwn m own.free firstPrev (l * w) ((own.slot[l]! * tb.T + e) * tb.maxJ) i (min tb.maxJ (i + 1))
  else
    bestPairedGo m own.paired[l]! starts firstPrev (l * w).toUSize i.toUSize e.toUSize
      tb.maxJ.toUSize firstAt[l]!.toUSize negInf

/-- The sweep from `s0` over `w` minutes: `V[i * L + l]`, the best path over
    `[s0, s0 + i]` ending in leg `l`. -/
def sweep (tb : Tables) (own : Own) (pre : Pre) (s0 w : Nat) : FloatArray := Id.run do
  let L := tb.legs.size
  let B := tb.nBase
  let mut v := Verified.FloatConst.floats (w * L) negInf
  -- `m[l * w + k]`: the best path ending at `s0 + k` in a leg other than `l`,
  -- plus the transition into `l` at `s0 + k + 1` — by leg then minute, so a
  -- leg's length loop walks it backwards in order.
  let mut m := Verified.FloatConst.floats (w * L) negInf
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
    tb.free l || (firstAt[l]! < starts.size && starts[firstAt[l]!]! < s0 + w)
  for i in [0:w] do
    let e := s0 + i
    for l in live do
      v := v.set! (i * L + l) (legBest tb own m firstAt s0 w i l)
    -- The hoisted transition into each leg that may begin at `e + 1`. The price
    -- depends on bases alone, so each base's best free leg stands for all
    -- (`x ↦ x + t` is monotone); restricted legs only where they may precede.
    if i + 1 < w then
      let mut b1 := Verified.FloatConst.floats B negInf
      for a in live do
        if pre.restricted[a]! then continue
        let va := v.get! (i * L + a)
        let ba := tb.baseOf[a]!
        if va > b1.get! ba then b1 := b1.set! ba va
      for l in pre.startersAt[e + 1]! do
        let bl := tb.baseOf[l]!
        let mut best := transGo b1 tb.trans 0 B.toUSize ((e + 1) * B * B + bl).toUSize negInf
        for a in pre.into[l]! do
          let va := v.get! (i * L + a)
          if va == negInf then continue
          let cand := va + tb.trans.get! (((e + 1) * B + tb.baseOf[a]!) * B + bl)
          if cand > best then best := cand
        m := m.set! (l * w + i) best
  return v

/-- `best`'s table with the sweeps from `start` on, the cells of earlier starts
    taken from `prev` (an earlier day's table of the same shape; otherwise `−∞`):
    every journey ending at `f` or later starts at `f + 1 − maxJ` or later. -/
def bestFrom (tb : Tables) (start : Nat) (prev : FloatArray) : FloatArray := Id.run do
  let L := tb.legs.size
  let T := tb.T
  let mut out := if start == 0 || prev.size != tb.maxJ * T
    then Verified.FloatConst.floats (tb.maxJ * T) negInf else prev
  let pre := prep tb
  let own := Own.of tb start
  for s0 in [start:T] do
    let w := min tb.maxJ (T - s0)
    let v := sweep tb own pre s0 w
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

end Verified.Hsmm.Journey
