import { Injectable, inject, signal } from "@angular/core";
import { localDay } from "../chart-theme";
import type { DayStateMode } from "../modes";
import { ConnectionStateService } from "./connection-state.service";

export interface ActivityDay {
  date: string;
  steps: number;
  calories_total: number;
  calories_active: number;
  distance_km: number;
  minutes_sedentary: number;
  minutes_lightly_active: number;
  minutes_fairly_active: number;
  minutes_very_active: number;
  resting_heart_rate: number | null;
}

export interface SleepLog {
  /** Fitbit's 64-bit sleep log id. Serialised as a string on the
   *  wire because JSON can't carry bigint natively (backend stores
   *  it as bigint and BigInt.prototype.toJSON stringifies it). */
  log_id: string;
  date: string;
  /** When the night began, as a true instant. ⚠ NULLABLE, unlike a stage's:
   *  the route repairs it from the wall clock and the zone, but KEEPS the row
   *  when it cannot — a night's efficiency and stage minutes are worth showing
   *  even when its instant is unrecoverable (#1532). The wall clock itself is
   *  no longer served; it carried a "Z" it had not earned. */
  start_time_utc: string | null;
  /** When the night ended. Nullable for the same reason as `start_time_utc`. */
  end_time_utc: string | null;
  /** IANA zone the night was lived in — what turns the instants above back into
   *  the clock he saw. */
  tz?: string | null;
  duration_ms: number;
  efficiency: number;
  minutes_asleep: number;
  minutes_awake: number;
  minutes_deep: number | null;
  minutes_light: number | null;
  minutes_rem: number | null;
  minutes_wake: number | null;
  is_main_sleep: boolean;
}

export interface SleepStage {
  /** The true instant, always present: the route repairs a missing one from the
   *  wall clock and the zone, and drops a row it cannot place (#1532). The wall
   *  clock itself is no longer served — it carried a "Z" it had not earned. */
  ts_utc: string;
  /** IANA zone the night was lived in. The honest way to turn `ts_utc` into the
   *  clock he saw — it bends where a fixed offset cannot, which matters on a
   *  night he changed zones. */
  tz?: string | null;
  stage: string;
  duration_seconds: number;
}

export interface HeartRatePoint {
  /** The true instant of the reading. The route repairs a missing one from the
   *  wall clock and the zone, and drops a point it cannot place — a point is
   *  nothing but a position in time, so an unplaced one has no chart to be on
   *  (#1532). */
  ts_utc: string;
  /** IANA zone the reading was taken in, for labelling. */
  tz?: string | null;
  bpm: number;
}

export interface VelocityPoint {
  ts: number;
  lat: number;
  lon: number;
  speed_kmh: number;
  bearing: number;
}

/** One phone-battery reading: charge level (integer percent, 0–100)
 *  at a wall-clock instant. Mirrors `BatterySample` in velocity.ts. */
export interface BatterySample {
  ts: number;
  level: number;
}

/** When one device runs out (`battery_forecast::Forecast`). */
export interface BatteryForecast {
  level: number;
  /** The latest reading's instant, epoch seconds: the forecast counts from it. */
  atTs: number;
  state: "draining" | "charging" | "full";
  /** Null while charging, or without the history a forecast needs. */
  emptyAt: number | null;
  low: number | null;
  high: number | null;
  /** `pace`: the last hour's; `usual`: past days from this hour. */
  basis: "pace" | "usual" | null;
  days: number;
}

/** Both devices; null for one with no readings (`/api/battery/forecast`). */
export interface BatteryForecasts {
  phone: BatteryForecast | null;
  watch: BatteryForecast | null;
}

/** The mode a segment should be *shown* as.
 *
 *  Three fields encode it, and reading any one alone is wrong:
 *    - `mode` is the raw speed/shape classification, before any refinement.
 *    - `refinedMode` is what the OSM + rail + bus passes concluded, when they
 *      concluded anything.
 *    - `vehicleKind` turns a `driving` leg into a bus without changing `mode`.
 *
 *  The speed chart used to colour its bands off `seg.mode` alone, so the same
 *  screen showed a tube ride as "train" in the timeline and as a car in the
 *  chart. The backend has the identical helper (`segment-util.ts`) with
 *  the identical warning; this is its client-side twin. */
