import Verified.Geo.Enrich
import Verified.Geo.VenuePrior
import Verified.Geo.SoftVenue
import Verified.Geo.OpeningHours
import Verified.Geo.SegmentMerge
import Verified.Geo.Landmarks
/-!
# Naming a stay

Which name does the timeline show for a coordinate and, where there is one, the
stay there: the building he is inside, a lodging for a night, the venue his
habits make likelier than not, the open space he is inside, or the street.

Naming is Lean's: `bestPlace` is two mirror reads (landmarks at 100 m, the
zoom-18 geocode; without a street zoom 16 and the roads) and then `if`s. Only opening
hours and the stay's local hour need tzdata, so the shell samples the window into
`(weekday, minute-of-day)` pairs ({@link Verified.Geo.OpeningHours.openFractionOver}):
the shell supplies when, Lean decides what.

An empty string is no name: `truthy`.
-/

namespace Verified.Geo.BestPlace

open Verified.Geo.Enrich (Address extractCity)
open Verified.Geo.VenuePrior (Landmark StayShape VenuePriors NEAR_FIELD_DECISIVE_M)
open Verified.Geo.OpeningHours (parseOpeningHours openFractionOver)

/-- A Nominatim reverse-geocode response, as much of one as the naming reads. -/
structure Result where
  displayName : String
  /-- The OSM tag value — `"restaurant"`, `"park"`. Rendered in parentheses
  after the venue name, so an empty one is omitted rather than printed. -/
  type : String
  /-- The top-level key — `"amenity"`, `"leisure"`, `"place"`. -/
  category : String
  address : Address
  deriving Inhabited, BEq, Repr

/-- An Overpass landmark with its raw opening-hours tag, before evaluation
against a stay; the scorer's {@link Verified.Geo.VenuePrior.Landmark} carries
the resolved `openFraction` instead. -/
structure Poi where
  name : String
  type : String
  subtype : String
  distanceM : Float
  /-- Raw OSM `opening_hours`. ~70% of venue POIs lack it. -/
  openingHours : Option String := none
  enclosing : Bool := false
  /-- Standing inside an open space's outline (`Landmarks.ENCLOSING_OPEN_SPACES`):
  names the stay only where nothing else does. -/
  inside : Bool := false
  deriving Inhabited, BEq, Repr

/-- A string field's truthiness: absent and empty both read as false. -/
private def truthy (o : Option String) : Bool := o.any (· != "")

/-! ## Landmarks into candidates -/

/--
Resolve one POI's hours against the stay's sampled minutes into the `Landmark`
the scorer ranks. A parser `none` is no evidence, not closed, and an absent or
empty tag is the same silence.
-/
def toLandmark (samples : List (Nat × Nat)) (hasStay : Bool) (p : Poi) : Landmark :=
  let openFraction :=
    if !hasStay || !truthy p.openingHours then none
    else match parseOpeningHours (p.openingHours.getD "") with
      | none => none
      | some spec => some (openFractionOver spec samples)
  { name := p.name, type := p.type, subtype := p.subtype, distanceM := p.distanceM,
    openFraction := openFraction, enclosing := p.enclosing }

/-! ## The lodging override -/

def LODGING_TOURISM_SUBTYPES : List String :=
  ["hotel", "guest_house", "hostel", "apartment", "motel"]
def LODGING_OVERRIDE_DIST_M : Float := 50

/-- A place with beds: a lodging, or a hospital. -/
def isLodgingLandmark (l : Landmark) : Bool :=
  (l.type == "tourism" && LODGING_TOURISM_SUBTYPES.contains l.subtype)
    || (l.type == "amenity" && Verified.Geo.Landmarks.LARGE_INSTITUTION_SUBTYPES.contains l.subtype)

/-- The closest lodging POI within {@link LODGING_OVERRIDE_DIST_M}; the strict
`<` keeps the first of an exact tie. -/
def pickLodgingOverride (landmarks : List Landmark) : Option Landmark :=
  (landmarks.filter fun l => isLodgingLandmark l && decide (l.distanceM ≤ LODGING_OVERRIDE_DIST_M)).foldl
    (fun best l => match best with
      | none => some l
      | some b => if decide (l.distanceM < b.distanceM) then some l else best) none

