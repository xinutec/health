import Verified.Geo.Match
import Verified.Geo.RailSnap
import Verified.Geo.Retrace

/-!
# `RailEnds` — a ride's track runs from station to station

A ride's fixes begin when its train is out of the tunnel and end before it is in
the next one, so the track they match falls short of its stations; where he was
still on his way to the platform it runs past them. The stations are known by
name, and the map has a platform's stop as a node of its track. So the track is
cut where it passes a stop of its station, and where it passes none it is joined
on over the rails, by the way the matcher would find to a fix at the stop.

`atStations_ends`: a track so brought begins and ends at its stations. What runs
between is pinned by `RailMatch`'s `#guard`s, and by the kept routes, each
replayed with its rides cut short (`rust/backend/tests/rail_gate.rs`).
-/

namespace Verified.Geo.RailEnds

open Verified.Geo.RailSnap (railsOf)

/-- Rails as the matcher searches them. -/
structure Rails where
  graph : QGraph
  idx : QSegIndex
  S : Nat

/-- The rails of `ways`, for searches round the points `cover`. -/
def Rails.of (P : QMatchProfile) (ways : Array QWay) (cover : Array QPt) : Rails :=
  let co := { mkQCorridor #[] P.corridorNearUm P.corridorFarUm P.corridorMaxPenalty with
    cmin := corridorCmin cover }
  let graph := buildQGraphFast ways co none P.gapBridgeUm
  { graph, idx := mkQSegIndex graph P.radiusUm co.cmin, S := co.S }

/-- The places on these rails within the matcher's reach of a point. -/
def Rails.near (r : Rails) (P : QMatchProfile) (p : QPt) : Array QCand :=
  qCandidatesForFixFast p r.graph r.idx P.radiusUm P.maxCandidatesPerFix

/-- Those of them that are the point itself. -/
def Rails.under (r : Rails) (P : QMatchProfile) (p : QPt) : Array QCand :=
  (r.near P p).filter fun c => qNear p (candPt c)

/-- A station's stops on these rails, out of every point of its name (its
building, its entrances, its stops on other lines). -/
def Rails.stops (r : Rails) (P : QMatchProfile) (named : Array QPt) : Array QPt :=
  named.filter fun s => !(r.under P s).isEmpty

