import Verified.JsNum
/-!
# Per-minute HSMM states → stored segments

`groupStatesIntoSegments`: `decoded_days` stores the run-length compaction of the
decoder's per-minute states, which the fold and presence rollup read.

⚠ `endTs` is exclusive, the run's last minute + 60, not the next run's start,
which would stretch a segment across missing minutes. A run breaks on mode,
place or line: two adjacent train minutes on different lines are two rides.

Pure and total. UNPROVEN; the guards pin the run boundary and the `+ 60`.
-/

namespace Verified.HsmmSegments

/-- One decoded minute. -/
structure State where
  mode : String
  /-- `focus_places.id` for a stationary minute at a known place. -/
  placeId : Option Int
  /-- The named rail line, on a train minute the resolver could name. -/
  lineName : Option String
  deriving Inhabited, BEq, Repr

/-- One stored segment. `startTs` inclusive, `endTs` exclusive. -/
structure Segment where
  startTs : Int
  endTs : Int
  mode : String
  placeId : Option Int
  lineName : Option String
  deriving Inhabited, BEq, Repr

/-- Do two minutes belong to the same run? All three fields compared. -/
def sameState (a b : State) : Bool :=
  a.mode == b.mode && a.placeId == b.placeId && a.lineName == b.lineName

/-- Run-length compact the day; `none` on mismatched lengths, a caller bug the
host reports rather than a day missing its tail. -/
def groupStates (states : Array State) (timestamps : Array Int) : Option (Array Segment) :=
  if states.size != timestamps.size then none
  else if states.isEmpty then some #[]
  else Id.run do
    let mut out : Array Segment := #[]
    let mut runStart := 0
    for i in [1 : states.size + 1] do
      -- The run ends at the array's end (no state at `i`), or where the state changes.
      let ended := match states[i]?, states[runStart]? with
        | some a, some b => !(sameState a b)
        | _, _ => true
      if ended then
        -- `runStart < i ≤ size` and the two arrays are the same length.
        match states[runStart]?, timestamps[runStart]?, timestamps[i - 1]? with
        | some s, some t0, some t1 =>
          out := out.push
            { startTs := t0
              -- The last minute of this run plus 60, never the next run's start.
              endTs := t1 + 60
              mode := s.mode, placeId := s.placeId, lineName := s.lineName }
        | _, _, _ => pure ()
        runStart := i
    return some out

/-! ## Guards -/

private def st (m : String) (p : Option Int := none) (l : Option String := none) : State :=
  { mode := m, placeId := p, lineName := l }

#guard groupStates #[] #[] == some #[]
-- A length mismatch is refused, not compacted.
#guard groupStates #[st "walking"] #[] == none
#guard groupStates #[] #[0] == none

-- One minute becomes one segment ending 60s after it starts.
#guard (groupStates #[st "walking"] #[0]).map (·.map (·.endTs)) == some #[60]

-- Three like minutes collapse to one segment; endTs is the last minute + 60.
#guard (groupStates #[st "walking", st "walking", st "walking"] #[0, 60, 120]).map (·.size)
       == some 1
#guard (groupStates #[st "walking", st "walking", st "walking"] #[0, 60, 120]).map
       (·.map (·.endTs)) == some #[180]

-- A gap in the series does not stretch the segment. The first run ends at its
-- own last minute + 60 (120), not at the next run's start (600).
#guard (groupStates #[st "walking", st "walking", st "driving"] #[0, 60, 600]).map
       (·.map (fun s => (s.startTs, s.endTs))) == some #[(0, 120), (600, 660)]

-- Each field alone breaks a run.
#guard (groupStates #[st "stationary" (some 1), st "stationary" (some 2)] #[0, 60]).map (·.size)
       == some 2
#guard (groupStates #[st "train" none (some "Circle"), st "train" none (some "District")]
         #[0, 60]).map (·.size) == some 2
#guard (groupStates #[st "walking", st "driving"] #[0, 60]).map (·.size) == some 2

-- ...and identical fields do not.
#guard (groupStates #[st "stationary" (some 1), st "stationary" (some 1)] #[0, 60]).map (·.size)
       == some 1

-- A run that resumes after a different state is a third segment, not a merge
-- back into the first.
#guard (groupStates #[st "walking", st "driving", st "walking"] #[0, 60, 120]).map (·.size)
       == some 3

