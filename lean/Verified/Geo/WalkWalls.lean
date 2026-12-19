import Verified.Geo.Metric
import Verified.FloatConst

/-!
# Walls a walk's line may not cross

A drawn walk may run through a building only when a stay put him in it or a mapped
walkway runs through it. The outlines that are neither are the walk's *walls*
(`walls`); an edge of the line that enters one is drawn dashed
(`EpisodeGeometry.guardWalls`).

* `edgeEnters`: exact on the 1e-7° grid (`QPt`) — the edge touches a wall of the
  outline, or one of its ends lies inside. Integer orientation tests, so no
  rounding decides it.
* `visited`: a stay at either end of the walk (the place he left or reached)
  lies inside the outline. Fixes during the walk are not evidence: along a
  pavement they land inside the buildings beside it (corpus: 3–6 m typical,
  one in ten 10–45 m off, whatever accuracy the phone reports).
* `passage`: a walkable way enters the outline (a concourse, an arcade).
-/

namespace Verified.Geo.WalkWalls

open Verified.Geo (QPt qPointInRing)
open Verified.FloatConst (pi)

/-! ## The exact edge test -/

/-- The sign of the turn `a → b → c`: positive left, negative right, zero
collinear. -/
def orient (a b c : QPt) : Int :=
  (b.lo - a.lo) * (c.la - a.la) - (b.la - a.la) * (c.lo - a.lo)

/-- `p` lies in the closed box of `a`, `b`; with `orient a b p = 0`, on the
closed segment. -/
def inBox (a b p : QPt) : Bool :=
  min a.la b.la ≤ p.la && p.la ≤ max a.la b.la && min a.lo b.lo ≤ p.lo && p.lo ≤ max a.lo b.lo

/-- The closed segments `a–b` and `c–d` share a point. -/
def segmentsMeet (a b c d : QPt) : Bool :=
  let o1 := orient a b c
  let o2 := orient a b d
  let o3 := orient c d a
  let o4 := orient c d b
  ((o1 > 0 && o2 < 0) || (o1 < 0 && o2 > 0)) && ((o3 > 0 && o4 < 0) || (o3 < 0 && o4 > 0))
    || (o1 == 0 && inBox a b c) || (o2 == 0 && inBox a b d)
    || (o3 == 0 && inBox c d a) || (o4 == 0 && inBox c d b)

/-- The edge `a–b` touches a wall of `ring` (its last vertex joins its first). -/
def touchesWall (a b : QPt) (ring : Array QPt) : Bool :=
  (List.range ring.size).any fun i =>
    segmentsMeet a b (ring.getD i default) (ring.getD ((i + 1) % ring.size) default)

/-- The edge `a–b` enters `ring`: it touches a wall, or an end lies inside. -/
def edgeEnters (a b : QPt) (ring : Array QPt) : Bool :=
  touchesWall a b ring || qPointInRing a ring || qPointInRing b ring

/-! ## Evidence of being inside -/

/-- A position on the grid. -/
def q (p : Float × Float) : QPt := QPt.ofLatLon p.1 p.2

/-- A stay at an end of the walk lies inside `ring`. -/
def visited (stays : Array (Float × Float)) (ring : Array QPt) : Bool :=
  stays.any fun s => qPointInRing (q s) ring

/-- The grid box of a ring: `(minLa, maxLa, minLo, maxLo)`. -/
def box (ring : Array QPt) : Int × Int × Int × Int :=
  let r0 := ring.getD 0 default
  ring.foldl (fun (a, b, c, d) p => (min a p.la, max b p.la, min c p.lo, max d p.lo))
    (r0.la, r0.la, r0.lo, r0.lo)

/-- The edge's box meets `bx`. An edge whose box misses the ring's cannot enter
it, so this only skips work. -/
def boxMeets (bx : Int × Int × Int × Int) (a b : QPt) : Bool :=
  let (la0, la1, lo0, lo1) := bx
  min a.la b.la ≤ la1 && la0 ≤ max a.la b.la && min a.lo b.lo ≤ lo1 && lo0 ≤ max a.lo b.lo

/-- A walkable way enters `ring`. -/
def passage (ways : Array (Array QPt)) (ring : Array QPt) : Bool :=
  let bx := box ring
  ways.any fun w =>
    (List.range (w.size - 1)).any fun i =>
      let a := w.getD i default
      let b := w.getD (i + 1) default
      boxMeets bx a b && edgeEnters a b ring

/-- The outlines a walk's line may not enter, as given: neither visited by a
stay at its ends nor crossed by a walkable way. -/
def wallRings (buildings : Array (Array (Float × Float))) (ways : Array (Array (Float × Float)))
    (stays : Array (Float × Float)) : Array (Array (Float × Float)) :=
  let qWays := ways.map (·.map q)
  buildings.filter fun r =>
    let qr := r.map q
    r.size ≥ 3 && !visited stays qr && !passage qWays qr

/-- `wallRings` on the grid. -/
def walls (buildings : Array (Array (Float × Float))) (ways : Array (Array (Float × Float)))
    (stays : Array (Float × Float)) : Array (Array QPt) :=
  (wallRings buildings ways stays).map (·.map q)

/-! ## Guards -/

/-- A 100 m square at 51.5 N, its west wall on -0.1. -/
private def LAT0 : Float := 51.5
private def LON0 : Float := -0.1
private def DLA : Float := 100 / 110540
private def DLO : Float := 100 / (111320 * Float.cos (51.5 * pi / 180))
private def square : Array (Float × Float) :=
  #[(LAT0, LON0), (LAT0, LON0 + DLO), (LAT0 + DLA, LON0 + DLO), (LAT0 + DLA, LON0)]

private def qs : Array QPt := square.map q
private def west : QPt := q (LAT0 + DLA / 2, LON0 - DLO * 0.5)
private def east : QPt := q (LAT0 + DLA / 2, LON0 + DLO * 1.5)
private def north : QPt := q (LAT0 + DLA * 1.5, LON0 - DLO * 0.5)
-- Through the square; beside it; ending on its wall; from inside.
#guard edgeEnters west east qs
#guard !edgeEnters west north qs
#guard edgeEnters west (q (LAT0 + DLA / 2, LON0)) qs
#guard edgeEnters (q (LAT0 + DLA / 2, LON0 + DLO / 2)) (q (LAT0 + DLA / 2, LON0 + DLO * 0.6)) qs
-- A walkway through it makes it a passage; the street beside it does not.
#guard passage #[#[q (LAT0 + DLA / 2, LON0 - DLO), q (LAT0 + DLA / 2, LON0 + DLO * 2)]] qs
#guard !passage #[#[q (LAT0 + DLA * 1.5, LON0 - DLO), q (LAT0 + DLA * 1.5, LON0 + DLO * 2)]] qs
-- Visited by a stay inside it; not by one across the street.
#guard visited #[(LAT0 + DLA / 2, LON0 + DLO / 2)] qs
#guard !visited #[(LAT0 + DLA / 2, LON0 - DLO * 0.2)] qs
-- The walls: the square, unless visited or crossed.
#guard (walls #[square] #[] #[]).size == 1
#guard (walls #[square] #[] #[(LAT0 + DLA / 2, LON0 + DLO / 2)]).size == 0
#guard (walls #[square] #[#[(LAT0 + DLA / 2, LON0 - DLO), (LAT0 + DLA / 2, LON0 + DLO * 2)]] #[]).size == 0

end Verified.Geo.WalkWalls
