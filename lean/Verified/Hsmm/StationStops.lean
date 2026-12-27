import Verified.Hsmm.JourneyStations
import Verified.Hsmm.StopCalls

/-!
# The stations a train passed, and whether it stood there

A train that calls stands still for half a minute. Only the fixes as reported show
it: the smoother drops the ones a stop puts out of line, and a minute's mean hides
the stop. A station is passed where the way from one fix to the next comes within
`PASS_REACH_M` of a place of it (`StationChain.stationPlaces`). A pass is a run of
such stretches, and what it shows is the slowest of them. A stretch over a minute
long shows a run through where there was no time to call (`mayCall`), else nothing.
-/

namespace Verified.Hsmm.StationStops

open Verified.Hsmm
open Verified.Hsmm.Assemble (TRAIN_TOP_MS)
open Verified.Hsmm.JourneyStations (TRAIN_GAIN_MS2)

structure Pass where
  station : String
  /-- The slowest stretch between two fixes, its speed, and the minute it lies in. -/
  slowest : Nat
  speedKmh : Float
  slowestAt : Nat := 0
  /-- Whether one of its stretches may hide a stop. -/
  hidden : Bool := false
  /-- The stretches it runs over. -/
  begins : Nat
  ends : Nat
  /-- The minutes from its first fix within reach to its last, else between the two
      either side, to the nearest whole one, as a ride's ends are. -/
  first : Nat
  last : Nat
  deriving Inhabited, Repr, BEq

