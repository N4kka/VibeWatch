import { assert, assertEquals, assertNotEquals, assertRejects } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { lastSignInAt, pseudonymFor, REAUTH_WINDOW_SECONDS, signedInRecently } from './guards.ts'

function token(payload: unknown): string {
  const b64 = btoa(JSON.stringify(payload)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
  return `eyJhbGciOiJIUzI1NiJ9.${b64}.sig`
}

const NOW = 1_800_000_000

Deno.test('delete-user reauth: login recente accettato', () => {
  const t = token({ amr: [{ method: 'password', timestamp: NOW - 60 }] })
  assertEquals(lastSignInAt(t), NOW - 60)
  assert(signedInRecently(t, NOW))
})

Deno.test('delete-user reauth: login vecchio rifiutato', () => {
  const t = token({ amr: [{ method: 'oauth', timestamp: NOW - REAUTH_WINDOW_SECONDS - 1 }] })
  assert(!signedInRecently(t, NOW))
})

Deno.test('delete-user reauth: vale il login più recente e si ignorano metodi non di accesso', () => {
  const t = token({
    amr: [
      { method: 'password', timestamp: NOW - 86_400 },
      { method: 'token_refresh', timestamp: NOW - 5 },
      { method: 'anonymous', timestamp: NOW - 5 },
      { method: 'id_token', timestamp: NOW - 120 },
    ],
  })
  assertEquals(lastSignInAt(t), NOW - 120)
  assert(signedInRecently(t, NOW))
})

Deno.test('delete-user reauth: token senza amr o malformato rifiutato', () => {
  assert(!signedInRecently(token({ sub: 'x' }), NOW))
  assert(!signedInRecently('not-a-jwt', NOW))
  assert(!signedInRecently('a.@@@.c', NOW))
  assert(!signedInRecently(token({ amr: [{ method: 'password', timestamp: NOW + 3600 }] }), NOW))
})

Deno.test('delete-user pseudonimo: HMAC deterministico, dipende dalla chiave', async () => {
  const a = await pseudonymFor('user-1', 'key-a')
  assertEquals(a, await pseudonymFor('user-1', 'key-a'))
  assertNotEquals(a, await pseudonymFor('user-1', 'key-b'))
  assertNotEquals(a, await pseudonymFor('user-2', 'key-a'))
  assert(/^anon_[0-9a-f]{64}$/.test(a))
  const plainSha = Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode('user-1'))))
    .map((b) => b.toString(16).padStart(2, '0')).join('')
  assertNotEquals(a, 'anon_' + plainSha)
  await assertRejects(() => pseudonymFor('user-1', ''))
})