/-! ## The street -/

/-- The street of an address, or the square, else the neighbourhood. Never the venue or
the building it is the address of: the address's own venue was the right one for 15 of 48
confirmed stays. Nor a house number: stays spread 79-102 m, and where the truth could check
one it was wrong every time. A road without a name in no neighbourhood is none. -/
def streetOf (r : Result) : Option String :=
  let a := r.address
  let square := if r.type == "square" then (r.displayName.splitOn ",").head? else none
  [a.pedestrian, a.road, square, a.neighbourhood, a.suburb, a.village, a.town].findSome? (·.filter (· != ""))

/-! ## The chain -/

/-- Everything the shell answers for one `bestPlace` question. `geocode` is a
function of the zoom: zoom 16 is asked only at the bottom of the chain, and a
recorded table panics on a key the run never asked. -/
structure Reads where
  landmarks : List Poi
  /-- `osm.reverseGeocode(lat, lon, zoom)` at this coordinate. -/
  geocode : Int → Option Result
  /-- The stay's minutes as `(weekday, minute-of-day)` in the venue's tz. -/
  samples : List (Nat × Nat) := []
  /-- His habits learned over every visit (`SoftVenue.learn`), which the habit
      rule weighs by. -/
  habits : Option VenuePriors := none
  /-- The nearest road with a name, asked only where the address has no street. -/
  road : Unit → Option String := fun _ => none

/-- The zoom the venue naming asks for first — a building-level result. -/
def DETAIL_ZOOM : Int := 18
/-- The fall-through zoom: a square, a park, a neighbourhood. -/
def AREA_ZOOM : Int := 16

/-- Which branch of the chain named the place: the confidence beside a name is
each branch's hit rate on the confirmed corpus stays. -/
inductive Source where
  /-- The stay lies inside the venue's footprint. -/
  | enclosing
  /-- A lodging among the landmarks, for an overnight stay. -/
  | lodging
  /-- The street, or the square, of the address. -/
  | residential
  /-- An open space the stay lies inside, where nothing else named it. -/
  | openSpace
  /-- The venue his habits make likeliest among those near the stay
      (`SoftVenue`). -/
  | habit
  /-- That venue, and he was at its door (`NEAR_FIELD_DECISIVE_M`): a station in
      reach or a building's name does not take the stay from it. -/
  | habitHere
  /-- The area, where the address has no street. -/
  | address
  deriving Inhabited, BEq, Repr

def Source.key : Source → String
  | .enclosing => "enclosing" | .lodging => "lodging" | .residential => "residential"
  | .openSpace => "openSpace" | .address => "address"
  | .habit => "habit" | .habitHere => "habitHere"

/-- The venue within `SoftVenue.MAX_M` his habits make likeliest, with its
    probability; none where he was likelier at no venue, or at one the map has no
    name for. -/
def habitPick (samples : List (Nat × Nat)) (stay : Option StayShape) (habits : Option VenuePriors)
    (landmarks : List Landmark) : Option (Landmark × Float) := do
  let visit ← Verified.Geo.SoftVenue.visitOf samples (← stay) landmarks
  let (venue, p) ← Verified.Geo.SoftVenue.judge (Verified.Geo.SoftVenue.Habits.of (← habits)) visit
  let v ← venue
  if v.name == "" then none else (landmarks.find? (·.name == v.name)).map (·, p)

/-- A name less sure than this is likelier wrong than right: the stay shows its
    street, and no other rule's guess (the user's call). -/
def EVEN_CHANCE : Float := 0.5

/--
`bestPlace`, whole, with the branch that answered (`Source`) and a habit's own
probability, or `none` when nothing names the place. In order:

