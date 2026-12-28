import Verified.Geo.Enrich
import Verified.Geo.StayEnrich
import Verified.Geo.Kalman
-- For `PedFix`, a fix as the phone reported it.
import Verified.Geo.WalkAnnotate
/-!
# Naming one stay from its own fixes

The stationary branch of the OSM enrichment for one stay, with the position it
is asked at computed here. `walkDwell` names a stop carved out of a walk with it
({@link Verified.Geo.StayEnrich.enrichStay}), by the same rules.
-/

namespace Verified.Geo.EnrichFold

open Verified.Geo.SegmentMerge (Seg ResolvedPlace)
open Verified.Geo.WalkAnnotate (PedFix)

/-- What the passes ask the world, each already answered in the fold's `Env`. -/
structure Reads where
  /-- `osm.nearbyWays(lat, lon)`. -/
  ways : Float → Float → Array Verified.Geo.RefineMode.NearbyWay
  /-- `osm.reverseGeocode(lat, lon, zoom)`, narrowed to the address. -/
  geocode : Float → Float → Int → Option Verified.Geo.Enrich.Address
  /-- `osm.nearbyStations(lat, lon, radiusM)`. -/
  stations : Float → Float → Float → Array Verified.Geo.TubeHop.NearbyStation
  /-- `BestPlace.resolve`. The window is
  `(startUnix, endUnix, tz)`, or `none` for the two arms without one, which the
  resolver treats differently. -/
  place : Float → Float → Bool → Option (Int × Int × String) → Option ResolvedPlace
  /-- `tzLookup(lat, lon)`, asked at the coordinate being named rather than at
  the segment's own centroid — the snap arm names a stay at the mined place's
  stored coordinates and resolves the zone there too. -/
  tzAt : Float → Float → String

/-- What a fix is off by beside the radius it reports, metres: the floor of the
fix law fitted in `tests/golden/fits/instruments/fixfit`. -/
def FIX_FLOOR_M : Float := 6.4

/-- Where he was over some fixes: their mean, each weighted by the precision it
reports, `1/(b² + accuracy²)`. Asked of the fixes as the phone reported them, not
of the day's `points`: those are pulled onto learned places
({@link Verified.Geo.PlacePrior.snapToPlace}), so a stay among many shops was
asked its name at the middle of every earlier visit nearby. -/
def centreOf (fixes : Array PedFix) : Option (Float × Float) :=
  if fixes.isEmpty then none else
  let (lat, lon, w) := fixes.foldl (fun (la, lo, w) f =>
    let a := f.accuracy.getD Verified.Geo.Kalman.DEFAULT_ACCURACY_M
    let k := 1 / (FIX_FLOOR_M * FIX_FLOOR_M + a * a)
    (la + f.lat * k, lo + f.lon * k, w + k)) (0, 0, 0)
  some (lat / w, lon / w)

/-- Name one stay from its own fixes (Home and Work outright, a residence at its
place, the rest where he was), with its `focusPlaceId`. A window with no fixes is
named at the centre the decoder gave it, and without one comes back unchanged. A
night the phone was silent was spent where the day began (`midnight`), and the stay
that holds it was there: its first fix may be from the way out. -/
def nameStay (reads : Reads) (biom : Verified.Geo.StayEnrich.Biom)
    (places : List Verified.Geo.StayEnrich.NamedPlace)
    (fixes : Array PedFix) (prev : Option Seg) (seg : Seg) (midnight : Array PedFix := #[]) : Seg :=
  let given := if seg.pointCount != 0 then none else seg.centroidLat.bind fun la => seg.centroidLon.map (la, ·)
  let over := fun (ps : Array PedFix) (a b : Int) => centreOf (ps.filter fun p => p.ts ≥ a && p.ts ≤ b)
  let silent := biom.sleeps.findSome? fun (a, b) =>
    if a < seg.endTs && b > seg.startTs && (over fixes a b).isNone then over midnight a b else none
  match (silent.or (over fixes seg.startTs seg.endTs)).or given with
  | none => seg
  | some (cLat, cLon) =>
  let nights := biom.sleeps.filter fun (a, b) => Verified.Geo.StayEnrich.hasOvernightPresence a b cLon
  let beds := nights.filterMap fun (a, b) => (over fixes a b).or (over midnight a b)
  Verified.Geo.StayEnrich.enrichStay
    { stations := reads.stations
      -- The window and the zone are the segment's, so they are bound here
      -- rather than passed through the cascade: which coordinate to ask about
      -- is the cascade's decision, and the zone follows the coordinate.
      place := fun lat lon slept withStay =>
        reads.place lat lon slept
          (if withStay then some (seg.startTs, seg.endTs, reads.tzAt lat lon) else none) }
    { biom with beds } places prev seg cLat cLon

/-! ## Guards -/

private def fx (ts : Int) (lat : Float) (acc : Float) : PedFix := ⟨ts, lat, -0.13, some acc⟩
#guard centreOf #[] == none
-- A fix of 5 m decides against one of 100 m beside it…
#guard (centreOf #[fx 0 51.5 5, fx 60 51.501 100]).any fun (la, _) => la < 51.50001
-- …and two alike share the middle.
#guard (centreOf #[fx 0 51.5 20, fx 60 51.501 20]).any fun (la, _) => (la - 51.5005).abs < 1e-9

-- A night without a fix was where the day began: the evening back there is at that bed,
-- whatever stands below it. One elsewhere is not, nor any where the day before is not known.
private def asked (midnight : Array PedFix) (lat : Float) (since : Int := 57600) : Option String :=
  let reads : Reads :=
    { ways := fun _ _ => #[], geocode := fun _ _ _ => none, stations := fun _ _ _ => #[], tzAt := fun _ _ => "UTC"
      place := fun la _ slept _ => some { label := (if slept then "bed " else "shop ") ++ toString (decide (la > 51.501)), city := none } }
  (nameStay reads { sleeps := [(-7200, 28800)] } [] #[fx 60000 lat 10] none
    { startTs := since, endTs := 86400, mode := "stationary", pointCount := 1 } midnight).place
#guard asked #[fx 0 51.5 10] 51.5001 == some "bed false"
#guard asked #[fx 0 51.5 10] 51.502 == some "shop true"
#guard asked #[] 51.5001 == some "shop false"
-- A stay that holds that night was there, not where its one fix from the way out lies.
#guard asked #[fx 0 51.5 10] 51.502 0 == some "bed false"
#guard asked #[] 51.502 0 == some "bed true"

end Verified.Geo.EnrichFold