export function effectiveMode(seg: TrackSegment): string {
  if (seg.vehicleKind === "bus") return "bus";
  return seg.refinedMode ?? seg.mode;
}

export interface TrackSegment {
  startTs: number;
  endTs: number;
  mode: string;
  /** 0-1 probability of the chosen mode, normalised across modes. */
  confidence: number;
  /** Ratio of best mode score to runner-up. > 2 unambiguous, ~1 ambiguous. */
  confidenceMargin: number;
  avgSpeed: number;
  maxSpeed: number;
  linearity: number;
  pointCount: number;
  // OSM enrichment (optional, may not be present if Nominatim/Overpass failed)
  place?: string;
  city?: string; // city/town/village (stationary segments) — used to group consecutive same-city entries
  wayName?: string;
  refinedMode?: string;
  /** Stop-pattern refinement of a road-vehicle leg: "bus" when the leg's
   *  dwells coincide with bus stops, or its endpoints match a bus route.
   *  The mode stays "driving"; this is what makes it a bus for display.
   *  Read it through `effectiveMode()` — never off `mode` directly. */
  vehicleKind?: "bus";
  refinedReason?: string;
  /** IANA tz the segment's timestamps should be rendered in.
   *  Derived per-segment from the segment's location (stationary
   *  centroid, moving midpoint). Lets the UI show times "as you
   *  experienced them" — morning in one tz, evening in another
   *  on a travel day.
   *
   *  ⚠ NULLABLE ON THE WIRE, not merely absent. The backend derives it from a
   *  geo lookup, and it serialises a missing one as `null` — so a reader that
   *  tests `=== undefined` lets it through. That is not hypothetical: it blanked
   *  the dashboard on 2026-09-12 when Overpass was unreachable and 42 lookups
   *  went unanswered (#1153). */
  displayTz?: string | null;
  // The segment-level path arrays (snappedPath/matchedPath/walkMatchedPath)
  // are pipeline intermediates; the API strips them — drawn geometry arrives
  // once, in `episodes`.
}

export interface DayState {
  startTs: number;
  endTs: number;
  mode: DayStateMode;
  /** Human-readable place (stationary / sleeping), or the station a walk
   *  changes trains in, which then has no `wayName`. */
  place?: string;
  /** How often a name like this one has been right on the confirmed days
   *  (0–1): by the rule that named it, and for a guessed venue by how
   *  clearly it beat its neighbours (`Verified.Geo.NameConfidence`). `null`
   *  when the name has no recorded rule or is a street. */
  placeConfidence?: number | null;
  /** The metro area this state sits in — the timeline's city header. Served
   *  by the backend (`DayState.cityForState`) rather than re-derived here: the
   *  client used to join back to TrackSegment by midpoint, which was the same
   *  rule computed twice (#339). */
  city?: string;
  /** Human-readable way (moving — road, line, station-pair). */
  wayName?: string;
  /** True iff user was asleep during a moving state (sleeping on a
   *  train, etc.). Omitted on mode=sleeping where it'd be redundant. */
  asleep?: boolean;
  /** IANA tz to render this state's timestamps in. Populated from
   *  the underlying segment, or from the sleep window's tz for
   *  synthesized sleeping intervals that have no overlapping
   *  segment.
   *
   *  ⚠ NULLABLE ON THE WIRE. Lean's `Option String` renders as `null`, and the
   *  DEGRADED DAY is exactly when it is missing — which is exactly when the UI
   *  most needs to still draw. */
  tz?: string | null;
  /** For sleeping states only: minutes the user was actually asleep
   *  (Fitbit minutes_asleep). Differs from the wall-clock span by
   *  the time spent awake in bed. */
  minutesAsleep?: number;
  /** True when this state was inferred from the surrounding days rather
   *  than observed — no data for the day, but it's fully constrained
   *  (same place before and after). The timeline marks it "no data". */
  inferred?: boolean;
}