/-! ## A short wait beside a ride is part of the trip

The decode reports a platform wait as a stay; narratives fold a short one into
the adjacent walk or ride (most under ten minutes were narrated as movement,
most longer as stays). So a stay under `RIDE_WAIT_MAX_S` beside a train joins
the walk on its side, else the train; the decode is untouched. A short stop
between two pieces of an unnamed mainline ride joins them into one ride.
Between pieces of a named line it is left alone: the station chain's duration
term would re-line the joined ride. -/

def RIDE_WAIT_MAX_S : Int := 10 * 60

/-- Fold each short wait beside a train into its neighbour (see above). -/
def foldRideWaits (segs : Array Segment) : Array Segment := Id.run do
  let mut out : Array Segment := #[]
  let mut i := 0
  while h : i < segs.size do
    let s := segs[i]
    let prev := out.back?
    let next := segs[i + 1]?
    let isTrain := fun (x : Option Segment) => (x.map (·.mode == "train")).getD false
    let isWalk := fun (x : Option Segment) => (x.map (·.mode == "walking")).getD false
    let sameRide := match prev, next with
      | some p, some n => p.mode == "train" && n.mode == "train" && p.lineName == n.lineName
          && p.lineName == some "unknown_rail"
      | _, _ => false
    -- A wait the decoder decoded as one (the journey state's wait leg,
    -- marked in `lineName`) stands; the fold is for waits it could not.
    let decodedWait := s.mode == "stationary" && s.lineName == some "wait"
    if decodedWait then
      out := out.push s
      i := i + 1
    else if s.mode == "stationary" && s.endTs - s.startTs < RIDE_WAIT_MAX_S && sameRide then
      match next with
      | some n =>
        out := out.modify (out.size - 1) ({ · with endTs := n.endTs })
        i := i + 2
      | none => i := i + 1
    else if s.mode == "stationary" && s.endTs - s.startTs < RIDE_WAIT_MAX_S
        && (isTrain prev != isTrain next) then
      if isWalk prev || (isTrain prev && !isWalk next) then
        out := out.modify (out.size - 1) ({ · with endTs := s.endTs })
        i := i + 1
      else
        match next with
        | some n =>
          out := out.push { n with startTs := s.startTs }
          i := i + 2
        | none =>
          out := out.push s
          i := i + 1
    else
      out := out.push s
      i := i + 1
  return out

private def sg (a b : Int) (m : String) (l : Option String := none) : Segment := ⟨a, b, m, none, l⟩
-- Walk, an 8-minute wait, the ride: the wait joins the walk.
#guard foldRideWaits #[sg 0 600 "walking", sg 600 1080 "stationary", sg 1080 2000 "train" (some "M")]
  == #[sg 0 1080 "walking", sg 1080 2000 "train" (some "M")]
-- A wait after the ride joins the walk after it.
#guard foldRideWaits #[sg 0 900 "train" (some "M"), sg 900 1200 "stationary", sg 1200 2000 "walking"]
  == #[sg 0 900 "train" (some "M"), sg 900 2000 "walking"]
-- A wait after the ride with no walk beside it joins the ride.
#guard foldRideWaits #[sg 0 900 "train" (some "M"), sg 900 1200 "stationary", sg 1200 9000 "stationary"]
  == #[sg 0 1200 "train" (some "M"), sg 1200 9000 "stationary"]
-- A stay before a ride with no walk joins the ride's start.
#guard foldRideWaits #[sg 0 300 "stationary", sg 300 900 "train" (some "M")]
  == #[sg 0 900 "train" (some "M")]
-- A stop inside a mainline ride joins its pieces.
#guard foldRideWaits #[sg 0 900 "train" (some "unknown_rail"), sg 900 1200 "stationary", sg 1200 2000 "train" (some "unknown_rail")]
  == #[sg 0 2000 "train" (some "unknown_rail")]
-- A wait between two pieces of a named line is left alone.
#guard foldRideWaits #[sg 0 180 "train" (some "J"), sg 180 480 "stationary", sg 480 600 "train" (some "J")]
  == #[sg 0 180 "train" (some "J"), sg 180 480 "stationary", sg 480 600 "train" (some "J")]
