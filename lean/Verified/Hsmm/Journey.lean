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

/-- Which walk a leg is. A dark minute pays its share of the way between the
    fixes either side of its gap, as its own mode would cover it; across a gap
    that holds a ride most of that way is the ride's, and a walk beside it would
    pay a train's distance. So a walk is a leg for each thing its ends say. -/
inductive Walk where
  /-- No walk. -/
  | none
  /-- It holds a fix and follows no ride whose end is known. Its dark end pays the way
      on foot to the station it leads to (`tailBack`). -/
  | lit
  /-- It holds a fix and leaves the station a ride ended at. Its dark ends pay the way
      from there (`leadBack`) and to the one it leads to; a train of a known line
      seldom comes next (`AGAIN`): a change of trains is `at`. -/
  | left
  /-- It holds none, follows no ride whose end is known, and leads to no known
      station: it pays its share. -/
  | dark
  /-- It holds none and leaves the station a ride ended at, for no other train: it
      pays its share. -/
  | off
  /-- It holds none, follows no ride and leads to a station: it pays the way there
      from where he was last seen (`toWay`). -/
  | to
  /-- It holds none, and lies at the station the ride before ended at until the
      next one leaves: it has no way to pay. -/
  | at
  deriving Inhabited, BEq

/-- Whether the walk holds a fix. -/
@[inline] def Walk.lights (k : Walk) : Bool := k == .lit || k == .left

/-- Where a platform wait's fixes put him against its station. -/
structure Standing where
  /-- Prefix sums over the minutes of its fixes' weights, `1 / variance`, and of
      their weighted positions, in local metres. -/
  w : FloatArray
  wx : FloatArray
  wy : FloatArray
  /-- Per leg, the places of a wait's station in the same frame; empty for any other. -/
  places : Array (Array (Float × Float))
  /-- How far from its place a wait lies, the variance per axis (m²). -/
  spread : Float
  /-- The share of waits that lie anywhere within reach of it: a large station's
      platforms can be far from the point it has on the map. -/
  apart : Float
  /-- The reach of a station, squared (m²). -/
  reach2 : Float
  /-- `share[t]` sums, before minute `t`, a waiting minute's share of its gap. -/
  share : FloatArray
  /-- Per minute, the minutes up to and with the last fix by then; 0 for none. -/
  litTo : Array Nat
  deriving Inhabited

/-- A change of trains takes steps: so many as a rule, that spread below and above it
    (log-normal). Fewer or more pay by it, at worst `least` and `most`: so much less
    likely than another reading of the minutes. `row` is its minutes' in `changeDur`. -/
structure Change where
  steps : Float
  below : Float
  least : Float
  above : Float := 1
  most : Float := 0
  row : Nat := 0
/-- Across the platform 11 to 99, seven changes; a few steps the watch may miss. -/
def ACROSS : Change := { steps := 26, below := 0.75, least := -3.3 }
/-- To another line's platform, 87 to 346 steps in 72 changes and 626 in one. -/
def ON_FOOT : Change := { steps := 212, below := 0.4, least := -10, above := 0.25, most := -5.3 }
/-- To another train of the same line (`Served.changesWithin`), 24 to 302 steps in 43
    changes: beside one law for both worth 29 nats with its minutes
    (`JourneyBuild.SAME_MIN`), held out by day. -/
def ON_FOOT_SAME : Change := { steps := 158, below := 0.35, least := -10, above := 0.35, most := -5.3, row := 2 }
/-- The share of those where there can be any. -/
def SAME_LINE : Float := 0.37

/-- Where a change of trains leads: to another line, to that or another train of the
    same one, to or from the far platforms. -/
inductive Leads where
  | another
  | either
  | far
  deriving Inhabited, BEq
/-- To or from the far platforms of a line built long and deep (`JourneyBuild.FAR_LINE`),
    352 to 801 steps in 15 changes: worth 46 nats beside one law for all, held out by day. -/
