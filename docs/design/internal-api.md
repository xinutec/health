# The internal API: what other services read from health

`/internal/v1/*` (`rust/backend/src/routes/internal_v1.rs`), for the fleet's
other apps, inside the cluster. The types are `health-api` (`rust/api`), which
each caller pins by commit, so a renamed field fails the caller's build, not
its requests. Within `v1`, fields are only added, as options; a breaking
change is a `v2` served beside it until every caller has moved.

## A token names the caller

Each caller has its own token: `INTERNAL_TOKEN_TRAVEL`, `INTERNAL_TOKEN_COACH`,
in the `x-service-token` header. Each reads `INTERNAL_USER`'s data; a caller
cannot ask for another user. A token is checked before the handler runs
(`Admitted<E>`): an unknown one is 401, an endpoint the caller is not given is
403. Which caller may read what is `Verified.InternalAccess`:

| caller | reads |
|---|---|
| travel | `position`, `journeys`, `now` |
| coach | `places`, `place/current`, `recovery`, `recovery/history` |

No token set admits nobody. One token can be rotated without the other. The
network policy admits the `coach` and `travel` namespaces on the app's port.

## The endpoints

- **`position`**: the owner's newest fix, from `motion_log`, which the
  OwnTracks proxy writes as each fix passes; `null` when there is none.
  travel reads it once a minute: nothing is pushed to anyone.
- **`now`**: what the owner is doing (`stationary` at a place, `walking`,
  `train` with its line, `driving`), since when, from today's decoded day.
  A day in progress is decoded through its last observation and no further
  (`Observation.observedMinutes`); a day decoded whole runs to midnight. Either
  way the answer is cut at the newest fix the decode saw (`until`: the
  decode's time or the newest fix, the earlier): `Verified.Journeys.nowAt`. A
  caller compares `until` with its own newest fix to know how far behind it
  is. A read queues today for the decode worker once the phone is ahead of
  the decode: by a minute while the owner is moving (`MOVING_REFRESH_S`, so a
  ride begun on a walk shows within a minute or two), by `VIEW_REFRESH_S`
  otherwise. Each decode is 10-25 s of the worker.
- **`place/current`**: the mined place that fix is in (`pickCurrentPlace`,
  nearest within 100 m), or `null`.
- **`places`**: the owner's mined places, named as a picker shows them.
- **`recovery`**, **`recovery/history?from=&to=`**: the raw recovery picture
  as of a morning, each day against the 28 before it; numbers, never a score
  (coach composes it). A range `Verified.Recovery` will not answer is 400.
- **`journeys?fromLat=&fromLon=&toLat=&toLon=&days=`**: what the decoded days
  say about going from one point to another by train. Each point is matched
  to a mined place (`pickCurrentPlace`); unmatched, `n` is 0. A journey runs
  from a stay at `from` to the next named stay, which must be `to`, with only
  walks, train rides and unnamed stops of at most 15 minutes between: a
  longer one is a detour, not a commute. Spreads in minutes (median, p80,
  p90, by `RestHr.pct`): `access` (leaving until the first train moves),
  `walking` (the walks within it), and door to door per first line.
  `Verified.Journeys`; the window is `windowDays` (180 by default, 400 at
  most).

Callers send their own coordinates, not health's place ids: travel keeps the
owner's home and work itself, so an office move counts there the day it is
set, before health has mined the new place.