/** Display geometry for one episode, 1:1 with a DayState. The map
 *  renders these (not the raw segments) so it tells the same story as
 *  the narrative. `kind` is the only style input: solid for raw/matched,
 *  dashed for snapped/tentative, a dot for anchor. See
 *  src/geo/episode-geometry.ts. */
export interface EpisodeGeometry {
  startTs: number;
  endTs: number;
  mode: DayState["mode"];
  // Mirrors the backend EpisodeKind union (Verified/Geo/EpisodeGeometry.lean).
  // Still written by hand — the frontend has no compile-time link to the
  // backend types — but no longer only by hand: rust/backend/tests/
  // frontend_unions.rs fails the gate when this list and the backend's
  // disagree (#337).
  kind: "snapped" | "raw" | "anchor" | "tentative" | "matched" | "smoothed";
  /** `inferred`: the edge arriving at this point draws dashed: backed by
   *  neither a mapped path nor a sharp GPS fix, or (`walled`) entering a
   *  building no fix places him in and no mapped walkway crosses. */
  points: { lat: number; lon: number; ts?: number; inferred?: boolean; walled?: boolean }[];
  /** Stay label for an `anchor` episode — drives the marker popup. */
  place?: string;
}

/** IANA timezone to render a timestamp in: the covering segment's
 *  `displayTz` ("as you experienced it", same rule as the timeline),
 *  falling back to the nearest segment's, or undefined (browser tz)
 *  when the day has no tz-bearing segments. */
export function displayTzAt(segments: readonly TrackSegment[] | undefined, ts: number): string | undefined {
  if (!segments || segments.length === 0) return undefined;
  let nearest: TrackSegment | undefined;
  let nearestGap = Number.POSITIVE_INFINITY;
  for (const s of segments) {
    if (!s.displayTz) continue;
    if (ts >= s.startTs && ts <= s.endTs) return s.displayTz;
    const gap = ts < s.startTs ? s.startTs - ts : ts - s.endTs;
    if (gap < nearestGap) {
      nearestGap = gap;
      nearest = s;
    }
  }
  // ⚠ `?? undefined` COLLAPSES null, and the callers depend on it: they hand the
  // result straight to `Intl` as `timeZone`, which treats `undefined` as "use the
  // default" and THROWS on `null`. The loop above already skips falsy zones, so
  // this only narrows the type — but narrowing it here is what keeps every
  // caller from needing the same guard (#1153).
  return nearest?.displayTz ?? undefined;
}

/** One leg of a journey, as the backend assembles it
 *  (`Verified.Geo.ServedJourneys`). */
export interface JourneyLeg {
  startTs: number;
  endTs: number;
  mode: string;
  line?: string | null;
  board?: string | null;
  alight?: string | null;
}

/** A run of travelling states the timeline collapses into one row. Assembled
 *  server-side so the client does not carry a second grouping rule (#230); the
 *  two were measured to agree on every replayable golden day before the
 *  client's copy was deleted. */
export interface ServedJourney {
  startTs: number;
  endTs: number;
  legs: JourneyLeg[];
}

export interface VelocityData {
  points: VelocityPoint[];
  /** The raw, accuracy-bearing GPS fixes the map-matcher consumes — the input
   *  the drawn line is derived from. The map can overlay these so you can see
   *  the matched line against the actual GPS. Optional so an older backend that
   *  omits it doesn't break the client. */
  rawFixes?: { lat: number; lon: number; ts: number; accuracy?: number | null }[];
  segments: TrackSegment[];
  /** Non-overlapping state sequence — the "your day" narrative.
   *  Bottom layer of the three-altitude data model; sleep is folded
   *  in as a first-class mode. See src/sleep/day-state.ts. */
  states?: DayState[];
  /** Per-episode display geometry, 1:1 with `states`. Optional so an
   *  older backend that omits it doesn't break the client. */
  episodes?: EpisodeGeometry[];
  /** The day's phone-battery trace, compressed to run boundaries.
   *  Optional so an older backend that omits it doesn't break the
   *  client — the battery chart just shows "no data". */
  battery?: BatterySample[];
  /** The day's watch (Fitbit device) battery trace — one point per device
   *  sync, from `device_battery_log`. Plotted as a second series on the same
   *  chart. Optional + possibly empty (history builds going forward). */
  watchBattery?: BatterySample[];
  /** The collapsible journeys, assembled by the backend. Optional so an older
   *  backend that omits them leaves the timeline as flat rows rather than
   *  breaking. */
  journeys?: ServedJourney[];
  /** Per-phase wall-clock ms from the server-side classification pipeline. */
  timing?: Record<string, number>;
  /** The day has never been decoded and is being decoded now: its track and
   *  batteries are here, its states and journeys are not yet. */
  decoding?: boolean;
  /** A newer decode of the day is on its way: the day shown stands, and is
   *  worth asking for again shortly. */
  refreshing?: boolean;
}