def ON_FOOT_FAR : Change := { steps := 530, below := 0.2, least := -10, above := 0.2, most := -5.3, row := 1 }
/-- What a walk that leaves a station (`Walk.left`) pays to lead to a train of a known
    line after all, beside what any walk pays: 5 of 350 did, out and back or on to
    another station. -/
def AGAIN : Float := -2.9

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
  /-- Per base `b`, `emitPre[b * (T + 1) + t]` sums its minute emissions before
      `t`; after the bases, the walk's without its share of a gap. -/
  emitPre : FloatArray
  /-- Per leg, its row of `emitPre`; empty: its base's. -/
  emitRow : Array Nat := #[]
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
  /-- `lastCtx[l * T + e]`: what a journey pays to end in leg `l` at `e` beside
      that, as `firstCtx` where it begins; empty: nothing. -/
  lastCtx : FloatArray := FloatArray.empty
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
  /-- The variance about `expectedMin` (`StationChain.rideLaw`); 0 where there is none. -/
  expectedVar : FloatArray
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
  /-- Per leg, its row in the calling evidence (`StationStops`): 0 for a leg that is
      no train, else its line's, counted from 1. Empty: no term. -/
  stopRow : Array Nat := #[]
  /-- `stopBegun[(r - 1) * (T + 1) + t]`: the evidence of the passes begun before
      minute `t`, `stopOver` of those over before it, and `stopStood` of the stands
      before it (`StationStops.sums`). -/
  stopBegun : FloatArray := FloatArray.empty
  stopOver : FloatArray := FloatArray.empty
  stopStood : FloatArray := FloatArray.empty
  /-- `alightName[l * T + e]`: the station the fixes put the leg's end at,
      `none` where no served station of its line is within reach. -/
  alightName : Array (Option String) := #[]
  /-- Per leg and end minute, the pair's path along the line in metres and its
      calls between (`−∞` unknown); debug only, read by nothing that decides. -/
  pairPathM : FloatArray := FloatArray.empty
  pairCalls : FloatArray := FloatArray.empty
  /-- `boardAt[l * T + t]`: what a ride pays for the way from its station to its
      first fix, and a named line's to board at none; what the steps of the first
      minute of a ride or a wait add; 0 for any other leg. Empty: no term. -/
  boardAt : FloatArray := FloatArray.empty
  /-- The stations' names and places, by the numbers the tables below know them
      by less one, so two runs' tables can be matched by what they are. -/
  stationKey : Array (String × Float × Float) := #[]
  /-- Per leg, the station a ride or a wait begins at, counted from 1; 0 for a
      leg that begins at none. Empty: no term. -/
  boardOf : Array Nat := #[]
  /-- Per leg, the line a ride is on or a wait is for, counted from 1; 0 for none. -/
  lineOf : Array Nat := #[]
  /-- `endKey[l * T + e]`: how the ride ends, an index into `endKeys`; 0 for a
      leg that is no ride. -/
  endKey : Array Nat := #[]
  /-- The station a ride ends at, counted from 1 (0 for none), and the lines
      that train may itself have been, bit by bit. -/
  endKeys : Array (Nat × Nat) := #[(0, 0)]
  /-- Per way a ride ends, whether no fix shows its station: a change of trains, or
      nothing. Empty: none. -/
  endDark : Array Bool := #[]
  /-- `across[s * lines + (n - 1)]`: the lines whose trains stand at the platform of
      line `n`'s at station `s`, bit by bit. -/
  across : Array Nat := #[]
  lines : Nat := 0
  /-- `steps[t]`: his steps before minute `t`, and `uncounted[t]` the minutes before it
      nobody counted. Empty: nothing is asked of them. -/
  steps : FloatArray := FloatArray.empty
  uncounted : FloatArray := FloatArray.empty
  /-- Per leg that is a change of trains, where it leads, and the lines, bit by bit, the
      train before it may have been. Empty: to another line, after any. -/
  changeTo : Array Leads := #[]
  changeFrom : Array Nat := #[]
  /-- `endAt[l * T + e]`: what a ride pays to end in minute `e`: the way from its
      last fix to the station it ends at, or, a named line's, that the fixes put
      him at no station of it; 0 for any other leg. Empty: no term. -/
  endAt : FloatArray := FloatArray.empty
  /-- Per leg, which walk it is; empty: no leg is told apart. -/
  walk : Array Walk := #[]
  /-- `nextLit[t]`: the first minute from `t` on with a fix, `T` for none. -/
  nextLit : Array Nat := #[]
  /-- `leadBack[k * T + t]`: what a lit walk beginning in minute `t` after a ride
      that ended as `k` (`endKeys`) is given back for the dark it begins in. -/
  leadBack : FloatArray := FloatArray.empty
  /-- `tailBack[s * T + e]`: what one ending in minute `e`, before a ride or a
      wait begins at station `s`, is for the dark it ends in, and pays for how far
      from the station it ends. -/
  tailBack : FloatArray := FloatArray.empty
  /-- `toWay[s * T + e]`: what the way on foot from the last fix to station `s`
      costs a dark walk that ends there in minute `e`, and how far from it that is. -/
  toWay : FloatArray := FloatArray.empty
  /-- `best`'s table once computed (`cell[(d - 1) * T + e]`), for the path
      debugger; empty until then. -/
  cell : FloatArray := FloatArray.empty
  /-- The day is in progress and ends at its last observation: a leg ending
      there is still under way, and `legDur` there holds the duration prior of
      one that is (`Assemble.durPriorOpen`). -/
  openEnd : Bool := false
  /-- `durOpenF[slot * maxJ + (d - 1)]`: that prior, for the debugger's parts. -/
  durOpenF : FloatArray := FloatArray.empty
  /-- `ahead[l * maxJ + (d - 1)]`: what a ride still under way after `d` minutes is worth by
      the stations ahead of it, in place of that prior (`RideAhead`); 0 for any other leg.
      Empty: no term. -/
  ahead : FloatArray := FloatArray.empty
  /-- `changeDur[row * maxJ + (d - 1)]`: the duration prior of a change of trains
      (`Walk.at`), in place of a walk's; empty: it is a dark walk like the others. -/
  changeDur : FloatArray := FloatArray.empty
  /-- The waits against their stations; without it they may lie anywhere within
      reach. -/
  standing : Option Standing := none
  /-- Per leg, a change of trains, what the leaps that end at its station give back, summed
      before each minute; empty where none does. -/
  lagged : Array FloatArray := #[]