1. the footprint he is inside (`enclosing`);
2. where he `slept` a lodging, never a shop;
3. the venue his habits make likelier than not;
4. the open space he is inside;
5. the street, or without one the nearest road, else the area (`streetOf`).
-/
def bestPlaceScored (reads : Reads) (stay : Option StayShape) (slept : Bool) :
    Option (Result × Source) × Option Float :=
  let landmarks := reads.landmarks.map (toLandmark reads.samples stay.isSome)
  let detailed := reads.geocode DETAIL_ZOOM
  let at_ := fun (l : Landmark) (src : Source) =>
    some (({ displayName := l.name, type := l.subtype, category := l.type
             address := (detailed.map (·.address)).getD {} } : Result), src)
  if let some l := nearest (landmarks.filter (·.enclosing)) then (at_ l .enclosing, none)
  else if slept then
    ((pickLodgingOverride landmarks).elim (street detailed) (at_ · .lodging), none)
  else
  let habit := (habitPick reads.samples stay reads.habits landmarks).filter (·.2 ≥ EVEN_CHANCE)
  if let some (l, p) := habit then
    (at_ l (if decide (l.distanceM ≤ NEAR_FIELD_DECISIVE_M) then .habitHere else .habit), some p)
  else match reads.landmarks.find? (·.inside) with
    | some o => (at_ (toLandmark reads.samples stay.isSome o) .openSpace, none)
    | none => (street detailed, none)
where
  /-- The first of the nearest. -/
  nearest (ls : List Landmark) : Option Landmark :=
    ls.foldl (fun best l => match best with
      | some b => if decide (l.distanceM < b.distanceM) then some l else best
      | none => some l) none
  /-- The address with a street; else the nearest road, a square having none and an
  address not yet looked up neither; else the area. -/
  street (detailed : Option Result) : Option (Result × Source) :=
    match detailed.filter fun r => truthy r.address.road || truthy r.address.pedestrian with
    | some d => some (d, .residential)
    | none =>
      let area := (reads.geocode AREA_ZOOM).orElse fun _ => detailed
      match if area.any (·.type == "square") then none else reads.road () with
      | some road =>
        let r := area.getD default
        some ({ r with address := { r.address with road := some road } }, .residential)
      | none => area.map (·, .address)

/-- The chain as the fold's passes and the nights read it: the venue's name or the
street, with the city. A street says no kind (`category`): the address's venue is not
where he was. -/
def resolve (reads : Reads) (stay : Option StayShape) (slept : Bool) :
    Option Verified.Geo.SegmentMerge.ResolvedPlace :=
  let (named, share) := bestPlaceScored reads stay slept
  named.bind fun (r, src) =>
    let street := src == .residential || src == .address
    (if street then streetOf r else some r.displayName).map fun label =>
      { label, city := extractCity (some r.address), source := src.key
        category := if street then "" else r.category, type_ := if street then "" else r.type, share }

/-! ## Guards

The ranking is guarded in {@link Verified.Geo.VenuePrior}, the parser in
{@link Verified.Geo.OpeningHours}; here, one case per branch of the chain and
its two string functions. -/

section Guards

private def A : Address := {}
private def res (t c : String) (a : Address) : Result :=
  { displayName := "Somewhere, London, UK", type := t, category := c, address := a }
private def poi (n t s : String) (d : Float) : Poi :=
  { name := n, type := t, subtype := s, distanceM := d }

/-! ### `streetOf` -/

-- The square, the street, the neighbourhood, the suburb; an empty field is no name.
private def square : Address := { A with pedestrian := some "Granary Square", road := some "Stable Street" }
#guard streetOf (res "square" "place" square) == some "Granary Square"
#guard streetOf (res "residential" "highway" { A with pedestrian := some "", road := some "Caledonian Road" })
  == some "Caledonian Road"
#guard streetOf (res "suburb" "place" { A with neighbourhood := some "Barnsbury", suburb := some "Islington" })
  == some "Barnsbury"
#guard streetOf (res "pedestrian" "highway" { A with suburb := some "Islington" }) == some "Islington"
-- The address's venue and building are no street, whatever the display name begins with.
private def corner : Address :=
  { A with amenity := some "Somewhere", building := some "Kings Place", houseNumber := some "90" }