/** The most recent location fix — for the live "where are they now"
 *  marker on the Map tab. */
export interface LatestFix {
  lat: number;
  lon: number;
  ts: number;
  accuracy: number | null;
}

/** One raw PhoneTrack point in the live trajectory tail (past the classified
 *  track). Lighter than a full fix — just position + time. */
export interface TrackTailPoint {
  lat: number;
  lon: number;
  ts: number;
}

export interface UserInfo {
  userId: string;
  displayName: string;
  /** ⚠ LEGACY, and NOT the same question as `connections.nextcloud.status`.
   *  A revoked credential is `needs_reauth` AND linked, so this stays true for
   *  an account that cannot fetch anything — see `routes/me.rs`, which keeps
   *  the boolean deliberately for older SPA builds. Declared here because the
   *  server sends it; the wire join reported its absence (DL-WIRE-ROUTE-DRIFT)
   *  once `/api/me` gained a response type. */
  nextcloudLinked: boolean;
  /** Per-connection status object — the richer view the reauth banner reads.
   *
   *  ⚠ NOT optional. `routes/me.rs` serializes it unconditionally, and the wire
   *  join said so (DL-WIRE-ROUTE-DRIFT: "optionality disagrees with the wire").
   *  It was declared optional for a "server older than this client" case that
   *  cannot arise — the SPA and the backend ship from this repo together. */
  connections: {
    nextcloud: { status: "active" | "needs_reauth" | "not_linked" };
  };
  /** The recipient's bounds, or `null` for the owner. The SPA clamps its
   *  day arrows to [from, to].
   *
   *  ⚠ ALWAYS PRESENT, and `null` is the owner's answer rather than an absent
   *  key — `routes/me.rs` serializes `Option<ShareWindow>` WITHOUT
   *  `skip_serializing_if`, deliberately, so a missing key would mean "an older
   *  server" instead of "not a share view". The wire join caught the `?`
   *  (DL-WIRE-ROUTE-DRIFT: "optionality disagrees with the wire"). Readers use
   *  `?.` on the VALUE, which is unaffected. */
  shareWindow: { from: string; to: string; location: boolean } | null;
}

/** Heart rate awake and at rest, one local day. The figures are absent when the
 *  day could not be measured (no sleep record, or no settled rest). */
export interface RestHrDay {
  date: string;
  median?: number;
  p25?: number;
  p75?: number;
  p05?: number;
  p95?: number;
  restMinutes?: number;
}

export interface HrvDay {
  date: string;
  daily_rmssd: number | string | null;
  deep_rmssd: number | string | null;
}

export interface BreathingDay {
  date: string;
  // DECIMAL columns come back as strings from the driver; the chart coerces.
  full_sleep_rate: number | string | null;
  deep_sleep_rate: number | string | null;
  light_sleep_rate: number | string | null;
  rem_sleep_rate: number | string | null;
}

export interface Spo2Day {
  date: string;
  // DECIMAL columns come back as strings from the driver; the chart coerces.
  avg_value: number | string | null;
  min_value: number | string | null;
  max_value: number | string | null;
}