/-- Whether leg `l` is a change of trains with a duration of its own. -/
@[inline] def Tables.changes (tb : Tables) (l : Nat) : Bool :=
  tb.changeDur.size != 0 && tb.walk.getD l .none == .at

/-- Whether leg `l` may begin at any minute: it boards at no station. -/
@[inline] def Tables.free (tb : Tables) (l : Nat) : Bool := !tb.stationLeg[l]!

/-- The share of rides held up on the way, and by how many minutes on average. -/
def RIDE_HELD : Float := 0.1
def RIDE_HELD_MIN : Float := 1.9
/-- `0`, once: a literal in a branch is converted on every call. -/
private def ZERO : Float := 0
def HALF : Float := 0.5
def ONE : Float := 1
def TWO_PI : Float := 6.283185307179586

/-- `log P` of a ride of `d` minutes where one takes `expected` and varies by `var`;
    one held up on the way takes longer, none is hurried. -/
def pairLogPdf (d expected var : Float) : Float :=
  let off := d - expected
  let usual := (ONE - RIDE_HELD) / Float.sqrt (TWO_PI * var) * Float.exp (ZERO - HALF * off * off / var)
  let late := if off > ZERO then RIDE_HELD / RIDE_HELD_MIN * Float.exp (ZERO - off / RIDE_HELD_MIN) else ZERO
  Float.log (usual + late)

