import Verified.Geo.SegmentMerge
import Verified.Geo.PathPoint
/-!
# Vehicle identity

`resolveVehicleIdentity` demotes an unclaimed `driving` leg to `vehicle`:
`driving` doubles as "unidentified vehicle-speed run", and a ride no road, street
or bus route was found for should not wear a car's name. Every confirmed drive has
its road; of the drives without one nearly all were dark minutes, a jumping fix or
a train. It keys on `effectiveMode`.

Exact. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.Geo.SegmentPasses

abbrev Mode := String

/-- A matched-path vertex. Only the path's length is read here, but it is
carried as the real array so this projection stores the whole record. -/
abbrev SPt := Verified.Geo.PathPt

/-- The pipeline's segment record. This pass reads and rewrites a subset of
it; it names the whole thing so that `Verified.Geo.PassFold` can hand the same
value to every pass in the cascade without a lossy projection at each hop. -/
abbrev Seg := Verified.Geo.SegmentMerge.Seg

-- `refinedMode ?? mode`: `SegmentMerge.effectiveMode`, the one definition. Never
-- read `refinedMode` directly; a forgotten fallback ignores every refinement.
export Verified.Geo.SegmentMerge (effectiveMode)

/-! ## `resolveVehicleIdentity` -/

def UNIDENTIFIED_VEHICLE_REASON : String :=
  "unidentified vehicle: vehicle speed, but no pass placed it on a road, a bus route or a rail line, so a car cannot be asserted"

/-- Whether some pass has placed this ride: a matched road, a named street, or
an identified bus route. All three are read for truthiness, so an empty
`matchedPath` and an empty `wayName` are both "no claim". -/
def hasVehicleClaim (s : Seg) : Bool :=
  (s.matchedPath.getD #[]).size > 0 || s.wayName.any (· != "") || s.vehicleKind.isSome

/-- Demote every unclaimed `driving` leg to `vehicle`. -/
def resolveVehicleIdentity (segments : Array Seg) : Array Seg :=
  segments.map fun s =>
    if effectiveMode s != "driving" || hasVehicleClaim s then s
    else { s with refinedMode := some "vehicle", refinedReason := some UNIDENTIFIED_VEHICLE_REASON }

/-! ## Guards -/

private def TRAIN : String := "Euston Square → Wembley Park · Metropolitan Line"

private def sg (startTs endTs : Int) (mode : Mode) (wayName : Option String := none)
    (refinedMode : Option Mode := none) (refinedReason : Option String := none)
    (vehicleKind : Option String := none) (matchedPath : Option (Array SPt) := none)
    (pointCount : Int := 5) : Seg :=
  { startTs, endTs, mode, refinedMode, wayName, vehicleKind, refinedReason, pointCount, matchedPath }

private def iview (out : Array Seg) : Array (Int × Mode × Option Mode × Option String) :=
  out.map fun s => (s.startTs, s.mode, s.refinedMode, s.refinedReason)

private def DEMOTED (startTs : Int) (mode : Mode) : Int × Mode × Option Mode × Option String :=
  (startTs, mode, some "vehicle", some UNIDENTIFIED_VEHICLE_REASON)

-- The unclaimed placeholder is demoted, a ride under way and a finished one.
#guard iview (resolveVehicleIdentity #[sg 0 100 "stationary", sg 100 200 "driving"])
  == #[(0, "stationary", none, none), DEMOTED 100 "driving"]
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving", sg 200 300 "stationary"])
  == #[DEMOTED 100 "driving", (200, "stationary", none, none)]
-- Any claim at all exempts it: a matched road, a named street, a bus route.
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (matchedPath := some #[⟨51.52, -38.13, 100⟩])])
  == #[(100, "driving", none, none)]
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (some "Euston Road")])
  == #[(100, "driving", none, none)]
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (vehicleKind := some "bus")])
  == #[(100, "driving", none, none)]
-- An empty path or way name is not a claim, and an absent path is the shape
-- the matcher actually leaves behind when it declines a leg.
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (matchedPath := some #[])]) == #[DEMOTED 100 "driving"]
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (matchedPath := none)]) == #[DEMOTED 100 "driving"]
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (some "")]) == #[DEMOTED 100 "driving"]
-- Only the `driving` placeholder is doubted.
#guard iview (resolveVehicleIdentity #[sg 100 200 "train" (some TRAIN)]) == #[(100, "train", none, none)]
#guard iview (resolveVehicleIdentity #[sg 100 200 "walking"]) == #[(100, "walking", none, none)]
-- `effectiveMode` again: refined to driving is a candidate…
#guard iview (resolveVehicleIdentity #[sg 100 200 "stationary" (refinedMode := some "driving")])
  == #[DEMOTED 100 "stationary"]
-- …refined away from driving is not.
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (refinedMode := some "train")])
  == #[(100, "driving", some "train", none)]
-- Unlike the hand-off pass, an existing reason is replaced, not appended to.
#guard iview (resolveVehicleIdentity #[sg 100 200 "driving" (refinedReason := some "earlier note")])
  == #[DEMOTED 100 "driving"]
#guard resolveVehicleIdentity #[] == #[]

end Verified.Geo.SegmentPasses