export interface BodyDay {
  date: string;
  // DECIMAL columns come back as strings from the driver; the chart coerces.
  weight_kg: number | string | null;
  bmi: number | string | null;
  body_fat_pct: number | string | null;
}

/** `/api/body/before`: the window `/api/body?days=N` covers, and the last
 *  weight and body fat recorded before it (none for a share viewer). */
export interface BodyBefore {
  since: string;
  weight: { date: string; value: number } | null;
  bodyFat: { date: string; value: number } | null;
}

export interface ShareStatus {
  active: boolean;
  token?: string;
  url?: string;
  daysBack?: number;
  /** Whether the link shows the day's timeline and the map. */
  shareLocation?: boolean;
  createdAt?: string;
  lastAccessedAt?: string | null;
}

function today(): string {
  return localDay(new Date());
}

function yesterday(): string {
  const d = new Date();
  d.setDate(d.getDate() - 1);
  return localDay(d);
}

@Injectable({ providedIn: "root" })
export class HealthService {
  readonly user = signal<UserInfo | null>(null);
  /** When the SPA was loaded at `/share/:token`, this holds the
   *  token. Every backend call attaches it as `X-Share-Token` so
   *  the recipient is authenticated as the owner (read-only,
   *  date-windowed — enforced server-side). Null in owner mode. */
  readonly shareToken = signal<string | null>(null);
  /** The owner's share-link status, or null until first loaded.
   *  Held on the service so the toolbar quick-copy button and the
   *  settings page read one source of truth — creating, rotating or
   *  revoking a share anywhere updates the toolbar immediately. */
  readonly shareStatus = signal<ShareStatus | null>(null);
  private readonly connection = inject(ConnectionStateService);

  /** All HTTP calls go through here so the connection-state service
   *  can observe 409 reauth signals from any endpoint and flip the
   *  global banner. Mirrors `fetch`'s signature. Auto-attaches the
   *  share token header when present so share-mode SPAs work
   *  transparently. */
  private fetch(input: string, init?: RequestInit): Promise<Response> {
    const token = this.shareToken();
    if (!token) return this.connection.fetch(input, init);
    const headers = new Headers(init?.headers);
    headers.set("X-Share-Token", token);
    return this.connection.fetch(input, { ...init, headers });
  }

  /** `Response.json()` is `any` — nothing on the wire is checked against `T`.
   *  This is the single place where the backend's shape is taken on trust, so
   *  the assertion is stated here once instead of implied at every call. */
  private static async body<T>(res: Response): Promise<T> {
    // eslint-disable-next-line @typescript-eslint/no-unsafe-type-assertion -- the one place, per the doc above
    return (await res.json()) as T;
  }

  async checkAuth(): Promise<boolean> {
    try {
      const res = await this.fetch("/api/me");
      if (res.ok) {
        const info = await HealthService.body<UserInfo>(res);
        this.user.set(info);
        // Seed connection-state from /api/me so the banner can render on
        // app-load without waiting for the first 409 from a data endpoint.
        //
        // ⚠ NO FALLBACK when `connections` is absent: the handler always sends
        // it, and defaulting to "active" would fail OPEN — a healthy banner for
        // an account that may need reauth, the wrong direction to guess in.
        this.connection.setNextcloudStatus(info.connections.nextcloud.status);
        return true;
      }
    } catch {
      // not authenticated
    }
    this.user.set(null);
    return false;
  }

