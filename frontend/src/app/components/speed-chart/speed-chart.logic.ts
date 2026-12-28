import type { VelocityPoint } from "../../services/health.service";

/** Each point's speed as the middle one of its own and its neighbours': where the phone
 *  finds itself again under ground, one point leaps and none beside it does. */
export function steadySpeeds(points: readonly VelocityPoint[]): number[] {
	return points.map((p, i) => {
		const near = [points[i - 1] ?? p, p, points[i + 1] ?? p].map((q) => q.speedKmh);
		return near.sort((a, b) => a - b)[1];
	});
}
