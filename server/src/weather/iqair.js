/** IQAir AirVisual nearest-city proxy helpers (Community API). */

const CACHE_TTL_MS = 20 * 60 * 1000;
/** @type {Map<string, { expires: number, payload: object }>} */
const cache = new Map();

function roundCoord(n) {
  return Math.round(Number(n) * 100) / 100;
}

function cacheKey(lat, lon) {
  return `${roundCoord(lat)},${roundCoord(lon)}`;
}

/** IQAir path segment: lowercase, spaces → hyphens, strip odd punctuation. */
export function iqairSlug(raw) {
  return String(raw || '')
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/&/g, ' and ')
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-+|-+$/g, '');
}

export function buildIqairMapUrl({ city, state, country }) {
  const c = iqairSlug(country);
  const s = iqairSlug(state);
  const citySlug = iqairSlug(city);
  if (c && citySlug) {
    if (s && s !== citySlug) return `https://www.iqair.com/${c}/${s}/${citySlug}`;
    return `https://www.iqair.com/${c}/${citySlug}`;
  }
  return 'https://www.iqair.com/earth';
}

/**
 * @param {number} lat
 * @param {number} lon
 * @returns {Promise<object>}
 */
export async function fetchNearestCityAirQuality(lat, lon) {
  const key = String(process.env.IQAIR_API_KEY || '').trim();
  if (!key) {
    const err = new Error('IQAir is not configured');
    err.code = 'NO_KEY';
    throw err;
  }

  const ck = cacheKey(lat, lon);
  const hit = cache.get(ck);
  if (hit && hit.expires > Date.now()) {
    return hit.payload;
  }

  const url = new URL('https://api.airvisual.com/v2/nearest_city');
  url.searchParams.set('lat', String(lat));
  url.searchParams.set('lon', String(lon));
  url.searchParams.set('key', key);

  const res = await fetch(url, {
    headers: { Accept: 'application/json' },
    signal: AbortSignal.timeout(12_000),
  });
  let body;
  try {
    body = await res.json();
  } catch {
    const err = new Error('IQAir response invalid');
    err.code = 'UPSTREAM';
    throw err;
  }
  if (!res.ok || body?.status !== 'success' || !body?.data) {
    const err = new Error(
      typeof body?.data?.message === 'string'
        ? body.data.message
        : `IQAir upstream ${res.status}`,
    );
    err.code = 'UPSTREAM';
    throw err;
  }

  const data = body.data;
  const pollution = data.current?.pollution || {};
  const aqius = Number(pollution.aqius);
  if (!Number.isFinite(aqius)) {
    const err = new Error('IQAir missing AQI');
    err.code = 'UPSTREAM';
    throw err;
  }

  // Community plan usually has aqius only; Startup+ may include p2.conc.
  const p2 = pollution.p2;
  const pm25 =
    p2 && typeof p2 === 'object' && Number.isFinite(Number(p2.conc))
      ? Number(p2.conc)
      : null;

  const city = String(data.city || '').trim() || null;
  const state = String(data.state || '').trim() || null;
  const country = String(data.country || '').trim() || null;
  const mainPollutant =
    typeof pollution.mainus === 'string' ? pollution.mainus : null;

  const payload = {
    city,
    state,
    country,
    aqius: Math.round(aqius),
    mainPollutant,
    pm25,
    fetchedAt: new Date().toISOString(),
    mapUrl: buildIqairMapUrl({ city, state, country }),
  };

  cache.set(ck, { expires: Date.now() + CACHE_TTL_MS, payload });
  return payload;
}