/-- Metres per degree of latitude (`FloatScore.haversineMeters`' sphere). -/
def M_PER_DEG : Float := 111194.92664455873
def KMH_PER_MS : Float := 3.6
def DEG_TO_RAD : Float := 0.017453292519943295
def ZERO : Float := 0
def ONE : Float := 1
/-- How near (m) the way comes to a station it passes. -/
def PASS_REACH_M : Float := 100
/-- The same in degrees of latitude, with a hundredth to spare. -/
def PASS_REACH_DEG : Float := 101 / M_PER_DEG
/-- Over fixes further apart (s) a stand does not show in the mean speed. -/
def PASS_APART_S : Float := 60
/-- What a call takes at least beside the way (s): braking and pulling away between top
    speed and rest, and a quarter of a minute's stand. -/
def CALL_LEAST_S : Float := TRAIN_TOP_MS / TRAIN_GAIN_MS2 + 15
/-- Whether a train may have called between two fixes `dM` and so many seconds apart. -/
def mayCall (dM seconds : Float) : Bool := seconds ≥ dM / TRAIN_TOP_MS + CALL_LEAST_S

/-- The distance from `p` to the segment `a`–`b` in metres, on the local plane
    at `a` (a stretch is a kilometre or two). -/
def segmentDistM (pLat pLon aLat aLon bLat bLon : Float) : Float :=
  let k := Float.cos (aLat * DEG_TO_RAD)
  let bx := (bLon - aLon) * k * M_PER_DEG
  let by_ := (bLat - aLat) * M_PER_DEG
  let px := (pLon - aLon) * k * M_PER_DEG
  let py := (pLat - aLat) * M_PER_DEG
  let len2 := bx * bx + by_ * by_
  let u := if len2 > ZERO then max ZERO (min ONE ((px * bx + py * by_) / len2)) else ZERO
  let dx := px - u * bx
  let dy := py - u * by_
  Float.sqrt (dx * dx + dy * dy)

/-- A day's stations by name, each with its places. -/
def stationsOf (g : StationChain.ChainGraph) : Array (String × Array StationChain.ChainNode) := Id.run do
  let mut out : Array (String × Array StationChain.ChainNode) := #[]
  let mut at_ : Std.HashMap String Nat := {}
  for n in g.nodes ++ g.points do
    let some name := n.stationName | continue
    match at_.get? name with
    | some i => out := out.modify i fun (s, ps) => (s, ps.push n)
    | none => at_ := at_.insert name out.size; out := out.push (name, #[n])
  return out

/-- Every pass of the day, as it begins. -/
def passes (g : StationChain.ChainGraph) (obs : Array Observation.ObsRow) : Array Pass := Id.run do
  let fixes := (JourneyStations.freshFixes obs obs.size).flatMap fun fs => fs.reverse.toArray
  let start := ((obs[0]?).map (·.ts)).getD 0
  -- The whole minute nearest a fix.
  let nearest := fun (f : Observation.ReportedFix) =>
    ((f.ts - start + Observation.SECONDS_PER_MINUTE / 2) / Observation.SECONDS_PER_MINUTE).toNat
  let stations := stationsOf g
  let mut out : Array Pass := #[]
  -- Each station's latest pass.
  let mut latest : Array (Option Nat) := Array.replicate stations.size none
  for i in [1:fixes.size] do
    let a := fixes[i - 1]!
    let b := fixes[i]!
    let mid := ((a.ts + (b.ts - a.ts) / 2 - start) / Observation.SECONDS_PER_MINUTE).toNat
    let apart := Float.ofInt (max 1 (b.ts - a.ts))
    let dM := FloatScore.haversineMeters a.lat a.lon b.lat b.lon
    let hidden := decide (apart > PASS_APART_S) && mayCall dM apart
    let kmh := if hidden then Verified.FloatConst.posInf else dM / apart * KMH_PER_MS
    let south := min a.lat b.lat - PASS_REACH_DEG
    let north := max a.lat b.lat + PASS_REACH_DEG
    for ((name, places), si) in stations.zipIdx do
      let by_ := places.filter fun n => south ≤ n.lat && n.lat ≤ north
        && segmentDistM n.lat n.lon a.lat a.lon b.lat b.lon ≤ PASS_REACH_M
      if by_.isEmpty then continue
      let within := fun (f : Observation.ReportedFix) => places.any fun n =>
        FloatScore.haversineMeters f.lat f.lon n.lat n.lon ≤ PASS_REACH_M
      let last := nearest (if within b || !within a then b else a) - 1
      match latest[si]!.filter fun k => out[k]!.ends + 1 == i with
      | some k => out := out.modify k fun q =>
          { (if kmh < q.speedKmh then { q with slowest := i, speedKmh := kmh, slowestAt := mid } else q) with ends := i, last, hidden := q.hidden || hidden }
      | none =>
        latest := latest.set! si (some out.size)
        out := out.push { station := name, slowest := i, speedKmh := kmh, slowestAt := mid, hidden, begins := i, ends := i
                          first := nearest (if within a || !within b then a else b), last }
  return out.filter (·.speedKmh < Verified.FloatConst.posInf)

-- A station 50 m off the way between two fixes a kilometre apart is passed;
-- one 500 m off is not.
#guard segmentDistM 51.505 (-0.1) 51.5 (-0.1) 51.51 (-0.1) < 1
#guard segmentDistM 51.505 (-0.0928) 51.5 (-0.1) 51.51 (-0.1) > 450
#guard segmentDistM 51.505 (-0.0928) 51.5 (-0.1) 51.51 (-0.1) < 550

-- A train stands at Alpha between two fixes a quarter of a minute apart, and runs
-- through Bravo. Over the next three kilometres it may have called at Charlie, for it
-- took 165 s; in 90 s it cannot have called at Delta.
private def stop (id : String) (lat : Float) (name : String) : StationChain.ChainNode := ⟨id, lat, 0, some name, []⟩
private def track : StationChain.ChainGraph :=
  StationChain.mkChainGraph #[] #[stop "a" 51.501 "Alpha"] #[stop "a2" 51.5 "Alpha", stop "b" 51.51 "Bravo", stop "c" 51.53 "Charlie",
    stop "d" 51.55 "Delta"]
private def seen (m : Int) (fixes : List (Int × Float)) : Observation.ObsRow :=
  { (default : Observation.ObsRow) with ts := m * 60, reported := fixes.map fun (s, la) => ⟨m * 60 + s, la, 0, none⟩ }
private def ride := passes track #[seen 0 [(0, 51.497), (15, 51.49995), (30, 51.5), (50, 51.503)], seen 1 [(10, 51.508), (25, 51.5115)],
  seen 2 [], seen 3 [], seen 4 [(10, 51.5385)]]
#guard ride.map (·.station) == #["Alpha", "Bravo"]
#guard (passes track #[seen 0 [(0, 51.5385)], seen 1 [(30, 51.5655)]]).map (·.station) == #["Delta"]
#guard ride.map (fun q => decide (q.speedKmh < 5)) == #[true, false]
-- Alpha's fixes lie 15 and 30 s into the day, Bravo between those 70 and 85 s in.
#guard ride.map (fun q => (q.first, q.last)) == #[(0, 0), (1, 0)]

/-- Whether two passes show one stand: the slowest stretch of either lies in the other. -/
def oneStand (p q : Pass) : Bool :=
  (q.begins ≤ p.slowest && p.slowest ≤ q.ends) || (p.begins ≤ q.slowest && q.slowest ≤ p.ends)