/-- The leg's calling evidence: the passes that begin after its first minute and are
    over before its last, and the stands in any of its minutes. None earns anything
    (`StationStops.Pay`). -/
@[inline] def stopTerm (tb : Tables) (l d e : Nat) : Float :=
  let r := tb.stopRow.getD l 0
  if r == 0 then ZERO else
  let row := (r - 1) * (tb.T + 1)
  min ZERO (tb.stopOver.get! (row + e) - tb.stopBegun.get! (row + (e + 2 - d)))
    + (tb.stopStood.get! (row + (e + 1)) - tb.stopStood.get! (row + (e + 1 - d)))

/-- What a journey ending in leg `l` at `e` adds to its legs. -/
@[inline] def Tables.lastAt (tb : Tables) (l e : Nat) : Float :=
  tb.last[l]! + (if tb.lastCtx.size == 0 then ZERO else tb.lastCtx.get! (l * tb.T + e))

/-- Whether a leg ending at `e` is still under way: the last minute of a day
    in progress. -/
@[inline] def Tables.openAt (tb : Tables) (e : Nat) : Bool := tb.openEnd && e + 1 == tb.T

/-- What a leg of `d` minutes still under way takes back: the last-leg prior its
    journey's cell adds, as a journey under way has no last leg yet, and a ride's
    generic prior for the stations ahead of it (`Tables.ahead`). A leg no journey ends
    in keeps its `−∞`. -/
@[inline] def openTerm (tb : Tables) (l d e : Nat) : Float :=
  if tb.openAt e then
    let p := tb.last[l]!
    (if p == negInf then ZERO else ZERO - p)
      + (if tb.ahead.size == 0 then ZERO else tb.ahead.get! (l * tb.maxJ + (d - 1)))
  else ZERO

/-- What a change pays for its steps over the minutes from `a` up to `b`, the last
    aboard and the first after it among them. A minute nobody counted may hold any
    that seem to be missing. -/
def Tables.changing (tb : Tables) (c : Change) (a b : Nat) : Float :=
  if tb.steps.size == 0 then ZERO else
  let b := min b tb.T
  let n := tb.steps.get! b - tb.steps.get! a
  let few := n < c.steps
  if (if few then tb.uncounted.get! b > tb.uncounted.get! a else c.most == ZERO) then ZERO else
  let z := Float.log ((n + ONE) / c.steps) / (if few then c.below else c.above)
  max (if few then c.least else c.most) (ZERO - HALF * z * z)

/-- What a change of trains of `d` minutes costs, its steps those from `a` up to `b`. -/
def Tables.change (tb : Tables) (to : Leads) (d a b : Nat) : Float :=
  let by_ := fun (c : Change) => tb.changeDur.get! (c.row * tb.maxJ + (d - 1)) + tb.changing c a b
  match to with
  | .another => by_ ON_FOOT
  | .either => Float.log ((ONE - SAME_LINE) * Float.exp (by_ ON_FOOT) + SAME_LINE * Float.exp (by_ ON_FOOT_SAME))
  | .far => by_ ON_FOOT_FAR

/-- What the leaps inside a change of trains give back that end at its station. -/
@[inline] def Tables.seenLate (tb : Tables) (l d e : Nat) : Float :=
  let back := tb.lagged.getD l FloatArray.empty
  if back.size == 0 then ZERO else back.get! (e + 1) - back.get! (e + 2 - d)

/-- The leg's cell: its slot's cell, with the generic duration prior replaced
    by the pair's ride-time density where the leg has a pair at `e`, or by a
    change of trains' own minutes and steps, and its calling evidence (`stopTerm`). A leg still under way has no pair: where
    the fixes put it now is not where the ride ends. -/
