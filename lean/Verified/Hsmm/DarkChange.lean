import Verified.Hsmm.Journey
import Verified.Hsmm.JourneyStations

/-!
# A change of trains in the dark

A journey's stations are those a fix came near, and a change of trains underground may show
none: the line he leaves calls nowhere by the next fix. He changed where that line meets one
that does; of several such stations the minutes say which.
-/

namespace Verified.Hsmm.DarkChange

open Verified.Hsmm
open Verified.Hsmm.StationChain (ChainNode ChainGraph)
open Verified.Hsmm.JourneyStations
open Verified.FloatConst (natToFloat negInf)

/-- A station of a line, by its place among the stations, and there on its track. -/
abbrev Stop := Nat × ChainNode

/-- Where a line he may have boarded by the last fix meets one that calls by the next. -/
structure Meet where
  stop : Stop
  /-- The way there from the station by the last fix (m), and its minutes: how many, and the
      variance about them. -/
  wayM : Float
  minutes : Float × Float
  /-- The stations he goes on from, and the minutes from the one train to the next fix, the
      change among them. -/
  onward : Array (Nat × Float × Float)
  deriving Inhabited

/-- The dark minutes `[first, lit)` between two fixes, and for each line that calls by the one
    and nowhere by the other its station there and its meets. -/
structure Stretch where
  first : Nat
  lit : Nat
  lines : Array (String × Nat × Array Meet)
  deriving Inhabited

structure Offers where
  /-- The map's stations, those a fix came near before the others, and the lines' among them. -/
  stations : Array Station := #[]
  onLine : Std.HashMap String (Array Stop) := {}
  stretches : Array Stretch := #[]

/-- How well the minutes suit a change there: so many from the last fix to the first train's
    end, of which he may have walked or waited some, and so many from there to the next one. -/
def Meet.suits (m : Meet) (before after : Nat) : Float :=
  let short := max 0 (m.minutes.1 - natToFloat before)
  m.onward.foldl (fun best (_, mean, var) => max best (Journey.pairLogPdf (natToFloat after) mean var)) negInf
    - short * short / (m.minutes.2 + m.minutes.2)

/-- Where a ride of a line that ends in minute `e` is left for another train: of the meets the
    train runs on to past the last fix, `wayTo` the way from where he boarded it, the one the
    minutes suit best. -/
def Stretch.leftAt (s : Stretch) (line : String) (wayTo : Nat → Option Float) (e : Nat) : Option Meet := do
  guard (s.first ≤ e && e + 1 < s.lit)
  let (_, at_, meets) ← s.lines.find? (·.1 == line)
  let past ← wayTo at_
  let best := meets.foldl (fun (best : Option (Meet × Float)) m =>
    if !(wayTo m.stop.1).any (fun way => way ≥ past && way ≥ m.wayM) then best else
    let v := m.suits (e + 1 - s.first) (s.lit - (e + 1))
    match best with
    | some (_, b) => if v > b then some (m, v) else best
    | none => some (m, v)) none
  best.map (·.1)

/-- The stations where he may have left a line in the dark. -/
def Offers.stopsOn (o : Offers) (line : String) : Array Stop :=
  o.stretches.foldl (fun out s => (s.lines.filter (·.1 == line)).foldl (fun out (_, _, meets) =>
    meets.foldl (fun out m => if out.any (·.1 == m.stop.1) then out else out.push m.stop) out) out) #[]

/-- `Stretch.leftAt` in the stretch the minute lies in, and that one's next fix. -/
def Offers.leftAt (o : Offers) (line : String) (wayTo : Nat → Option Float) (e : Nat) : Option (Nat × Meet) :=
  o.stretches.findSome? fun s => (s.leftAt line wayTo e).map (s.lit, ·)

/-- The runs of dark minutes `[first, lit)` between two fixes with room for a ride, a change
    and a ride. -/
def darkRuns (c : Assemble.ModelContext) (T : Nat) : Array (Nat × Nat) :=
  let lit := (Array.range T).filter fun t => (c.obs[t]?).any (·.gps.isSome)
  (lit.zip (lit.drop 1)).filterMap fun (a, b) => if b < a + 4 then none else some (a + 1, b)

/-- All of a line's stations: those a fix came near, and the others by the places the map
    gives them. -/
def stopsOf (g : ChainGraph) (sv : Served) (stations : Array Station) (near : Array Stop) (line : String) : Array Stop :=
  near ++ (stationsOn g sv stations line).filter fun (i, n) =>
    !near.any fun (j, m) => i == j || StationChain.placesDistM stations[i]!.places m.lat m.lon ≤ StationChain.SAME_STATION_M