/-- A line's passes of its own stops, one per stop: two stations whose names stand
    for one stop of it (West Hampstead and West Hampstead Thameslink) are one.
    `stopOf` gives the stop a station's name stands for and whether the name is its
    own; the own name is kept, else the first. -/
def atStops (ps : Array Pass) (stopOf : String → Option (String × Bool)) : Array Pass := Id.run do
  let mut out : Array (Pass × String × Bool) := #[]
  for q in ps do
    let some (stop, own) := stopOf q.station | continue
    match out.findIdx? fun (r, s, _) => s == stop && oneStand r q with
    | some i => if own && !out[i]!.2.2 then out := out.set! i (q, stop, own)
    | none => out := out.push (q, stop, own)
  return out.map (·.1)

/-- The passes `except` holds no part of, those of stations close together once. -/
def others (ps except : Array Pass) : Array Pass :=
  ps.foldl (fun out q => if (except ++ out).any (oneStand q) then out else out.push q) #[]

/-- What a train pays at a pass, and which leg pays: one the pass lies wholly inside
    (those that touch its ends are where he gets on and off), or, for a stand, the one
    it stands in. -/
structure Pay where
  pass : Pass
  nats : Float
  stand : Bool

/-- What a train pays at the day's passes. On a line whose stops are known: at one
    of its own for running through, unless a stop there may be hidden; elsewhere for
    standing. On any other: for not saying which. A stand earns nothing where the line
    explains it, since whoever waits on the platform stands there too. -/
def linePays (ps : Array Pass) (stopOf? : Option (String → Option (String × Bool))) : Array Pay :=
  match stopOf? with
  | some stopOf =>
    let own := atStops ps stopOf
    own.map (fun q => ⟨q, if q.hidden then ZERO else StopCalls.calling q.speedKmh, false⟩)
      ++ (others ps own).map fun q => ⟨q, StopCalls.through q.speedKmh, true⟩
  | none => (others ps #[]).map fun q => ⟨q, StopCalls.unsaid q.speedKmh, false⟩

/-- A line's payments summed: at `t`, of the passes begun before minute `t`, of those
    over before it, and of the stands before it. -/
def sums (ps : Array Pay) (T : Nat) : FloatArray × FloatArray × FloatArray := Id.run do
  let mut begun := Verified.FloatConst.floats (T + 1) 0
  let mut over := begun
  let mut stood := begun
  let add := fun (xs : FloatArray) (m : Nat) (v : Float) =>
    (List.range (T - m)).foldl (fun xs k => xs.set! (m + 1 + k) (xs.get! (m + 1 + k) + v)) xs
  for p in ps do
    if p.stand then stood := add stood p.pass.slowestAt p.nats
    else
      begun := add begun p.pass.first p.nats
      over := add over p.pass.last p.nats
  return (begun, over, stood)

-- What a line pays on that ride: nothing if it calls at Alpha and not at Bravo, three
-- or four nats at each where it is the other way about; one of no known stops in between.
private def pays (calls : List String) : Float :=
  (linePays ride (some fun s => if calls.contains s then some (s, true) else none)).foldl (· + ·.nats) 0
#guard pays ["Alpha"] > -0.1 && pays ["Alpha", "Bravo"] < -3 && pays ["Bravo"] < -7
#guard Float.abs ((linePays ride none).foldl (· + ·.nats) 0 + 2 * Float.log 2) < 0.1
-- Where a stop may be hidden, a fast pass is held against no line.
#guard (linePays (ride.map fun q => { q with hidden := true }) (some fun _ => some ("", true))).foldl (· + ·.nats) 0 == 0
-- Two stations at one spot show one stand; a line that calls at either explains it.
private def twins := ride ++ (ride.filter (·.station == "Alpha")).map fun q => { q with station := "Alpha Thameslink" }
#guard ((linePays twins (some fun _ => none)).map (·.pass.station)) == #["Alpha", "Bravo"]
#guard ((linePays twins (some fun s => if s == "Alpha Thameslink" then some (s, true) else none)).map (·.pass.station))
  == #["Alpha Thameslink", "Bravo"]
-- A pass over minutes 1 and 2, its stand in minute 2.
private def summed (stand : Bool) := sums #[⟨{ (default : Pass) with first := 1, last := 2, slowestAt := 2 }, -4, stand⟩] 4
#guard (summed false).1.toList == [0, 0, -4, -4, -4] && (summed false).2.1.toList == [0, 0, 0, -4, -4]
#guard (summed true).2.2.toList == [0, 0, 0, -4, -4] && (summed true).1.toList == [0, 0, 0, 0, 0]

end Verified.Hsmm.StationStops
