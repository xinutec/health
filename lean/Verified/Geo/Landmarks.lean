/-!
# Naming the venue a stay is at

Turns OSM features near a stay into the candidate venues the picker ranks: a
gap here is a place the person went, left unnamed.

Each of `amenity`, `tourism`, `leisure`, `shop`, `place` spawns its own entry,
so a cafe that is also an attraction appears twice and the picker decides.

A large institution whose footprint contains the stay outranks nearer points,
or a stay deep in a hospital is named after the nearest pharmacy. The
point-only radius fallback is for a hospital mapped as a point alone: a
university's campus eateries are destinations, and a polygon already has the
precise `encloses` test.

A railway station's building is the other enclosing institution, so an hour
inside a station is not named after its shops. Outline only: a large station's
nodes spread hundreds of metres, and a radius would claim nearby restaurants.

Pure and total. UNPROVEN; the guards pin the thresholds and the tag order.
-/
namespace Verified.Geo.Landmarks

/-- Amenity subtypes big enough that being inside one names the stay. -/
def LARGE_INSTITUTION_SUBTYPES : List String := ["hospital"]

/-- A railway station's building, as `VENUE_TAGS` files it: `(type, subtype)`. -/
def STATION_BUILDING : String × String := ("railway", "train_station")

/-- Open spaces where being inside the outline names a stay nothing else names:
from the middle of a park every venue is far. A fallback, not an enclosing
institution, which would beat the lodging rule for a hotel beside a garden.
Outline only (`encloses`); a point says nothing about where a park ends. -/
def ENCLOSING_OPEN_SPACES : List (String × String) :=
  [("leisure", "park"), ("leisure", "garden"), ("natural", "beach")]

/-- How near a point-mapped institution still counts as enclosing. -/
def LARGE_INSTITUTION_POINT_RADIUS_M : Float := 80

/-- `tourism` subtypes that mark a point of interest rather than a place a
person goes. Dropped at the end, after shaping — an artwork inside a museum
must not suppress the museum. -/
def POI_MARKER_TOURISM : List String := ["artwork", "viewpoint", "picnic_site", "information"]

/-- `amenity` subtypes that are things and not places: nobody is at a letter box
or a cycle stand for minutes, and a car park is where the car is. Dropped too. -/
def THING_AMENITIES : List String :=
  ["atm", "bbq", "bench", "bicycle_parking", "bicycle_rental", "bicycle_repair_station",
   "binoculars", "cabinet", "car_sharing", "charging_station", "clock", "compressed_air",
   "device_charging_station", "dog_toilet", "donation_box", "drinking_water", "fountain",
   "give_box", "grit_bin", "hydrant", "kick-scooter_rental", "loading_dock", "lounger",
   "luggage_locker", "motorcycle_parking", "mounting_block", "parcel_locker", "parking",
   "parking_entrance", "parking_exit", "parking_space", "payment_terminal", "photo_booth",
   "piano", "post_box", "post_depot_box", "printer", "public_bookcase", "recycling",
   "scooter_parking", "shelter", "surveillance", "table", "taxi", "telephone",
   "ticket_validator", "trolley_bay", "vacuum_cleaner", "vending_machine", "village_pump",
   "waste_basket", "waste_disposal", "water_point", "watering_place"]

/-- Tag keys that can name a venue, in priority order. The order is the
picker's tie-break; reordering it renames places. -/
def LANDMARK_TAG_KEYS : List String := ["amenity", "tourism", "leisure", "shop", "place"]

/-- Those whose features have premises, so that one without a name is still a
place he can be at. -/
def PREMISES_KEYS : List String := ["amenity", "tourism", "shop"]

/-- Tags whose named features are places the venue tags above miss:
`(key, values, the type they read as)`. The mirror fetches by this list
(`venuetags`) and files them as landmarks.

* `building=hotel`: a hotel mapped as its building alone, read as
  `tourism=hotel` so the lodging rule sees it.
* `natural=beach`: otherwise a beach afternoon is named after a car park. -/
def VENUE_TAGS : List (String × List String × String) :=
  [("building", ["hotel"], "tourism"), ("natural", ["beach"], "natural"),
   ("building", ["train_station"], "railway")]

/-- One OSM feature near the query point. -/
structure Feature where
  name : Option String
  /-- `(key, value)` pairs, as stored. -/
  tags : List (String × String)
  distanceM : Float
  /-- Does this feature's footprint contain the query point? -/
  encloses : Bool
  /-- From the point table (a node) rather than the line/area table (a way).
      ⚠ The radius fallback applies to nodes ONLY. -/
  isPoint : Bool
  deriving Inhabited, Repr

/-- One candidate venue. -/
structure Landmark where
  name : String
  type_ : String
  subtype : String
  distanceM : Float
  enclosing : Bool
  openingHours : Option String
  /-- Standing inside an open space's outline (`ENCLOSING_OPEN_SPACES`). -/
  inside : Bool := false
  deriving Inhabited, Repr, BEq

