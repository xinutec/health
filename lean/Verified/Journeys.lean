import Verified.RestHr
/-!
# Journeys from one place to another, summarised

Behind `/internal/v1/journeys`: travel asks how long its owner takes from one
place to another by train, and gets numbers, never the history.

A journey starts when a stay at `from` ends and ends when the next stay at a
named place begins, which must be `to`. Between them only walks, train rides
and short unnamed stops (a platform, a change) may come, and at least one
ride. An unnamed stop longer than `MAX_WAIT_S` is a detour (a café, an
errand: 28 to 176 minutes in the owner's history), and a detour is not a
commute, so the journey does not count.

Three spreads, in minutes, each as median, p80 and p90 by `RestHr.pct`:

* `access`: the stay ends until the first ride starts (walk and platform);
* `walking`: the walks within `access` alone;
* door to door, per first line: the stay ends until `to`'s stay begins.

Pure and total. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Journeys

/-- The longest unnamed stop that is still a wait, not a detour. The owner's
longest platform wait measured 11 minutes; the shortest detour, 28. -/
def MAX_WAIT_S : Int := 15 * 60

/-- Days looked back over when the caller does not say: half a year, so a
change of habit shows within months. -/
def DEFAULT_DAYS : Nat := 180

/-- The most days one call reads. -/
def MAX_DAYS : Nat := 400

/-- The window a call reads: asked for, else the default; never past the cap,
and at least one day. -/
def windowDays (asked : Option Nat) : Nat :=
  max 1 (min MAX_DAYS (asked.getD DEFAULT_DAYS))

#guard windowDays none == 180
#guard windowDays (some 30) == 30
#guard windowDays (some 9999) == 400
#guard windowDays (some 0) == 1

/-- One decoded segment, as `decoded_days.segments_json` holds it. -/
structure Seg where
  mode : String
  line : Option String := none
  place : Option Int := none
  start : Int
  stop : Int
  deriving Repr, BEq, Inhabited

/-- One journey, in minutes. -/
structure Trip where
  access : Float
  walking : Float
  firstLine : String
  door : Float
  deriving Repr, BEq

private def minutes (s : Int) : Float := Float.ofInt s / 60.0

private def isRide (s : Seg) : Bool := s.mode == "train"

/-- A stay at a named place: where a journey starts or ends. -/
private def isStay (s : Seg) : Bool := s.mode == "stationary" && s.place.isSome

/-- What may come between the two stays. -/
private def mayTravel (s : Seg) : Bool :=
  s.mode == "walking" || isRide s
    || (s.mode == "stationary" && s.place.isNone && s.stop - s.start ≤ MAX_WAIT_S)

/-- The journey whose `from` stay is `segs[i]`, if it is one. -/
private def tripAt (segs : Array Seg) (i : Nat) (toId : Int) : Option Trip := Id.run do
  let leave := segs[i]!.stop
  let mut j := i + 1
  let mut legs : Array Seg := #[]
  while j < segs.size && !isStay segs[j]! do
    legs := legs.push segs[j]!
    j := j + 1
  if j ≥ segs.size || segs[j]!.place != some toId then return none
  if !legs.all mayTravel then return none
  match legs.find? isRide with
  | none => return none
  | some first =>
    let before := legs.filter (·.start < first.start)
    let walking := before.foldl (fun acc s => if s.mode == "walking" then acc + (s.stop - s.start) else acc) 0
    return some
      { access := minutes (first.start - leave)
      , walking := minutes walking
      , firstLine := first.line.getD "unknown"
      , door := minutes (segs[j]!.start - leave) }

/-- Every journey from `fromId` to `toId` in one day's segments. -/
def tripsOfDay (segs : Array Seg) (fromId toId : Int) : Array Trip := Id.run do
  let sorted := segs.qsort (·.start < ·.start)
  let mut out : Array Trip := #[]
  for i in [0:sorted.size] do
    let s := sorted[i]!
    if s.mode == "stationary" && s.place == some fromId then
      if let some t := tripAt sorted i toId then out := out.push t
  return out

/-- What the owner is doing at `asOf`: the segment that holds it, its end
cut at `asOf`, the newest fix the decode saw. A day in progress is decoded to
the end of its last observation's minute, and one decoded whole runs to
midnight however early the phone fell silent, so nothing after `asOf` is
said. `none` when no segment has started by then. -/
def nowAt (segs : Array Seg) (asOf : Int) : Option Seg :=
  let started := (segs.qsort (·.start < ·.start)).filter (·.start ≤ asOf)
  started.back?.map fun s => { s with stop := min s.stop asOf }

/-- How spread a set of minutes is. -/
structure Spread where
  n : Nat
  median : Float
  p80 : Float
  p90 : Float
  deriving Repr, BEq

def spread (xs : Array Float) : Option Spread :=
  if xs.isEmpty then none
  else some { n := xs.size
            , median := Verified.RestHr.pct xs 0.5
            , p80 := Verified.RestHr.pct xs 0.8
            , p90 := Verified.RestHr.pct xs 0.9 }

/-- Door to door for the journeys whose first ride was `line`. -/
structure ByLine where
  line : String
  door : Spread
  deriving Repr, BEq

structure Summary where
  n : Nat
  access : Option Spread
  walking : Option Spread
  /-- Most journeys first. -/
  byFirstLine : Array ByLine
  deriving Repr, BEq

def summarise (trips : Array Trip) : Summary :=
  let lines := trips.foldl (fun acc t => if acc.contains t.firstLine then acc else acc.push t.firstLine) #[]
  let byLine := lines.filterMap fun l =>
    (spread ((trips.filter (·.firstLine == l)).map (·.door))).map fun d => { line := l, door := d }
  { n := trips.size
  , access := spread (trips.map (·.access))
  , walking := spread (trips.map (·.walking))
  , byFirstLine := byLine.qsort (fun a b => a.door.n > b.door.n) }

/-! ## Pinned -/

private def home : Int := 1
private def work : Int := 2
private def stay (p : Int) (a b : Int) : Seg := { mode := "stationary", place := some p, start := a, stop := b }
private def walk (a b : Int) : Seg := { mode := "walking", start := a, stop := b }
private def wait (a b : Int) : Seg := { mode := "stationary", start := a, stop := b }
private def ride (l : String) (a b : Int) : Seg := { mode := "train", line := some l, start := a, stop := b }

/-- Home until 0; a 12-minute walk, 2 on the platform, a 25-minute ride, a
6-minute walk to work. -/
private def plain : Array Seg :=
  #[stay home (-600) 0, walk 0 720, wait 720 840, ride "Met" 840 2340, walk 2340 2700, stay work 2700 9000]

#guard tripsOfDay plain home work ==
  #[{ access := 14.0, walking := 12.0, firstLine := "Met", door := 45.0 }]
-- Out of order on the way in: sorted first.
#guard tripsOfDay plain.reverse home work == tripsOfDay plain home work
-- The other way round is no journey.
#guard (tripsOfDay plain work home).isEmpty
-- An hour in an unnamed café on the way is a detour.
#guard (tripsOfDay #[stay home 0 10, walk 10 600, ride "Met" 600 1800, wait 1800 5400, walk 5400 5700, stay work 5700 9000] home work).isEmpty
-- Walking all the way is not a train journey.
#guard (tripsOfDay #[stay home 0 10, walk 10 2000, stay work 2000 9000] home work).isEmpty
-- Driving is not either.
#guard (tripsOfDay #[stay home 0 10, { mode := "driving", start := 10, stop := 900 }, ride "Met" 900 2000, stay work 2000 9000] home work).isEmpty
-- Stopping at another named place first ends it there.
#guard (tripsOfDay #[stay home 0 10, walk 10 600, ride "Met" 600 1800, stay 3 1800 3000, walk 3000 3300, stay work 3300 9000] home work).isEmpty

-- On the train at 1000: the ride, cut at what was seen.
#guard (nowAt plain 1000).map (·.mode) == some "train"
#guard (nowAt plain 1000).map (·.stop) == some 1000
-- Past the last fix a day decoded whole runs on: not said.
#guard (nowAt plain 2700).map (·.mode) == some "stationary"
#guard (nowAt plain 2700).map (·.stop) == some 2700
#guard (nowAt plain (-700)).isNone
#guard (nowAt plain.reverse 1000) == nowAt plain 1000

#guard (summarise #[]).n == 0 && (summarise #[]).access.isNone
#guard (summarise (tripsOfDay plain home work)).byFirstLine.map (·.line) == #["Met"]
-- The line most journeys took comes first.
#guard (summarise #[⟨10, 8, "Jub", 50⟩, ⟨14, 12, "Met", 45⟩, ⟨13, 11, "Met", 44⟩]).byFirstLine.map (·.line)
  == #["Met", "Jub"]
#guard (spread #[44.0, 45.0, 51.0, 59.0, 40.0]).map (·.median) == some 45.0

end Verified.Journeys
