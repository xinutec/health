import Verified.Geo.BestPlace

/-!
# What a learned place is called

The name `refresh-focus-places` gives a place for the apps that list his places: the
one the timeline gives most of his time there ({@link Verified.Geo.BestPlace.resolve}).
Where that is a street, or no name holds more than half of it, the place has none.
-/

namespace Verified.Geo.FocusMining

open Verified.Geo.BestPlace (Poi)
open Verified.Geo.VenuePrior (Landmark StayShape PriorEvent priorsApart)

/-- One stay at the place: when, its minutes as `(weekday, minute)`, what is near it. -/
structure MinedStay where
  shape : StayShape
  durationSec : Int
  samples : List (Nat × Nat)
  pois : List Poi
  deriving Inhabited

/-- What is near a stay, its opening hours resolved over it. -/
def MinedStay.landmarks (s : MinedStay) : List Landmark :=
  s.pois.map (Verified.Geo.BestPlace.toLandmark s.samples true)

/-- A place's name and its kind (the OSM subtype). -/
abbrev Name := String × String

/-- What the timeline calls a stay, by his habits without the stay itself; `none` for a
    street: with no address to read, the chain has nothing below the venues and parks. -/
def nameOf (events : List PriorEvent) (s : MinedStay) : Option Name :=
  (Verified.Geo.BestPlace.resolve
    { landmarks := s.pois, geocode := fun _ => none, samples := s.samples
      habits := some (priorsApart events s.shape.startUnix s.shape.endUnix) }
    (some s.shape) false).map fun r => (r.label, r.type_)

/-- The name that more than half of the time at the place goes by. -/
def mineCluster (events : List PriorEvent) (stays : List MinedStay) : Option Name :=
  let named := stays.filterMap fun s => (nameOf events s).map (·, s.durationSec)
  let timeAs := fun (n : Name) => (named.filter (·.1.1 == n.1)).foldl (fun (t : Int) x => t + x.2) 0
  let all := stays.foldl (fun (t : Int) s => t + s.durationSec) 0
  (named.map (·.1)).find? fun n => decide (all < 2 * timeAs n)

/-! ## Guards -/

private def at_ (name type subtype : String) (d : Float) : Poi :=
  { name, type, subtype, distanceM := d }
private def bakery : Poi := at_ "Corner Bakery" "shop" "bakery" 12
private def café : Poi := at_ "Corner Cafe" "amenity" "cafe" 14
private def stay (n : Nat) (minutes : Int) (pois : List Poi) : MinedStay :=
  let start := 1_700_000_000 + Int.ofNat n * 86400
  { shape := ⟨start, start + minutes * 60, 10⟩, durationSec := minutes * 60, samples := [(1, 600), (1, 630)], pois }
/-- Forty mornings in cafés elsewhere, a day each. -/
private def MORNINGS : List PriorEvent :=
  (List.range 40).map fun n => ⟨"cafe", 1_700_000_000 - Int.ofNat (n + 1) * 86400, 2, 10, 1⟩

-- The kind of place he goes to, not the nearer shop, which it is without his habits.
#guard mineCluster MORNINGS [stay 0 60 [bakery, café]] == some ("Corner Cafe", "cafe")
#guard mineCluster [] [stay 0 60 [bakery, café]] == some ("Corner Bakery", "bakery")
-- A building he is inside names itself, whatever is at its door.
#guard mineCluster MORNINGS [stay 0 60 [{ at_ "St Elsewhere" "amenity" "hospital" 60 with enclosing := true }, café]]
  == some ("St Elsewhere", "hospital")
-- More than half of the time: an evening on the street outweighs an hour's coffee.
#guard mineCluster MORNINGS [stay 0 60 [café], stay 1 50 []] == some ("Corner Cafe", "cafe")
#guard mineCluster MORNINGS [stay 0 60 [café], stay 1 60 []] == none
#guard mineCluster MORNINGS [] == none

end Verified.Geo.FocusMining