  // The optional `signal` on each per-day/window fetch lets a caller —
  // notably an Angular `resource()` — abort an in-flight request when
  // its inputs change. The signal flows straight into `fetch`, so a
  // superseded day-navigation cancels on the wire instead of racing to
  // completion and being discarded.
  async getHrv(days = 30, signal?: AbortSignal): Promise<HrvDay[]> {
    const res = await this.fetch(`/api/hrv?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch HRV");
    return HealthService.body<HrvDay[]>(res);
  }

  async getRestHr(days = 30, signal?: AbortSignal): Promise<RestHrDay[]> {
    const res = await this.fetch(`/api/heartrate/rest?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch resting heart rate");
    return HealthService.body<RestHrDay[]>(res);
  }

  async getBreathing(days = 30, signal?: AbortSignal): Promise<BreathingDay[]> {
    const res = await this.fetch(`/api/breathing?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch breathing rate");
    return HealthService.body<BreathingDay[]>(res);
  }

  async getSpo2(days = 30, signal?: AbortSignal): Promise<Spo2Day[]> {
    const res = await this.fetch(`/api/spo2?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch SpO2");
    return HealthService.body<Spo2Day[]>(res);
  }

  async getBody(days = 30, signal?: AbortSignal): Promise<BodyDay[]> {
    const res = await this.fetch(`/api/body?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch body");
    return HealthService.body<BodyDay[]>(res);
  }

  async getBodyBefore(days = 30, signal?: AbortSignal): Promise<BodyBefore> {
    const res = await this.fetch(`/api/body/before?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch body before");
    return HealthService.body<BodyBefore>(res);
  }

  async getActivity(days = 30, signal?: AbortSignal): Promise<ActivityDay[]> {
    const res = await this.fetch(`/api/activity?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch activity");
    return HealthService.body<ActivityDay[]>(res);
  }

  async getSleep(days = 30, signal?: AbortSignal): Promise<SleepLog[]> {
    const res = await this.fetch(`/api/sleep?days=${days}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch sleep");
    return HealthService.body<SleepLog[]>(res);
  }

  /** One date's activity row and sleep rows, whatever the Trends window. */
  async getDay(date: string, signal?: AbortSignal): Promise<{ activity: ActivityDay[]; sleep: SleepLog[] }> {
    const res = await this.fetch(`/api/day?date=${date}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch the day");
    return HealthService.body<{ activity: ActivityDay[]; sleep: SleepLog[] }>(res);
  }

  async getSleepStages(date = today(), signal?: AbortSignal): Promise<SleepStage[]> {
    const res = await this.fetch(`/api/sleep/stages?date=${date}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch sleep stages");
    return HealthService.body<SleepStage[]>(res);
  }

  async getHeartRateIntraday(date = yesterday(), signal?: AbortSignal): Promise<HeartRatePoint[]> {
    const res = await this.fetch(`/api/heartrate/intraday?date=${date}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch heart rate intraday");
    return HealthService.body<HeartRatePoint[]>(res);
  }

  async getVelocity(date = yesterday(), signal?: AbortSignal, walkMatch = true): Promise<VelocityData> {
    const tz = Intl.DateTimeFormat().resolvedOptions().timeZone;
    // walkMatch=0 asks the server to skip pedestrian map-matching, so the map can
    // render the raw walks for an A/B comparison.
    const wm = walkMatch ? "" : "&walkMatch=0";
    const res = await this.fetch(`/api/velocity?date=${date}&tz=${encodeURIComponent(tz)}${wm}`, { signal });
    if (!res.ok) throw new Error("Failed to fetch velocity data");
    return HealthService.body<VelocityData>(res);
  }

  /** The most recent location fix, for the live map marker. Returns
   *  null when there is no fix to show (no PhoneTrack data, or — for a
   *  share viewer — today is outside the share window). Never throws:
   *  a failed poll just leaves the marker where it was. */
  async getLatestFix(): Promise<LatestFix | null> {
    try {
      const res = await this.fetch(`/api/location/latest`);
      if (!res.ok) return null;
      return HealthService.body<LatestFix | null>(res);
    } catch {
      return null;
    }
  }

  /** When the phone and the watch run out. Null when it cannot be had (a
   *  share viewer, a failed request): the card then says nothing about it. */
  async getBatteryForecast(): Promise<BatteryForecasts | null> {
    try {
      const res = await this.fetch(`/api/battery/forecast`);
      if (!res.ok) return null;
      return HealthService.body<BatteryForecasts>(res);
    } catch {
      return null;
    }
  }

  /** Raw PhoneTrack fixes recorded AFTER `since` (epoch seconds) — the live
   *  trajectory tail the Map tab draws past the end of the classified track.
   *  Never throws; a failed poll just leaves the tail as-is. */
  async getLocationTail(since: number): Promise<TrackTailPoint[]> {
    try {
      const res = await this.fetch(`/api/location/tail?since=${since}`);
      if (!res.ok) return [];
      const body = await HealthService.body<unknown>(res);
      // Same trust as body<T>, taken after a real check that it is a list
      // at all — a non-array tail would otherwise be drawn as one point.
      // eslint-disable-next-line @typescript-eslint/no-unsafe-type-assertion -- checked to be a list on the next line; same trust as body<T> (above)
      return Array.isArray(body) ? (body as TrackTailPoint[]) : [];
    } catch {
      return [];
    }
  }

  /** Fire-and-forget — sets PhoneTrack's visualisation date filter to a
   * sensible default (yesterday 00:00 if before 06:00 local, else today
   * 00:00, no end). Called on dashboard load so navigating to PhoneTrack
   * always shows the relevant range. */
  async syncPhoneTrackFilter(): Promise<void> {
    const tz = Intl.DateTimeFormat().resolvedOptions().timeZone;
    try {
      await this.fetch(`/api/phonetrack/sync-filter?tz=${encodeURIComponent(tz)}`, { method: "POST" });
    } catch {
      // Non-fatal — the dashboard works regardless.
    }
  }

  // ─── Share-token management (owner only) ────────────────────
  async getShareStatus(): Promise<ShareStatus> {
    const res = await this.fetch("/api/share");
    if (!res.ok) throw new Error(`share status failed: ${res.status}`);
    return HealthService.body<ShareStatus>(res);
  }

  /** Fetch the share status and publish it on the `shareStatus`
   *  signal. Throws on failure — the settings page surfaces the
   *  error; the toolbar loader ignores it (a missing quick-copy
   *  button is harmless). */
  async refreshShareStatus(): Promise<void> {
    this.shareStatus.set(await this.getShareStatus());
  }

  /** `shareLocation` omitted keeps a rotated link's setting (on for a new one). */
  async createOrRotateShare(daysBack: number, shareLocation?: boolean): Promise<ShareStatus> {
    const res = await this.fetch("/api/share", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ daysBack, shareLocation }),
    });
    if (!res.ok) throw new Error(`share create failed: ${res.status}`);
    const status = await HealthService.body<ShareStatus>(res);
    this.shareStatus.set(status);
    return status;
  }

  /** Change how many days the existing share exposes, WITHOUT rotating
   *  the token — the recipient's link keeps working. */
  async updateShareDays(daysBack: number): Promise<ShareStatus> {
    const res = await this.fetch("/api/share", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ daysBack }),
    });
    if (!res.ok) throw new Error(`share update failed: ${res.status}`);
    const status = await HealthService.body<ShareStatus>(res);
    this.shareStatus.set(status);
    return status;
  }

  /** Turn the link's location (the day's timeline and the map) on or off —
   *  same link. */
  async updateShareLocation(shareLocation: boolean): Promise<ShareStatus> {
    const res = await this.fetch("/api/share", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ shareLocation }),
    });
    if (!res.ok) throw new Error(`share update failed: ${res.status}`);
    const status = await HealthService.body<ShareStatus>(res);
    this.shareStatus.set(status);
    return status;
  }

  async revokeShare(): Promise<void> {
    const res = await this.fetch("/api/share", { method: "DELETE" });
    if (!res.ok && res.status !== 204) throw new Error(`share revoke failed: ${res.status}`);
    this.shareStatus.set({ active: false });
  }

  /** Diagnostic logging: post `event` + arbitrary `data` to the
   *  backend, which writes it to pod stdout. Lets us observe
   *  client-side behaviour from `kubectl logs` for issues that
   *  can't be reproduced without the user's device. Best-effort;
   *  network failures are swallowed so this never breaks the UI. */
  async clientLog(event: string, data?: Record<string, unknown>): Promise<void> {
    try {
      await this.fetch("/api/client-log", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ event, data }),
      });
    } catch {
      // Best-effort — never let logging break the dashboard.
    }
  }
}
