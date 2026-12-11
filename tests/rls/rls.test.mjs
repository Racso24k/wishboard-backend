// Pruebas de seguridad (RLS) contra un Supabase LOCAL.
// Crean dos usuarios temporales y verifican quién puede leer y escribir qué.
// Uso: npm run test:rls  (necesita `npx supabase start` y las variables de scripts/local-env.mjs)
import assert from 'node:assert/strict'
import { randomBytes } from 'node:crypto'
import { after, before, describe, test } from 'node:test'

const URL = process.env.SUPABASE_URL
const ANON = process.env.SUPABASE_ANON_KEY
const SERVICE = process.env.SUPABASE_SERVICE_KEY

if (!URL || !ANON || !SERVICE) {
  throw new Error('Faltan SUPABASE_URL, SUPABASE_ANON_KEY o SUPABASE_SERVICE_KEY (ver scripts/local-env.mjs)')
}

async function call(method, path, { body, token, key = ANON, headers = {} } = {}) {
  const res = await fetch(URL + path, {
    method,
    headers: {
      apikey: key,
      'Content-Type': 'application/json',
      // un token de usuario manda; sin él, las claves JWT clásicas van también como Bearer
      ...(token ? { Authorization: `Bearer ${token}` } : key.startsWith('sb_') ? {} : { Authorization: `Bearer ${key}` }),
      ...headers,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  })
  const text = await res.text()
  let data = null
  try {
    data = text ? JSON.parse(text) : null
  } catch {
    data = text
  }
  return { status: res.status, data }
}

async function signUp(nickname) {
  const email = `rls-${nickname}-${randomBytes(3).toString('hex')}@example.test`
  const { status, data } = await call('POST', '/auth/v1/signup', { body: { email, password: randomBytes(12).toString('hex') } })
  assert.equal(status, 200, `signup ${nickname}: ${JSON.stringify(data)}`)
  assert.ok(data.access_token, 'la confirmación de correo debe estar desactivada en local')
  return { id: data.user.id, token: data.access_token, nickname }
}

const sampleBoard = {
  categories: [{ id: 'setup', name: 'Setup', icon: 'monitor' }],
  wishes: [{ id: 'w1', name: 'Monitor', categoryId: 'setup', price: 1500, saved: 600, priority: 'alta', status: 'ahorrando', notes: 'NOTA PRIVADA', createdAt: '2026-12-01T00:00:00Z' }],
  owned: [{ id: 'o1', name: 'Laptop', categoryId: 'setup', price: 4200, purchaseYear: 2024, purchaseMonth: 6, acquisition: 'propio', notes: 'NOTA PRIVADA', createdAt: '2026-12-01T00:00:00Z' }],
  goals: [{ id: 'g1', title: 'Meta secreta', type: 'personal', status: 'pendiente', progress: 0, milestones: [], createdAt: '2026-12-01T00:00:00Z' }],
  setup: {},
}

describe('RLS de Wishboard', () => {
  let ana
  let beto

  before(async () => {
    ana = await signUp('ana')
    beto = await signUp('beto')
    for (const u of [ana, beto]) {
      const r = await call('PATCH', `/rest/v1/profiles?id=eq.${u.id}`, {
        token: u.token,
        body: { nickname: `${u.nickname}_${u.id.slice(0, 6)}` },
        headers: { Prefer: 'return=representation' },
      })
      assert.equal(r.status, 200)
      const b = await call('POST', '/rest/v1/boards', { token: u.token, body: { user_id: u.id, data: sampleBoard } })
      assert.equal(b.status, 201)
    }
  })

  after(async () => {
    for (const u of [ana, beto].filter(Boolean)) {
      await call('DELETE', `/auth/v1/admin/users/${u.id}`, { key: SERVICE })
    }
  })

  test('sin sesión no se lee ningún tablero', async () => {
    const r = await call('GET', '/rest/v1/boards?select=user_id')
    assert.deepEqual(r.data, [])
  })

  test('cada usuario solo ve su propio tablero y su nombre privado', async () => {
    const boards = await call('GET', '/rest/v1/boards?select=user_id', { token: ana.token })
    assert.deepEqual(boards.data.map((b) => b.user_id), [ana.id])
    const priv = await call('GET', '/rest/v1/profile_private?select=id', { token: ana.token })
    assert.deepEqual(priv.data.map((p) => p.id), [ana.id])
  })

  test('nadie edita el perfil de otro', async () => {
    const r = await call('PATCH', `/rest/v1/profiles?id=eq.${beto.id}`, {
      token: ana.token,
      body: { bio: 'hackeado' },
      headers: { Prefer: 'return=representation' },
    })
    assert.deepEqual(r.data, [])
  })

  test('sin amistad aceptada el tablero ajeno está bloqueado', async () => {
    const r = await call('POST', '/rest/v1/rpc/get_friend_board', { token: ana.token, body: { target: beto.id } })
    assert.equal(r.status, 400)
    assert.match(JSON.stringify(r.data), /not_friends/)
  })

  test('solo el destinatario acepta la solicitud', async () => {
    const req = await call('POST', '/rest/v1/friendships', {
      token: ana.token,
      body: { requester: ana.id, addressee: beto.id },
      headers: { Prefer: 'return=representation' },
    })
    assert.equal(req.status, 201)
    const id = req.data[0].id

    const selfAccept = await call('PATCH', `/rest/v1/friendships?id=eq.${id}`, {
      token: ana.token,
      body: { status: 'accepted' },
      headers: { Prefer: 'return=representation' },
    })
    assert.deepEqual(selfAccept.data, [], 'quien envía no puede aceptarse a sí mismo')

    const accept = await call('PATCH', `/rest/v1/friendships?id=eq.${id}`, {
      token: beto.token,
      body: { status: 'accepted' },
      headers: { Prefer: 'return=representation' },
    })
    assert.equal(accept.data[0].status, 'accepted')
  })

  test('el amigo ve solo lo compartido, sin notas ni ahorros', async () => {
    const r = await call('POST', '/rest/v1/rpc/get_friend_board', { token: ana.token, body: { target: beto.id } })
    assert.equal(r.status, 200)
    const text = JSON.stringify(r.data)
    assert.ok(r.data.wishes && r.data.owned, 'deseos y cosas se comparten por defecto')
    assert.equal(r.data.goals, undefined, 'metas no se comparten por defecto')
    assert.ok(!text.includes('NOTA PRIVADA'), 'las notas nunca se comparten')
    assert.ok(r.data.wishes.every((w) => !('saved' in w)), 'los ahorros no se comparten por defecto')
  })

  test('las publicaciones solo las ven autor y amigos', async () => {
    const post = await call('POST', '/rest/v1/posts', { token: beto.token, body: { user_id: beto.id, body: 'Quiero viajar a Cusco' } })
    assert.equal(post.status, 201)
    const visible = await call('GET', `/rest/v1/posts?user_id=eq.${beto.id}&select=body`, { token: ana.token })
    assert.equal(visible.data.length, 1)
    const anon = await call('GET', '/rest/v1/posts?select=body')
    assert.deepEqual(anon.data, [])
  })

  test('cada quien puede eliminar su propia cuenta y se borra todo', async () => {
    const caro = await signUp('caro')
    await call('POST', '/rest/v1/boards', { token: caro.token, body: { user_id: caro.id, data: sampleBoard } })

    const anon = await call('POST', '/rest/v1/rpc/delete_my_account', { body: {} })
    assert.notEqual(anon.status, 204, 'sin sesión no se puede llamar')

    const del = await call('POST', '/rest/v1/rpc/delete_my_account', { token: caro.token, body: {} })
    assert.equal(del.status, 204, JSON.stringify(del.data))

    const user = await call('GET', `/auth/v1/admin/users/${caro.id}`, { key: SERVICE })
    assert.equal(user.status, 404, 'el usuario ya no existe')
    const board = await call('GET', `/rest/v1/boards?user_id=eq.${caro.id}&select=user_id`, { key: SERVICE })
    assert.deepEqual(board.data, [], 'su tablero se borró en cascada')
    const others = await call('GET', '/rest/v1/boards?select=user_id', { key: SERVICE })
    assert.ok(others.data.some((b) => b.user_id === ana.id), 'los demás tableros siguen intactos')
  })
})