private def tagOf (tags : List (String × String)) (k : String) : Option String :=
  (tags.find? (fun p => p.1 == k)).map (·.2)

/-- Should this landmark outrank nearer point POIs? `amenity=hospital`, with the
radius fallback for points only, or a railway station's building
(`STATION_BUILDING`) by outline. See the module note. -/
def isEnclosingInstitution (type_ subtype : String) (distanceM : Float)
    (encloses isPoint : Bool) : Bool :=
  if (type_, subtype) == STATION_BUILDING then encloses && !isPoint
  else if type_ != "amenity" then false
  else if !(LARGE_INSTITUTION_SUBTYPES.contains subtype) then false
  else if encloses then true
  else isPoint && distanceM ≤ LARGE_INSTITUTION_POINT_RADIUS_M

/-- Drop what is a thing rather than a place, and the shop that is none. -/
def filterLandmarks (ls : List Landmark) : List Landmark :=
  ls.filter fun l => !((l.type_ == "tourism" && POI_MARKER_TOURISM.contains l.subtype)
    || (l.type_ == "amenity" && THING_AMENITIES.contains l.subtype)
    || (l.type_ == "shop" && l.subtype == "vacant"))

/-- Turn features into ranked candidates. Premises without a name (toilets, a
kiosk) ride along with an empty one: he can be there, and then no named venue
beside them is where he was. -/
def shapeLandmarks (points lines : List Feature) : List Landmark :=
  -- ⚠ points first, then lines — the order feeds a stable sort below, so it is
  -- the tie-break between a node and a way at the same distance.
  let tagged := points.map (fun f => (f, true)) ++ lines.map (fun f => (f, false))
  let out := tagged.flatMap fun (f, isPoint) =>
    match f.name with
    | none => PREMISES_KEYS.filterMap fun k => (tagOf f.tags k).map fun sub =>
        { name := "", type_ := k, subtype := sub, distanceM := f.distanceM, enclosing := false
        , openingHours := tagOf f.tags "opening_hours" }
    | some name =>
      let byTag := LANDMARK_TAG_KEYS.flatMap fun k =>
        match tagOf f.tags k with
        | none => []
        | some sub =>
          [{ name, type_ := k, subtype := sub, distanceM := f.distanceM
           , enclosing := isEnclosingInstitution k sub f.distanceM f.encloses isPoint
           , openingHours := tagOf f.tags "opening_hours"
           , inside := ENCLOSING_OPEN_SPACES.contains (k, sub) && f.encloses && !isPoint }]
      -- A pedestrian way is a landmark with no enclosing test and no opening
      -- hours: it names a street, not a venue.
      let ped :=
        if tagOf f.tags "highway" == some "pedestrian" then
          [{ name, type_ := "highway", subtype := "pedestrian", distanceM := f.distanceM
           , enclosing := false, openingHours := none }]
        else []
      -- Only when no venue tag spoke: a building that is also a shop is the shop.
      let venue := if !byTag.isEmpty then [] else
        VENUE_TAGS.filterMap fun (k, vs, ty) =>
          (tagOf f.tags k).bind fun v =>
            if vs.contains v then
              some { name, type_ := ty, subtype := v, distanceM := f.distanceM
                   , enclosing := isEnclosingInstitution ty v f.distanceM f.encloses isPoint
                   , openingHours := tagOf f.tags "opening_hours"
                   , inside := ENCLOSING_OPEN_SPACES.contains (ty, v) && f.encloses && !isPoint }
            else none
      byTag ++ venue ++ ped
  -- Stable, by distance only. Ties keep the order above, which is why points
  -- come first.
  filterLandmarks (out.mergeSort (fun a b => a.distanceM ≤ b.distanceM))

/-! ## Guards -/

private def feat (name : String) (tags : List (String × String)) (d : Float)
    (encloses := false) (isPoint := true) : Feature :=
  { name := some name, tags, distanceM := d, encloses, isPoint }

-- One tag, one landmark.
#guard (shapeLandmarks [feat "The Invented Arms" [("amenity", "restaurant")] 12] []).length == 1
#guard ((shapeLandmarks [feat "The Invented Arms" [("amenity", "restaurant")] 12] []).head!).subtype
       == "restaurant"

-- A named hotel building is the hotel, as `tourism=hotel` would say…
#guard (shapeLandmarks [] [feat "The Hotel" [("building", "hotel")] 20 (isPoint := false)]).map
    (fun l => (l.type_, l.subtype)) == [("tourism", "hotel")]
-- …but a building that carries its own venue tag is that venue alone, and a
-- block of flats is no venue.
#guard (shapeLandmarks [] [feat "X" [("building", "hotel"), ("amenity", "bar")] 20 (isPoint := false)]).map
    (fun l => (l.type_, l.subtype)) == [("amenity", "bar")]