@[inline] def legCell (tb : Tables) (l d e : Nat) : Float :=
  let slot := tb.legSlot[l]!
  let base := tb.legDur.get! ((slot * tb.maxJ + (d - 1)) * tb.T + e)
  let exp := tb.expectedMin.get! (l * tb.T + e)
  let cell := if tb.openAt e then base
    else if exp != negInf then base - tb.durBaseF.get! (slot * tb.maxJ + (d - 1)) + pairLogPdf (Verified.FloatConst.natToFloat d) exp
      (tb.expectedVar.get! (l * tb.T + e))
    else if tb.changes l then
      base - tb.durBaseF.get! (slot * tb.maxJ + (d - 1)) + tb.change (tb.changeTo.getD l .another) d (e - d) (e + 2)
        + tb.seenLate l d e
    else base
  cell + stopTerm tb l d e + openTerm tb l d e

/-- What a wait over `[start, e]` pays for where its fixes lie: by how much less
    likely that makes their centre than one anywhere within reach of the station,
    and for the way across a gap inside it. Lying there earns nothing, since a walk
    through the station does too. -/
def Standing.at (s : Standing) (nextLit : Array Nat) (l start e : Nat) : Float :=
  let places := s.places.getD l #[]
  if places.isEmpty then ZERO else
  let first := nextLit[start]!
  let past := s.litTo[e]!
  let across := if first < past then s.share.get! past - s.share.get! first else ZERO
  let w := s.w.get! (e + 1) - s.w.get! start
  if w ≤ ZERO then across else
  let x := (s.wx.get! (e + 1) - s.wx.get! start) / w
  let y := (s.wy.get! (e + 1) - s.wy.get! start) / w
  let v := s.spread + ONE / w
  let r2 := places.foldl (fun r (a, b) => min r ((x - a) * (x - a) + (y - b) * (y - b))) Verified.FloatConst.posInf
  let there := s.reach2 / (v + v) * Float.exp (ZERO - r2 / (v + v))
  across + min ZERO (Float.log ((ONE - s.apart) * there + s.apart))

/-- What a leg's ends add: the station it boards at and, unless it is still under
    way, where it ends; for a wait, where it lies. -/
@[inline] def endsTerm (tb : Tables) (l d e : Nat) : Float :=
  let board := if tb.boardAt.size == 0 then ZERO else tb.boardAt.get! (l * tb.T + (e + 1 - d))
  let ends := if tb.endAt.size == 0 || tb.openAt e then ZERO else tb.endAt.get! (l * tb.T + e)
  let stands := match tb.standing with
    | some s => s.at tb.nextLit l (e + 1 - d) e
    | none => ZERO
  board + ends + stands

/-- Whether a walk over `[start, e]` holds a fix or not, as its leg says; a change
    of trains may do either. -/
@[inline] def isWalk (tb : Tables) (l start e : Nat) : Bool :=
  if tb.changes l then true else
  match tb.walk.getD l .none with
  | .none => true
  | k => (tb.nextLit[start]! ≤ e) == k.lights

/-- Leg `l`'s emissions over `[start, e]`. -/
@[inline] def emitOver (tb : Tables) (l start e : Nat) : Float :=
  let row := tb.emitRow.getD l tb.baseOf[l]! * (tb.T + 1)
  tb.emitPre.get! (row + e + 1) - tb.emitPre.get! (row + start)

/-- Leg `l`'s own score over the `d` minutes ending at `e`, whatever came
    before it: its emissions, entry prior, its two ends and its cell. -/
@[inline] def ownScore (tb : Tables) (l d e : Nat) : Float :=
  let T := tb.T
  let start := e + 1 - d
  if !isWalk tb l start e then negInf else
  emitOver tb l start e + tb.entry.get! (tb.baseOf[l]! * T + start) + endsTerm tb l d e + legCell tb l d e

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
    each base's best leg that is no ride (`b1`) plus the transition at `ti`
    (`trans[((e + 1) * B + ba) * B + bl]`, one row of `B` further per base).
    The leg's own base adds nothing: no base follows itself, `trans`'s
    diagonal is `−∞`. Indices in `USize` (`fgetU`). -/
