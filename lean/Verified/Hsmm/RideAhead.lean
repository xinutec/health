import Verified.Hsmm.Journey
import Verified.Hsmm.JourneyStations
/-!
# Where his rides end

A day in progress ends in a ride that has come to no station yet. Whether it goes on or
ended at the one the fixes last showed is asked of his own rides from there: a finished
ride counts by how usual its end is (`ended`), one under way by how likely the stations
are that still lie ahead of it, and by how long a train takes to them (`underWay`).
-/

namespace Verified.Hsmm.RideAhead

open Verified.Geo.LineStoppingPattern (normalizeStationName)
open Verified.Hsmm.ServedStations (RailStopRelation RailStop)
open Verified.Hsmm.FloatScore (negInf)

/-- How many rides the even share of a line's stations counts for beside his own: by the
    likelihood of 536 rides, each from those of the half year before it. -/
def EVEN : Float := 2

private def ZERO : Float := 0
private def ONE : Float := 1

/-- A station of the line as a train from the board station comes to it: its name
    (normalised), the minutes, their variance, the stations between. -/
structure Stop where
  name : String
  minutes : Float
  var : Float
  via : List String
  deriving Inhabited

/-- A line's train as it calls: the stations in order, each with its place where known. -/
abbrev Run := List (String × Option (Float × Float))

/-- The runs of a line's relations, either way, each once. -/
def runsOf (rels : Array RailStopRelation) : Array Run :=
  (rels.foldl (init := ((#[] : Array Run), (∅ : Std.HashSet (List String)))) fun (out, had) r =>
    let run : Run := r.stops.toList.filterMap fun s => do
      let name ← s.name
      return (normalizeStationName name, do return (← s.lat, ← s.lon))
    let names := run.map (·.1)
    if had.contains names then (out, had) else
    ((out.push run).push run.reverse, (had.insert names).insert names.reverse)).1

/-- The stations of a run after `board`. -/
def after (line board : String) (run : Run) : List Stop :=
  match run.dropWhile (·.1 != board) with
  | [] => []
  | (_, at_) :: rest =>
    (rest.foldl (init := (([] : List Stop), at_, ZERO, ([] : List String))) fun (out, before, way, via) (name, here) =>
      let way := way + match before, here with
        | some (la, lo), some (lb, mo) => FloatScore.haversineMeters la lo lb mo
        | _, _ => ZERO
      let before := here.orElse fun _ => before
      if name == board || via.contains name then (out, before, way, via) else
      let (minutes, var) := StationChain.rideLaw line (some via.length) way
      (⟨name, minutes, var, via⟩ :: out, before, way, name :: via)).1

/-- The stations of a line a train from `board` comes to, after `past` where given: each
    by the run that calls least often between. -/
def stopsFrom (line : String) (runs : Array Run) (board : String) (past : Option String := none) : Array Stop :=
  runs.foldl (init := #[]) fun out run =>
    ((after line board run).filter fun s => past.all s.via.contains).foldl (init := out) fun out s =>
      match out.findIdx? (·.name == s.name) with
      | none => out.push s
      | some k => if s.via.length < (out[k]!).via.length then out.set! k s else out

/-- His rides from a station: how many ended at each station of the line, and how many
    there were on any line. A line he never takes from here is less likely than his own. -/
structure Mine where
  ends : Array (String × Float) := #[]
  all : Float := 0

/-- `P(a ride from here is on the line and ends at the station)`, of the line's `others`:
    by his own rides and the even share. -/
def share (mine : Mine) (others : Nat) (name : String) : Float :=
  let here := mine.ends.foldl (fun n (a, k) => if a == name then n + k else n) ZERO
  (here + EVEN / Verified.FloatConst.natToFloat (max others 1)) / (mine.all + EVEN)

/-- `P(the train to the station takes longer than d minutes)`, by the law of
    `Journey.pairLogPdf`. -/
def still (s : Stop) (d : Float) : Float :=
  let off := d - s.minutes
  let late := if off > ZERO then Float.exp (ZERO - off / Journey.RIDE_HELD_MIN) else ONE
  (ONE - Journey.RIDE_HELD) * Float.exp (Geometric.logPhi (ZERO - off / Float.sqrt s.var)) + Journey.RIDE_HELD * late

/-- The least a ride under way is worth: one that stays on past the last station. -/
def LEAST : Float := 1e-6

/-- How usual it is that a ride from here ends at the station. -/
def ended (mine : Mine) (others : Nat) (name : String) : Float := Float.log (share mine others name)

/-- How likely a ride of `d` minutes is still under way to one of the stations `ahead`. -/
def underWay (mine : Mine) (others : Nat) (ahead : Array Stop) (d : Nat) : Float :=
  let m := Verified.FloatConst.natToFloat d
  Float.log (max LEAST (ahead.foldl (fun p s => p + share mine others s.name * still s m) ZERO))

/-! ## Guards -/

private def at_ (name : String) (lat : Float) : RailStop := { name := some name, lat := some lat, lon := some 0 }
-- Stations a kilometre and more apart, north to south.
private def SLOW : RailStopRelation :=
  ⟨some "Jubilee", none, #[at_ "Alpha" 51.60, at_ "Bravo" 51.59, at_ "Charlie" 51.57, at_ "Delta" 51.55]⟩
private def FAST : RailStopRelation := ⟨some "Jubilee", none, #[at_ "Alpha" 51.60, at_ "Delta" 51.55]⟩
private def from_ (rels : Array RailStopRelation) (board : String) (past : Option String := none) : Array Stop :=
  stopsFrom "Jubilee Line" (runsOf rels) board past
private def names (past : Option String) : List String := ((from_ #[SLOW] "bravo" past).map (·.name)).toList.mergeSort (· ≤ ·)
#guard (runsOf #[SLOW, SLOW, FAST]).size == 4
#guard names none == ["alpha", "charlie", "delta"]
#guard names (some "charlie") == ["delta"] && names (some "delta") == [] && names (some "alpha") == []
-- A semi-fast run between two stations is the way between them.
#guard ((from_ #[SLOW, FAST] "alpha").find? (·.name == "delta")).map (·.via) == some []

-- Of twenty rides from Bravo one ended at Charlie: standing there a train is under way,
-- standing at Delta he is off it.
private def HIS : Mine := ⟨#[("charlie", 1), ("delta", 19)], 20⟩
private def bravo (past : Option String) (d : Nat) : Float := underWay HIS 3 (from_ #[SLOW] "bravo" past) d
#guard Float.abs (share HIS 3 "charlie" + share HIS 3 "delta" + share HIS 3 "alpha" - 1) < 1e-9
#guard bravo (some "charlie") 3 > ended HIS 3 "charlie" + 1 && ended HIS 3 "delta" > bravo (some "delta") 7 + 5
-- Before he has come anywhere it is any ride, and less likely the longer it takes.
#guard Float.abs (bravo none 1) < 0.2 && bravo none 30 < bravo none 12 && bravo none 12 < bravo none 1 - 1
-- A line he does not take from there, where he took another twenty times.
#guard underWay ⟨#[], 20⟩ 3 (from_ #[SLOW] "bravo") 1 < bravo none 1 - 2

end Verified.Hsmm.RideAhead