#guard shapeLandmarks [] [feat "Flats" [("building", "apartments")] 20 (isPoint := false)] == []
-- Inside a park's or a beach's outline is inside it; its point, or outside the
-- outline, is not; and it is no enclosing institution, which outranks venues.
#guard (shapeLandmarks [] [feat "P" [("leisure", "park")] 130 (encloses := true) (isPoint := false)]).map
    (fun l => (l.inside, l.enclosing)) == [(true, false)]
#guard (shapeLandmarks [] [feat "P" [("leisure", "park")] 130 (encloses := false) (isPoint := false)]).map
    (·.inside) == [false]
#guard (shapeLandmarks [feat "P" [("leisure", "park")] 5 (encloses := true)] []).map (·.inside) == [false]
#guard (shapeLandmarks [] [feat "B" [("natural", "beach")] 40 (encloses := true) (isPoint := false)]).map
    (·.inside) == [true]
-- A named beach is a place; other natural features are not.
#guard (shapeLandmarks [] [feat "La Concha" [("natural", "beach")] 40 (isPoint := false)]).map
    (fun l => (l.type_, l.subtype)) == [("natural", "beach")]
#guard shapeLandmarks [] [feat "A Wood" [("natural", "wood")] 40 (isPoint := false)] == []

-- Two tags, two landmarks — the picker resolves precedence, not this.
#guard (shapeLandmarks [feat "X" [("amenity", "cafe"), ("tourism", "attraction")] 10] []).length == 2

-- Premises without a name are a candidate without one; an unnamed park is none.
private def unnamed (tags : List (String × String)) : Feature :=
  { name := none, tags, distanceM := 5, encloses := true, isPoint := false }
#guard (shapeLandmarks [] [unnamed [("amenity", "toilets")]]).map (fun l => (l.name, l.subtype, l.enclosing))
       == [("", "toilets", false)]
#guard shapeLandmarks [] [unnamed [("leisure", "park")]] == []
-- A thing is no candidate, whatever it is called.
#guard shapeLandmarks [feat "HA9 1D" [("amenity", "post_box")] 5, feat "Unit 4" [("shop", "vacant")] 5]
       [unnamed [("amenity", "bench")]] == []

-- Sorted by distance, nearest first.
#guard ((shapeLandmarks [feat "Far" [("shop", "bakery")] 90, feat "Near" [("shop", "bakery")] 5] []).head!).name
       == "Near"

-- A tourism marker is dropped; a real tourism venue is kept.
#guard (shapeLandmarks [feat "Statue" [("tourism", "artwork")] 3] []).length == 0
#guard (shapeLandmarks [feat "Museum" [("tourism", "museum")] 3] []).length == 1

-- Opening hours ride along when present.
#guard ((shapeLandmarks [feat "Cafe" [("amenity", "cafe"), ("opening_hours", "Mo-Fr 09:00-17:00")] 4] []).head!).openingHours
       == some "Mo-Fr 09:00-17:00"

-- A pedestrian way is a landmark, and never an institution.
#guard ((shapeLandmarks [feat "Market Sq" [("highway", "pedestrian")] 6] []).head!).type_ == "highway"

-- The enclosing rule, case by case.
-- A hospital whose footprint contains the stay: definitive.
#guard isEnclosingInstitution "amenity" "hospital" 500 true false == true
-- A hospital mapped as a point, inside the campus radius.
#guard isEnclosingInstitution "amenity" "hospital" 50 false true == true
-- …but not beyond it.
#guard isEnclosingInstitution "amenity" "hospital" 100 false true == false
-- A hospital mapped as a way does not get the radius fallback — a polygon
-- already carries `encloses`, so the loose radius must not widen it.
#guard isEnclosingInstitution "amenity" "hospital" 50 false false == false
-- A university is not a large institution here: its campus eateries are
-- destinations in their own right (05-14).
#guard isEnclosingInstitution "amenity" "university" 10 true false == false
-- Only `amenity` at all…
#guard isEnclosingInstitution "shop" "hospital" 10 true false == false
-- …and the station building: its outline encloses, nothing else about it does.
#guard isEnclosingInstitution "railway" "train_station" 500 true false == true
#guard isEnclosingInstitution "railway" "train_station" 10 false false == false
#guard isEnclosingInstitution "railway" "train_station" 10 true true == false
#guard isEnclosingInstitution "railway" "station" 10 true false == false
-- Shaped: a named station building the stay is inside is an enclosing landmark
-- filed under `railway`; a hotel's building never is.
#guard (shapeLandmarks [] [feat "Gare M" [("building", "train_station")] 60 (encloses := true) (isPoint := false)]).map
    (fun l => (l.type_, l.subtype, l.enclosing)) == [("railway", "train_station", true)]
#guard (shapeLandmarks [] [feat "Gare M" [("building", "train_station")] 60 (isPoint := false)]).map
    (·.enclosing) == [false]
#guard (shapeLandmarks [] [feat "H" [("building", "hotel")] 5 (encloses := true) (isPoint := false)]).map
    (·.enclosing) == [false]

end Verified.Geo.Landmarks