-- Ten minutes is a stay; a short stay with no train beside it is untouched.
#guard foldRideWaits #[sg 0 600 "walking", sg 600 1200 "stationary", sg 1200 2000 "train" (some "M")]
  == #[sg 0 600 "walking", sg 600 1200 "stationary", sg 1200 2000 "train" (some "M")]
#guard foldRideWaits #[sg 0 600 "walking", sg 600 900 "stationary", sg 900 2000 "walking"]
  == #[sg 0 600 "walking", sg 600 900 "stationary", sg 900 2000 "walking"]

/-! ## Steps aboard are no change of trains -/

/-- The longest walk (s) that may have been one through a standing train. -/
def ABOARD_MAX_S : Int := 3 * 60

/-- Two rides with a short walk between are one where the second can only be the train he was
on (`one`): he walked through it. A wait between them is a wait for the next. -/
def joinAboard (segs : Array Segment) (one : Segment → Segment → Bool) : Array Segment := Id.run do
  let mut out : Array Segment := #[]
  let mut i := 0
  while h : i < segs.size do
    let s := segs[i]
    match out.back?, segs[i + 1]? with
    | some p, some n =>
      if s.mode == "walking" && s.endTs - s.startTs ≤ ABOARD_MAX_S
          && p.mode == "train" && n.mode == "train" && p.lineName == n.lineName && one p n then
        out := out.pop.push { p with endTs := n.endTs }
        i := i + 2
      else
        out := out.push s
        i := i + 1
    | _, _ =>
      out := out.push s
      i := i + 1
  return out

private def rides : Array Segment := #[sg 0 120 "train" (some "M"), sg 120 240 "walking", sg 240 300 "train" (some "M"), sg 300 400 "walking"]
#guard joinAboard rides (fun _ _ => true) == #[sg 0 300 "train" (some "M"), sg 300 400 "walking"]
#guard joinAboard rides (fun _ _ => false) == rides
-- Twice on one train; but neither over a longer walk, nor a wait, nor to another line.
#guard joinAboard (rides.push (sg 400 500 "train" (some "M"))) (fun _ _ => true) == #[sg 0 500 "train" (some "M")]
#guard [#[sg 0 120 "train" (some "M"), sg 120 301 "walking", sg 301 400 "train" (some "M")],
    #[sg 0 120 "train" (some "M"), sg 120 240 "stationary" (some "wait"), sg 240 400 "train" (some "M")],
    #[sg 0 120 "train" (some "M"), sg 120 240 "walking", sg 240 400 "train" (some "J")]].all fun segs =>
  joinAboard segs (fun _ _ => true) == segs

/-! ## A ride nobody saw, where he could walk -/

/-- Whether a segment is on the way from one train to the next: a walk, or a platform wait. -/
def onTheWay (s : Segment) : Bool := s.mode == "walking" || (s.mode == "stationary" && s.lineName == some "wait")

/-- A ride is none where nothing shows it and he could walk from where the ride before it ended
(`walks`): the way from there to its end is that walk. -/
def walkInstead (segs : Array Segment) (walks : Segment → Segment → Bool) : Array Segment :=
  segs.foldl (fun out s =>
    let before := out.size - (out.toList.reverse.takeWhile onTheWay).length
    match (if before == 0 then none else out[before - 1]?), out.back? with
    | some p, some last =>
      if s.mode == "train" && p.mode == "train" && walks p s then
        (out.extract 0 before).push { startTs := p.endTs, endTs := s.endTs, mode := "walking", placeId := none, lineName := none }
      else if s.mode == "walking" && last.mode == "walking" then out.pop.push { last with endTs := s.endTs }
      else out.push s
    | _, _ => out.push s) #[]

private def unseen : Array Segment := #[sg 0 180 "train" (some "M"), sg 180 300 "walking", sg 300 480 "stationary" (some "wait"),
  sg 480 540 "train" (some "V"), sg 540 600 "walking", sg 600 900 "stationary"]
#guard walkInstead unseen (fun _ _ => true) == #[sg 0 180 "train" (some "M"), sg 180 600 "walking", sg 600 900 "stationary"]
#guard walkInstead unseen (fun _ _ => false) == unseen
-- Not the first ride of a day, nor one after a stay.
#guard [unseen.extract 1 6, #[sg 0 180 "train" (some "M"), sg 180 900 "stationary", sg 900 960 "train" (some "V")]].all fun segs =>
  walkInstead segs (fun _ _ => true) == segs

end Verified.HsmmSegments