partial def transGo (b1 trans : FloatArray) (ba B ti : USize) (best : Float) : Float :=
  if ba ≥ B then best else
  let va := fgetU b1 ba
  if va == negInf then transGo b1 trans (ba + 1) B (ti + B) best else
  let cand := va + fgetU trans ti
  transGo b1 trans (ba + 1) B (ti + B) (if cand > best then cand else best)

/-- What going from leg `a`, ending in minute `e`, into leg `l` adds: for the ways of
    the walk it begins or ends, and straight from a train into the next. -/
@[inline] def gapBack (tb : Tables) (a l e : Nat) : Float :=
  let k := tb.endKey.getD (a * tb.T + e) 0
  let lead := match tb.walk.getD l .none with
    | .left => tb.leadBack.get! (k * tb.T + (e + 1))
    | .none => if k == 0 then ZERO else tb.changing ACROSS e (e + 2)
    | _ => ZERO
  let s := tb.boardOf.getD l 0
  let from_ := tb.walk.getD a .none
  let tail := if s == 0 then ZERO else match from_ with
    | .lit | .left => tb.tailBack.get! ((s - 1) * tb.T + e)
    | .to => tb.toWay.get! ((s - 1) * tb.T + e)
    | _ => ZERO
  lead + tail + (if from_ == .left && tb.lineOf.getD l 0 != 0 then AGAIN else ZERO)

/-- What the hoisted transition needs from `pairOk`: `restricted` legs (a wait,
    followed only by a ride from its station; a dark walk), `into[l]` the
    restricted legs that may precede `l`, and `startersAt[t]` the legs that may
    begin at `t`. Other pairs are priced by their bases alone. -/
structure Pre where
  restricted : Array Bool
  into : Array (Array Nat)
  startersAt : Array (Array Nat)
  /-- `rideKey[e]`, `rideBase[e]`: the ways a ride ends in minute `e` and the
      base each is on, and `rideAt[a * T + e]` leg `a`'s place in them, counted
      from 1; 0 for a leg that is no ride. -/
  rideKey : Array (Array Nat)
  rideBase : Array (Array Nat)
  rideAt : Array Nat
  /-- `opens[k * L + l]` (`Tables.opens`). -/
  opens : Array Bool
  /-- The lit walks' legs. -/
  litWalks : Array Nat
  /-- `darkFor[e]`: how many minutes up to and with `e` have no fix, the most a
      dark walk ending there can last. -/
  darkFor : Array Nat

/-- How leg `a` ends in minute `e`, as `endKeys` lists it. -/
@[inline] def Tables.endOf (tb : Tables) (a e : Nat) : Nat := tb.endKey.getD (a * tb.T + e) 0

/-- Whether leg `l` may come straight after a leg that ended as `k`, 0 for one
    that is no ride. After a ride comes only a train across the platform there (or a
    wait for one), on a line the first cannot go on as: that one is the first train,
    standing, and to any other platform he walks. A dark walk by what it knows of the
    ride before it (`Walk`), a change of trains by its line too (`changeFrom`). -/
@[inline] def Tables.opens (tb : Tables) (k l : Nat) : Bool :=
  let (x, same) := tb.endKeys.getD k (0, 0)
  let y := tb.boardOf.getD l 0
  let n := tb.lineOf.getD l 0
  match tb.walk.getD l .none with
  | .lit | .dark => x == 0
  | .left | .off => x != 0 && !tb.endDark.getD k false
  | .to => k == 0
  | .at => k != 0 && x == y && same &&& tb.changeFrom.getD l same != 0
  | .none => k == 0 || (y != 0 && n != 0 && (x == 0 || x == y) && !same.testBit (n - 1)
      && same &&& tb.across.getD ((y - 1) * tb.lines + (n - 1)) 0 != 0)

