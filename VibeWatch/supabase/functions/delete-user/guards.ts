// Pure helpers for delete-user, kept apart from index.ts so they can be tested without the network.

/** How recent the last real sign-in must be before the account can be deleted. */
export const REAUTH_WINDOW_SECONDS = 15 * 60

// Every amr method records a real sign-in except these two. A refreshed token keeps the amr of the
// original sign-in, so an old stolen session cannot satisfy the check by refreshing.
const NOT_A_SIGN_IN = new Set(['token_refresh', 'anonymous'])

function decodeJwtPayload(token: string): Record<string, unknown> | null {
  const part = token.split('.')[1]
  if (!part) return null
  try {
    const b64 = part.replace(/-/g, '+').replace(/_/g, '/').padEnd(Math.ceil(part.length / 4) * 4, '=')
    const parsed = JSON.parse(atob(b64))
    return parsed && typeof parsed === 'object' ? parsed as Record<string, unknown> : null
  } catch {
    return null
  }
}

/**
 * Unix seconds of the newest sign-in recorded in the token's `amr` claim, or null.
 * Call this only on a token GoTrue has already validated (getUser): it does not verify the signature.
 */
export function lastSignInAt(token: string): number | null {
  const amr = decodeJwtPayload(token)?.amr
  if (!Array.isArray(amr)) return null
  let newest: number | null = null
  for (const entry of amr) {
    if (!entry || typeof entry !== 'object') continue
    const { method, timestamp } = entry as { method?: unknown; timestamp?: unknown }
    if (typeof method !== 'string' || NOT_A_SIGN_IN.has(method)) continue
    if (typeof timestamp !== 'number' || !Number.isFinite(timestamp)) continue
    if (newest === null || timestamp > newest) newest = timestamp
  }
  return newest
}

export function signedInRecently(token: string, nowSeconds: number, windowSeconds = REAUTH_WINDOW_SECONDS): boolean {
  const at = lastSignInAt(token)
  if (at === null) return false
  // A small allowance for clock skew in the future, none for the past.
  return at <= nowSeconds + 60 && nowSeconds - at <= windowSeconds
}

/**
 * Pseudonym for billing rows kept after deletion. HMAC-SHA-256 with a server-only key: user ids
 * are visible in public profiles, so a plain hash of the id could be recomputed and linked back.
 */
export async function pseudonymFor(userId: string, key: string): Promise<string> {
  if (!key) throw new Error('pseudonym key missing')
  const cryptoKey = await crypto.subtle.importKey(
    'raw', new TextEncoder().encode(key), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'],
  )
  const mac = await crypto.subtle.sign('HMAC', cryptoKey, new TextEncoder().encode(userId))
  return 'anon_' + Array.from(new Uint8Array(mac)).map((b) => b.toString(16).padStart(2, '0')).join('')
}
