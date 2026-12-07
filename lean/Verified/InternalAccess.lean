/-!
# Which service may read what from `/internal/v1/*`

A caller's token names it (the backend's caller table); this says which
endpoints that caller may read. Anything not listed is refused, so a new
endpoint is closed until a caller is given it here.

Pure and total. UNPROVEN; pinned by the `#guard`s.
-/

namespace Verified.InternalAccess

/-- Whether `service` may read `endpoint`. Names as the backend sends them. -/
def mayRead (service endpoint : String) : Bool :=
  match service with
  | "travel" => endpoint == "position" || endpoint == "journeys" || endpoint == "now"
  | "coach" =>
    endpoint == "places" || endpoint == "placeNow"
      || endpoint == "recovery" || endpoint == "recoveryHistory"
  | _ => false

#guard mayRead "travel" "position"
#guard mayRead "travel" "journeys"
#guard mayRead "travel" "now"
#guard !mayRead "coach" "now"
#guard !mayRead "travel" "recovery"
#guard !mayRead "coach" "position"
#guard !mayRead "coach" "journeys"
#guard mayRead "coach" "recovery"
#guard !mayRead "travel" "places"
#guard !mayRead "nobody" "journeys"

end Verified.InternalAccess