#guard streetOf (res "cafe" "amenity" { corner with road := some "York Way" }) == some "York Way"
#guard streetOf (res "cafe" "amenity" corner) == none
-- A square the address has no field for is named by itself; a road without a name is not.
#guard streetOf (res "square" "place" { A with city := some "London" }) == some "Somewhere"
#guard streetOf (res "unclassified" "highway" { A with city := some "London" }) == none

/-! ### Venues -/

private def cafe : Landmark :=
  { name := "Olivomare", type := "amenity", subtype := "restaurant", distanceM := 11 }
private def detailedAddrFields : Address :=
  { A with amenity := some "Some Cafe", road := some "Lower Belgrave Street",
           houseNumber := some "10", city := some "London" }
private def detailedAddr : Result := res "house" "building" detailedAddrFields

/-! ### The lodging override -/

private def hotel (n : String) (d : Float) : Landmark :=
  { name := n, type := "tourism", subtype := "hotel", distanceM := d }

#guard (pickLodgingOverride [hotel "Far" 60]) == none
#guard (pickLodgingOverride [hotel "Far" 60, hotel "Near" 20]).map (·.name) == some "Near"
-- An exact tie keeps the first, which is what a stable sort would do.
#guard (pickLodgingOverride [hotel "First" 20, hotel "Second" 20]).map (·.name) == some "First"
-- A restaurant is not lodging however close it is; a hospital has beds.
#guard pickLodgingOverride [{ cafe with distanceM := 1 }] == none
#guard (pickLodgingOverride [{ cafe with distanceM := 1 },
  { cafe with name := "St Elsewhere", subtype := "hospital", distanceM := 48 }]).map (·.name) == some "St Elsewhere"

/-! ### The chain

One case per branch. -/

private def stay : StayShape := { startUnix := 0, endUnix := 3600, localHour := 10 }

/-- A `geocode` from two fixed answers. Which zoom is asked is pinned by the day
gate, where a lookup miss names the coordinate. -/
private def geo (detail area : Option Result) : Int → Option Result :=
  fun z => if z == DETAIL_ZOOM then detail else if z == AREA_ZOOM then area else none

/-- Twenty café visits at ten in the morning, and none at any other kind. -/
private def cafeHabits : VenuePriors :=
  { bySubtype := [("cafe", ⟨20, [0, 0, 20, 0], (List.range 24).map fun h => if h == 10 then 20 else 0⟩)]
    totalVisits := 20 }
/-- An hour of the morning among `pois`, his habits known, the address `detail`. -/
private def reads (pois : List Poi) (detail : Option Result := some detailedAddr) : Reads :=
  { landmarks := pois, geocode := geo detail none, habits := some cafeHabits
    samples := (List.range 60).map fun m => (1, 600 + m) }
private def answer (r : Reads) (slept : Bool := false) (st : Option StayShape := some stay) :
    Option (String × String) :=
  (resolve r st slept).map fun p => (p.label, p.source)

private def cornerCafe : Poi := poi "Corner Cafe" "amenity" "cafe" 14
private def hospital : Poi :=
  { name := "Hospital U", type := "amenity", subtype := "hospital", distanceM := 40, enclosing := true }
private def bigPark : Poi :=
  { name := "Big Park", type := "leisure", subtype := "park", distanceM := 130, inside := true }

-- The building he is inside outranks every venue near him, and of two the nearer.
#guard answer (reads [hospital, cornerCafe]) == some ("Hospital U", "enclosing")
#guard answer (reads [hospital, { hospital with name := "Its Wing", distanceM := 5 }, cornerCafe])
  == some ("Its Wing", "enclosing")
-- His habits name the café 14 m off over a bookmaker at 5…
#guard answer (reads [poi "Bookie" "shop" "bookmaker" 5, cornerCafe]) == some ("Corner Cafe", "habit")
#guard answer (reads [{ cornerCafe with distanceM := 9 }]) == some ("Corner Cafe", "habitHere")
-- …but not over a second café at the same distance: neither is likelier than not,
-- so the street, whichever of them the address names…
#guard answer (reads [cornerCafe, { cornerCafe with name := "Other Cafe" }]
    (some (res "cafe" "amenity" { detailedAddrFields with amenity := some "Other Cafe" })))
  == some ("Lower Belgrave Street", "residential")
