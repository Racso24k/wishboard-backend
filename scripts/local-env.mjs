// Imprime las variables del Supabase local para las pruebas, en formato KEY=valor.
// Uso: node scripts/local-env.mjs >> "$GITHUB_ENV"   (o: eval "$(node scripts/local-env.mjs | sed 's/^/export /')")
import { execSync } from 'node:child_process'

const raw = execSync('npx supabase status -o json', { encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] })
const status = JSON.parse(raw.slice(raw.indexOf('{')))
const pick = (...names) => names.map((n) => status[n]).find(Boolean)

const url = pick('API_URL', 'api_url')
// se prefieren las claves JWT clásicas: el endpoint admin las exige
const anon = pick('ANON_KEY', 'anon_key', 'PUBLISHABLE_KEY')
const service = pick('SERVICE_ROLE_KEY', 'service_role_key', 'SECRET_KEY')

if (!url || !anon || !service) {
  console.error('No pude leer las claves de `supabase status`:', Object.keys(status).join(', '))
  process.exit(1)
}

console.log(`SUPABASE_URL=${url}`)
console.log(`SUPABASE_ANON_KEY=${anon}`)
console.log(`SUPABASE_SERVICE_KEY=${service}`)