/-- The day's `Offers`: he changes at one station, whatever name each line has for it, in the
    time a change takes (`SegmentEmission.JourneyParams.change`). -/
def offersOf (c : Assemble.ModelContext) (T : Nat) (g : ChainGraph) (sv : Served) (seen : Seen)
    (onLine : String → Array Stop) : Offers := Id.run do
  let some (shape, rate) := c.segEm.p.journey.bind (·.change) | return {}
  let runs := (darkRuns c T).filterMap fun (first, lit) =>
    let lines := Assemble.namedLines c
    let by_ := fun (d steps : FloatArray) (t : Nat) (stops : Array Stop) => nearestOn stops (fun i => d.get! (i * T + t)) (steps.get! t)
    let next := by_ seen.next seen.nextSteps (lit - 1)
    let to := lines.filterMap fun line => (next (onLine line)).map (line, ·)
    -- Nowhere: at no station a train goes to from there.
    let from_ := lines.filterMap fun line => do
      let a ← by_ seen.here seen.hereSteps first (onLine line)
      guard (next ((onLine line).filter fun (_, b) => !sv.apart line a.2 b)).isNone
      return (line, a)
    if from_.isEmpty || to.isEmpty then none else some (first, lit, from_, to)
  if runs.isEmpty then return {}
  let stations := seen.stations ++ (stationsWhere g fun _ => true).filter fun s =>
    !seen.stations.any fun x => x.name == s.name && x.places.any fun n => s.places.any (·.id == n.id)
  let ends := runs.flatMap fun (_, _, from_, to) => from_ ++ to
  let all := ends.foldl (fun (m : Std.HashMap String (Array Stop)) (line, _) =>
    if m.contains line then m else m.insert line (stopsOf g sv stations (onLine line) line)) {}
  let reached := ends.foldl (fun (m : Std.HashMap (String × String) StationChain.Reach) (line, _, n) =>
    if m.contains (line, n.id) then m else m.insert (line, n.id) (StationChain.reachOn g line n)) {}
  let ride := fun (line : String) (a b : ChainNode) =>
    sv.rideOf line a b ((reached.get? (line, a.id)).bind (·.wayTo (StationChain.stationFootprintNodes g b)))
  let meet := fun (to : Array (String × Stop)) (line : String) (a x : Stop) => do
    guard (x.1 != a.1)
    let onward := to.flatMap fun (next, b) => (all.getD next #[]).filterMap fun y => do
      guard (y.1 != b.1 && (y.1 == x.1 || StationChain.placesDistM stations[x.1]!.places y.2.lat y.2.lon ≤ StationChain.SAME_STATION_M))
      let (_, minutes, var) ← ride next b.2 y.2
      return (y.1, minutes + shape / rate, var + shape / (rate * rate))
    guard !onward.isEmpty
    let (wayM, minutes) ← ride line a.2 x.2
    return ({ stop := x, wayM, minutes, onward } : Meet)
  let stretches := runs.map fun (first, lit, from_, to) =>
    { first, lit, lines := from_.map fun (line, a) => (line, a.1, (all.getD line #[]).filterMap (meet to line a)) }
  return { stations, onLine := all, stretches }

/-- What the changes a day's rides may be `left` for (the minute each ends in, the next fix's,
    and where) add to its `seen` stations: those no fix came near, by their places among all;
    the place a station has with them after the seen ones; and by that, `[s * T + t]`, the
    minutes he may go on from it in. -/
def unseen (o : Offers) (seen T : Nat) (left : Array (Nat × Nat × Meet)) : Array Nat × (Nat → Nat) × Array Bool := Id.run do
  let stops := fun (m : Meet) => #[m.stop.1] ++ m.onward.map (·.1)
  let far := left.foldl (fun (out : Array Nat) (_, _, m) =>
    (stops m).foldl (fun out s => if s < seen || out.contains s then out else out.push s) out) #[]
  let place := fun (s : Nat) => if s < seen then s else seen + (far.idxOf s)
  if o.stretches.isEmpty then return (far, place, #[])
  let mut onFrom := Array.replicate ((seen + far.size) * T) false
  for (e, lit, m) in left do
    for s in stops m do
      for t in [e + 1:lit] do onFrom := onFrom.set! (place s * T + t) true
  return (far, place, onFrom)

/-! ## Guards -/

-- The Victoria line runs north from Alpha by Cross to Delta, the Metropolitan east from
-- Cross to Bravo. Seen at Alpha and after ten dark minutes at Bravo, he changed at Cross;
-- seen next at Delta, he stayed on.
private def node (id name : String) (lat lon : Float) : ChainNode := ⟨id, lat, lon, some name, [id]⟩
private def alpha := node "a" "Alpha" 51.50 0
private def cross := node "x" "Cross" 51.52 0
private def delta := node "d" "Delta" 51.54 0
private def bravo := node "b" "Bravo" 51.52 0.05
private def edge (id line : String) (a b : ChainNode) : RouteModel.RouteEdge :=
  { id, geometry := [⟨a.lat, a.lon⟩, ⟨b.lat, b.lon⟩], lineMemberships := [line], startNode := a.id, endNode := b.id }
private def edges := #[edge "a" "Victoria Line" alpha cross, edge "d" "Victoria Line" cross delta, edge "b" "Metropolitan Line" cross bravo]
private def twoLines : ChainGraph := StationChain.mkChainGraph edges #[{ alpha with edgeIds := ["a"] }, { cross with edgeIds := ["a", "d", "b"] }, delta, bravo]
private def offered (to : ChainNode) (change : Option (Float × Float) := some (6.8, 1.9)) : Offers :=
  let there : Observation.Fix := ⟨0, alpha.lat, alpha.lon⟩
  let arrived : Observation.Fix := ⟨660, to.lat, to.lon⟩
  let row := fun (m : Nat) => { (default : Observation.ObsRow) with
    ts := 60 * Int.ofNat m, prevGpsFix := some there, nextGpsFix := some arrived
    gps := if m == 0 then some ⟨alpha.lat, alpha.lon, 0, none⟩ else if m == 11 then some ⟨to.lat, to.lon, 0, none⟩ else none }
  let c := Assemble.buildContext ((Array.range 12).map row) (RouteModel.buildRouteGraphModel edges) [] {} {} none
    { sigmaW := 8, rho := 0.8, byMode := [], journey := some { maxJ := 60, firstLeg := [], lastLeg := [], change } }
  let sv : Served := { lines := {} }
  let seen := seenOf c 12 (some twoLines) (placedOf c 12)
  offersOf c 12 twoLines sv seen (stationsOn twoLines sv seen.stations)
#guard (offered bravo).stretches.map (fun s => (s.first, s.lit)) == #[(1, 11)]
#guard ((offered bravo).stopsOn "Victoria Line").map (·.2.id) == #["x"] && ((offered bravo).stopsOn "Metropolitan Line").isEmpty
#guard (offered delta).stretches.isEmpty && (offered bravo none).stretches.isEmpty
#guard ((offered bravo).leftAt "Victoria Line" (fun i => some #[0, 0, 2300][i]!) 4).map (fun (lit, m) => (lit, m.stop.2.id, m.onward.map (·.1))) == some (11, "x", #[2])

-- Of two such stations the one that suits the minutes, neither where he boarded beyond it
-- nor where no minute is left for the other train.
private def two : Stretch :=
  let meet := fun (i : Nat) (wayM minutes onward : Float) => (⟨(i, cross), wayM, (minutes, 1), #[(i, onward, 2)]⟩ : Meet)
  { first := 1, lit := 14, lines := #[("Victoria Line", 0, #[meet 1 1000 3 10, meet 2 5000 8 5])] }
private def leftIn (ways : Array Float) (e : Nat) (line : String := "Victoria Line") : Option Nat :=
  (two.leftAt line (fun i => some ways[i]!) e).map (·.stop.1)
#guard [0, 3, 8, 13].map (leftIn #[0, 1000, 5000]) == [none, some 1, some 2, none]
-- Of the minutes before the first train ends some may have gone by on foot; none are missing.
#guard two.lines.all fun (_, _, meets) => meets[0]!.suits 9 10 == meets[0]!.suits 3 10 && meets[0]!.suits 1 10 < meets[0]!.suits 3 10
#guard leftIn #[2000, 1000, 7000] 3 == some 2 && leftIn #[0, 1000, 5000] 3 "Jubilee Line" == none

-- The one of them no fix came near is put after the others, and he may go on from it in the
-- minutes between the train he left and the next fix.
#guard
  let m : Meet := ⟨(1, cross), 1000, (3, 1), #[(7, 5, 2)]⟩
  let (far, place, onFrom) := unseen { stretches := #[two] } 3 10 #[(4, 8, m)]
  far == #[7] && [1, 7].map place == [1, 3] && (List.range 40).filter (onFrom[·]!) == [15, 16, 17, 35, 36, 37]

end Verified.Hsmm.DarkChange