-- …nor a venue 45 m off, a lone letter box, or one the map has no name for.
#guard answer (reads [{ cornerCafe with distanceM := 45 }]) == some ("Lower Belgrave Street", "residential")
#guard answer (reads []) == some ("Lower Belgrave Street", "residential")
#guard answer (reads [{ cornerCafe with name := "", distanceM := 2 }, { cornerCafe with distanceM := 30 }])
  == some ("Lower Belgrave Street", "residential")
-- No habits, no venue.
#guard answer { reads [cornerCafe] with habits := none } == some ("Lower Belgrave Street", "residential")
-- Inside a park the park, unless he was likelier at a venue in it.
#guard answer (reads [bigPark, { cornerCafe with distanceM := 45 }]) == some ("Big Park", "openSpace")
#guard answer (reads [bigPark, cornerCafe]) == some ("Corner Cafe", "habit")

-- A night was slept in the guesthouse 5 m off, whatever café is nearer; without a
-- bed near him it is the street's, never the café's.
private def guesthouse : Poi := poi "Sea View" "tourism" "guest_house" 5
#guard answer (reads [{ cornerCafe with distanceM := 2 }, guesthouse]) (slept := true) == some ("Sea View", "lodging")
#guard answer (reads [{ cornerCafe with distanceM := 2 }, guesthouse]) (slept := true) (st := none)
  == some ("Sea View", "lodging")
#guard answer (reads [{ cornerCafe with distanceM := 2 }]) (slept := true)
  == some ("Lower Belgrave Street", "residential")

-- A square is named by its address; without a street the area answers, and
-- nothing names nothing.
#guard answer (reads [] (some (res "square" "place" { A with pedestrian := some "Granary Square" })))
  == some ("Granary Square", "residential")
#guard answer { reads [] none with geocode := geo none (some (res "" "boundary" { A with suburb := some "Barnsbury" })) }
  == some ("Barnsbury", "address")
#guard answer { reads [] none with geocode := geo none (some (res "" "boundary" A)) } == none
#guard answer (reads [] none) == none
-- Without a street in its address the nearest road, and while it has no address; a square
-- is its own name.
private def byTheRoad (area : Option Result) : Reads :=
  { reads [] none with geocode := geo none area, road := fun _ => some "York Way" }
#guard answer (byTheRoad (some (res "pedestrian" "highway" { A with suburb := some "Barnsbury" }))) == some ("York Way", "residential")
#guard answer (byTheRoad none) == some ("York Way", "residential")
#guard answer (byTheRoad (some (res "square" "place" A))) == some ("Somewhere", "address")
#guard answer { reads [] with road := fun _ => some "York Way" } == some ("Lower Belgrave Street", "residential")
-- The city is the address's, whoever named the stay.
#guard (resolve (reads [hospital]) (some stay) false).any fun p => p.city == some "London" && p.type_ == "hospital"
#guard (resolve (reads []) (some stay) false).any fun p => p.city == some "London" && p.type_ == ""

/-! ### Hours resolution -/

private def openPoi : Poi :=
  { name := "Lidl", type := "shop", subtype := "supermarket", distanceM := 8,
    openingHours := some "Mo-Sa 08:00-22:00" }

-- Monday 13:00 is inside the window: fully open.
#guard (toLandmark [(0, 780)] true openPoi).openFraction == some 1
-- Sunday is not in the spec at all: fully closed, which is evidence, not silence.
#guard (toLandmark [(6, 780)] true openPoi).openFraction == some 0
-- No stay ⇒ no hours evidence, even with a parseable tag.
#guard (toLandmark [(0, 780)] false openPoi).openFraction == none
-- Outside the parser's subset ⇒ silence, not closed.
#guard (toLandmark [(0, 780)] true { openPoi with openingHours := some "sunrise-sunset" }).openFraction == none
-- An empty tag is silence too — truthiness again.
#guard (toLandmark [(0, 780)] true { openPoi with openingHours := some "" }).openFraction == none

end Guards

end Verified.Geo.BestPlace