/-- `opens` for two legs, `a` ending in minute `e`. -/
@[inline] def Tables.meets (tb : Tables) (a l e : Nat) : Bool := tb.opens (tb.endOf a e) l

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
  let mut rideKey : Array (Array Nat) := Array.replicate tb.T #[]
  let mut rideBase : Array (Array Nat) := Array.replicate tb.T #[]
  let mut rideAt := Array.replicate (L * tb.T) 0
  for a in [0:L] do
    for e in [0:tb.T] do
      let k := tb.endOf a e
      if k == 0 then continue
      let b := tb.baseOf[a]!
      match (List.range rideKey[e]!.size).find? fun i => rideKey[e]![i]! == k && rideBase[e]![i]! == b with
      | some i => rideAt := rideAt.set! (a * tb.T + e) (i + 1)
      | none =>
        rideKey := rideKey.modify e (·.push k)
        rideBase := rideBase.modify e (·.push b)
        rideAt := rideAt.set! (a * tb.T + e) rideKey[e]!.size
  let opens := (Array.range (tb.endKeys.size * L)).map fun i => tb.opens (i / L) (i % L)
  let darkFor := (tb.nextLit.zipIdx.foldl (fun (out, n) (lit, t) =>
    let n := if lit == t then 0 else n + 1
    (out.push n, n)) ((#[] : Array Nat), 0)).1
  return { restricted, into, startersAt, rideKey, rideBase, rideAt, opens, litWalks := (Array.range L).filter fun l => (tb.walk.getD l .none).lights, darkFor }

/-- The rides that end in minute `e` from the `j`-th on (`rideKey`), `r1` the best
    score of each, going on into leg `l` where it may follow them; `onto` what
    straight from a train into the next adds (`gapBack`). -/
partial def ridesGo (tb : Tables) (pre : Pre) (r1 : FloatArray) (keys bases : Array Nat)
    (l ti e : Nat) (lit : Bool) (onto : Float) (j : Nat) (best : Float) : Float :=
  if h : j < keys.size then
    let va := r1.get! j
    if va == negInf then ridesGo tb pre r1 keys bases l ti e lit onto (j + 1) best else
    let k := keys[j]
    if !pre.opens[k * tb.legs.size + l]! then ridesGo tb pre r1 keys bases l ti e lit onto (j + 1) best else
    let cand := va + tb.trans.get! (ti + bases[j]! * tb.nBase)
      + (if lit then tb.leadBack.get! (k * tb.T + (e + 1)) else onto)
    ridesGo tb pre r1 keys bases l ti e lit onto (j + 1) (if cand > best then cand else best)
  else best

/-- The restricted legs `from_` from the `j`-th on, their scores in `v` from `row`
    on, going on into leg `l`. -/
partial def intoGo (tb : Tables) (v : FloatArray) (row : Nat) (from_ : Array Nat)
    (l ti e j : Nat) (best : Float) : Float :=
  if h : j < from_.size then
    let a := from_[j]
    let va := v.get! (row + a)
    if va == negInf then intoGo tb v row from_ l ti e (j + 1) best else
    let cand := va + tb.trans.get! (ti + tb.baseOf[a]! * tb.nBase) + gapBack tb a l e
    intoGo tb v row from_ l ti e (j + 1) (if cand > best then cand else best)
  else best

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
def legBest (tb : Tables) (own : Own) (pre : Pre) (m : FloatArray) (firstAt : Array Nat) (s0 w i l : Nat) : Float :=
  let e := s0 + i
  let kind := tb.walk.getD l .none
  let longest := if kind == .none || kind.lights || tb.changes l then tb.maxJ else min tb.maxJ (pre.darkFor.getD e tb.maxJ)
  if longest == 0 then negInf else
  let starts := tb.reachStarts[l]!
  let firstPrev := tb.first[l]! + tb.firstCtx.get! (l * tb.T + s0)
  if tb.free l then
    bestOwn m own.free firstPrev (l * w) ((own.slot[l]! * tb.T + e) * tb.maxJ) i (min longest (i + 1))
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
      v := v.set! (i * L + l) (legBest tb own pre m firstAt s0 w i l)
    -- The hoisted transition into each leg that may begin at `e + 1`. The price
    -- depends on bases alone, so each base's best free leg stands for all
    -- (`x ↦ x + t` is monotone); restricted legs only where they may precede.
    if i + 1 < w then
      -- The legs that are no ride by base, and the rides by the way they end: a
      -- ride is on one base, so each is one candidate. The lit walks stand apart:
      -- what they pay depends on where they lead.
      let keys := pre.rideKey[e]!
      let bases := pre.rideBase[e]!
      let K := keys.size
      let mut riding := false
      let mut b0 := Verified.FloatConst.floats B negInf
      let mut r1 := Verified.FloatConst.floats K negInf
      for a in live do
        if pre.restricted[a]! then continue
        let va := v.get! (i * L + a)
        if va == negInf then continue
        let ba := tb.baseOf[a]!
        let x := pre.rideAt[a * tb.T + e]!
        if x == 0 then
          if va > b0.get! ba && !pre.litWalks.contains a then b0 := b0.set! ba va
        else
          riding := true
          if va > r1.get! (x - 1) then r1 := r1.set! (x - 1) va
      for l in pre.startersAt[e + 1]! do
        let bl := tb.baseOf[l]!
        let ti := (e + 1) * B * B + bl
        let mut best := negInf
        let kind := tb.walk.getD l .none
        if pre.opens[l]! then best := transGo b0 tb.trans 0 B.toUSize ti.toUSize best
        if riding then
          best := ridesGo tb pre r1 keys bases l ti e (kind == .left) (if kind == .none then tb.changing ACROSS e (e + 2) else ZERO) 0 best
        for a in pre.litWalks do
          let va := v.get! (i * L + a)
          if va != negInf && pre.opens[l]! then
            let cand := va + tb.trans.get! (ti + tb.baseOf[a]! * B) + gapBack tb a l e
            if cand > best then best := cand
        best := intoGo tb v (i * L) pre.into[l]! l ti e 0 best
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
        let c := v.get! (i * L + l) + tb.lastAt l (s0 + i)
        if c > b then b := c
      out := out.set! (i * T + (s0 + i)) b
  return out

/-- `best[(d - 1) * T + e]`: the best leg path over the journey of `d` minutes
    ending at `e`, with the last-leg prior; `−∞` where none fits. -/
def best (tb : Tables) : FloatArray := bestFrom tb 0 FloatArray.empty

/-! ## Guards -/

-- A wait whose two fixes lie 30 m from its station pays nothing; 300 m from it, the
-- share of waits apart; and across the dark minute between them, that minute's.
private def stood (x : Float) : Standing :=
  { w := ⟨#[0, 0.01, 0.01, 0.02]⟩, wx := ⟨#[0, 0.01 * x, 0.01 * x, 0.02 * x]⟩, wy := ⟨#[0, 0, 0, 0]⟩, places := #[#[(0, 0)], #[]]
    spread := 529, apart := 0.03, reach2 := 160000, share := ⟨#[0, 0, -9, -9]⟩, litTo := #[1, 1, 3] }
private def lits : Array Nat := #[0, 2, 2]
#guard (stood 30).at lits 0 0 0 == 0 && (stood 300).at lits 1 0 2 == 0
#guard (stood 300).at lits 0 0 0 < -3 && (stood 300).at lits 0 0 0 > -4
#guard (stood 30).at lits 0 0 2 == -9 && (stood 30).at lits 0 0 1 == 0 && (stood 30).at lits 0 1 2 == 0

end Verified.Hsmm.Journey