/-- The way by rail from `p`, a point of a track, to a station: of the ways to
the rails round each of its stops, the one the matcher holds likeliest for a fix
at the stop (its distance from the rails, and how much longer the way is than
the line of sight). -/
def Rails.wayTo (r : Rails) (P : QMatchProfile) (stops : Array QPt) (p : QPt) :
    Option (Array QPt) := Id.run do
  let starts := r.under P p
  if starts.isEmpty then return none
  -- One radius for every search: a paused search is resumed under it.
  let far := stops.foldl (fun m s => max m (qDist p s)) 0
  let maxR := (far * P.detourFactor + P.detourSlackUm) * P.corridorMaxPenalty * r.S
  let mut cache : RouteCache := Array.replicate r.graph.vertices.size none
  let mut best : Option (Nat × Array QPt) := none
  for s in stops do
    let sight := qDist p s
    for c in r.near P s do
      for a in starts do
        let (route, cache') :=
          qRouteBetween a c r.graph none r.S maxR (totalOut r.graph.g + 1) cache
        cache := cache'
        if let some (len, way) := route then
          let cost := c.dist * c.dist * P.betaUm
            + (len.toNat - sight + (sight - len.toNat)) * (2 * P.sigmaUm * P.sigmaUm)
          if best.all fun b => cost < b.1 then best := some (cost, way)
  return best.map (·.2)

/-- The track on from the stop it passes: from its point nearest any of them, if
that is within the matcher's reach of one and not where the track begins. -/
def passing (P : QMatchProfile) (stops : Array QPt) (track : Array QPt) : Option (Array QPt) := Id.run do
  let mut best : Option (Nat × QProj) := none
  for i in [1:track.size] do
    let a := track.getD (i - 1) default
    let b := track.getD i default
    for s in stops do
      if latGapUm s a b > P.radiusUm then continue
      let f := qProject s a b
      if f.dist ≤ P.radiusUm && best.all (fun x => f.dist < x.2.dist) then best := some (i, f)
  match best with
  | none => return none
  | some (i, f) =>
    if i == 1 && f.tn == 0 then return none
    let ts := (track.getD (i - 1) default).ts
    return some (#[{ la := f.la, lo := f.lo, ts }] ++ track.extract i track.size)

/-- The track from its station on: cut at a stop it passes, else joined to one
over the first of these rails with a way there. As it is where none has one. -/
def fromStation (P : QMatchProfile) (rails : List (Thunk Rails)) (stops track : Array QPt) :
    Array QPt :=
  match passing P stops track, track[0]? with
  | some cut, _ => cut
  | none, none => track
  | none, some p =>
    match rails.findSome? fun r => r.get.wayTo P stops p with
    | none => track
    | some way => way.reverse.map (fun q => { q with ts := p.ts }) ++ track

/-- Is this end of a track within the matcher's reach of one of these stops? -/
def atStop (P : QMatchProfile) (stops : Array QPt) (e : Option QPt) : Bool :=
  e.any fun p => stops.any fun s => qDist s p ≤ P.radiusUm

/-- A station's stops for a ride, out of every point of its name: on its line's
rails, the surest first; for a ride of no line on any, or all those points where
the map has no stop. -/
def stopsFor (P : QMatchProfile) (own : List (Thunk Rails)) (every : Thunk Rails)
    (named : Array QPt) : Array QPt :=
  let on := (if own.isEmpty then [every] else own).findSome? fun r =>
    let on := r.get.stops P named
    if on.isEmpty then none else some on
  on.getD (if own.isEmpty then named else #[])

/-- A track brought to its two stations, by the points their names have; `none`
where no rails lead it to one. A line named in its label is taken at its own
stops, and over its own rails (`railsOf`), then over any. -/
def atStations (P : QMatchProfile) (ways : Array QWay) (line : Option String)
    (board alight : Array QPt) (track : List QPt) : Option (List QPt) :=
  let cover := board ++ alight ++ track.toArray
  let own := (railsOf (·.name) line ways).map fun w => Thunk.mk fun _ => Rails.of P w cover
  let every := Thunk.mk fun _ => Rails.of P ways cover
  let first := stopsFor P own every board
  let last := stopsFor P own every alight
  let there := fromStation P (own ++ [every]) first track.toArray
  let back := fromStation P (own ++ [every]) last there.reverse
  -- A way that leaves by a switch ahead first runs back over the track.
  let whole := unwind back.reverse.toList
  if atStop P first whole.head? && atStop P last whole.getLast? then some whole else none

private theorem mem_stopsFor {P : QMatchProfile} {own : List (Thunk Rails)} {every : Thunk Rails}
    {named : Array QPt} {s : QPt} (h : s ∈ stopsFor P own every named) : s ∈ named := by
  unfold stopsFor at h
  simp only at h
  cases hf : (if own.isEmpty then [every] else own).findSome? fun r =>
      if (r.get.stops P named).isEmpty then none else some (r.get.stops P named) with
  | none =>
    rw [hf] at h
    simp only [Option.getD_none] at h
    split at h
    · exact h
    · simp at h
  | some on =>
    rw [hf] at h
    obtain ⟨r, _, hr⟩ := List.exists_of_findSome?_eq_some hf
    split at hr
    · cases hr
    · cases hr
      exact (Array.mem_filter.mp h).1

private theorem atStop_mono {P : QMatchProfile} {a b : Array QPt} {e : Option QPt}
    (hab : ∀ s ∈ a, s ∈ b) (h : atStop P a e = true) : atStop P b e = true := by
  unfold atStop at h ⊢
  cases e with
  | none => simp at h
  | some p =>
    simp only [Option.any_some, Array.any_eq_true'] at h ⊢
    obtain ⟨s, hs, hd⟩ := h
    exact ⟨s, hab s hs, hd⟩

/-- A track brought to its stations begins within the matcher's reach of a point
of the first one's name, and ends within it of one of the second's. -/
theorem atStations_ends {P : QMatchProfile} {ways : Array QWay} {line : Option String}
    {board alight : Array QPt} {track whole : List QPt}
    (h : atStations P ways line board alight track = some whole) :
    atStop P board whole.head? = true ∧ atStop P alight whole.getLast? = true := by
  unfold atStations at h
  simp only [Option.ite_none_right_eq_some, Bool.and_eq_true, Option.some.injEq] at h
  obtain ⟨⟨h1, h2⟩, rfl⟩ := h
  exact ⟨atStop_mono (fun _ => mem_stopsFor) h1, atStop_mono (fun _ => mem_stopsFor) h2⟩

end Verified.Geo.RailEnds
