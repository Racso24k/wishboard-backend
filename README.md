# Wishboard Backend

Backend de [Wishboard](https://racso24k.github.io/wishboard/): base de datos PostgreSQL, reglas de seguridad (Row Level Security), funciones y configuración de autenticación, todo sobre [Supabase](https://supabase.com) y versionado como código.

El frontend vive en [Racso24k/wishboard](https://github.com/Racso24k/wishboard).

## Qué hay aquí

```
wishboard-backend/
├── supabase/
│   ├── config.jsonc          auth: URLs de redirección, proveedores Google y GitHub
│   └── migrations/           un archivo SQL por cambio; nunca se edita uno ya aplicado
├── tests/rls/                pruebas de seguridad: quién puede leer y escribir qué
├── scripts/local-env.mjs     claves del Supabase local para las pruebas
├── types/database.ts         tipos TypeScript del esquema (para el frontend)
└── .github/workflows/
    ├── deploy.yml            aplica migraciones y config al proyecto real
    ├── test.yml              levanta Supabase local y corre las pruebas RLS
    └── keepalive.yml         evita que el plan gratis pause el proyecto
```

## Por qué no hay un servidor propio

Supabase ya expone una API REST sobre las tablas, maneja el login y guarda archivos. La seguridad no está en un controlador sino en la base de datos: cada tabla tiene políticas RLS que deciden qué filas puede leer o escribir cada usuario, así que la clave pública del frontend por sí sola no da acceso a nada. La lógica que necesita saltarse esas reglas de forma controlada vive en funciones `security definer` (por ejemplo `get_friend_board`).

Si más adelante hace falta lógica que no conviene en SQL (avisos, integraciones, reportes), se puede sumar una API propia o Edge Functions en `supabase/functions/` sin cambiar el esquema.

## Modelo de datos

| Tabla / función | Contenido | Quién lee | Quién escribe |
| --- | --- | --- | --- |
| `profiles` | apodo, foto, bio, qué comparte | usuarios con perfil completo y el dueño | el dueño |
| `profile_private` | nombre real | el dueño | el dueño |
| `boards` | tablero completo en JSON (deseos, cosas, metas, setup, recuerdos de Michi) | el dueño | el dueño |
| `friendships` | solicitudes y amistades | los dos involucrados | envía quien tiene perfil; acepta solo el destinatario |
| `posts` | publicaciones con foto | autor y sus amigos | el autor |
| `get_friend_board(id)` | tablero de un amigo filtrado: sin notas, ahorros solo si los comparte | amigos aceptados | no escribe |
| Storage `media/<uid>/` | fotos de perfil y publicaciones | público por URL (uuid) | cada usuario en su carpeta |

Un trigger crea `profiles` y `profile_private` al registrarse alguien, con el nombre que entrega Google o GitHub.

## Trabajo local

Requisitos: Node 20+ y Docker.

```bash
npm install
npm start                                   # Supabase local con las migraciones
eval "$(node scripts/local-env.mjs | sed 's/^/export /')"
npm run test:rls                            # pruebas de seguridad
npm stop
```

Las variables `SUPABASE_AUTH_EXTERNAL_*` deben existir (cualquier valor sirve en local), porque `config.jsonc` las referencia.

## Cambiar el esquema

1. `npm run migration:new nombre_del_cambio` crea `supabase/migrations/<fecha>_nombre_del_cambio.sql`.
2. Escribe el SQL. Toda tabla nueva lleva `enable row level security` y sus políticas.
3. `npm run reset` lo aplica en local; agrega o ajusta pruebas en `tests/rls/`.
4. Push a `main`: `test.yml` corre las pruebas y `deploy.yml` aplica la migración al proyecto real.

## Despliegue

`deploy.yml` corre en cada push a `main` que toque `supabase/` y ejecuta `db push` y `config push` con la CLI de Supabase.

Configuración del repo en GitHub (Settings > Secrets and variables > Actions):

| Nombre | Tipo | Valor |
| --- | --- | --- |
| `SUPABASE_PROJECT_REF` | variable | referencia del proyecto (`qgpqvcgxoxcljwoapzgg`) |
| `SUPABASE_URL` | variable | URL del proyecto (pública) |
| `SUPABASE_PUBLISHABLE_KEY` | variable | clave publicable (pública) |
| `SUPABASE_ACCESS_TOKEN` | secreto | token de acceso de la CLI (vence: renovarlo en Supabase > Account > Access Tokens) |
| `SUPABASE_DB_PASSWORD` | secreto | contraseña de la base de datos |
| `SUPABASE_AUTH_EXTERNAL_GITHUB_CLIENT_ID` / `_SECRET` | secreto | OAuth App de GitHub |
| `SUPABASE_AUTH_EXTERNAL_GOOGLE_CLIENT_ID` / `_SECRET` | secreto | cliente OAuth "Aplicación web" de Google Cloud |

Los proveedores OAuth usan como callback `https://<ref>.supabase.co/auth/v1/callback`.

## Eliminar cuenta

`delete_my_account()` (migración `20261211090000_delete_account.sql`) borra al usuario que la llama de `auth.users`; por las claves foráneas con `on delete cascade` se borran también su perfil, nombre privado, tablero, amistades y publicaciones. Las fotos del bucket `media` las elimina la app antes de llamarla, porque Storage no permite borrar archivos desde SQL. Solo la pueden ejecutar usuarios con sesión.

## Tipos compartidos con el frontend

`types/database.ts` tiene los tipos TypeScript de las tablas, funciones y enums, generados desde el esquema con `supabase gen types`. El frontend los copia con `npm run types:sync` y crea el cliente como `createClient<Database>()`, así un cambio de tabla rompe el build del frontend en vez de fallar en producción.

- Después de aplicar una migración: `npm run types:remote` (o `npm run types` con Supabase local) y commit del archivo.
- El workflow de pruebas regenera los tipos desde las migraciones y falla si el archivo quedó desactualizado.

## Costo

Todo corre en el plan gratuito de Supabase (500 MB de base de datos, 1 GB de archivos, 50,000 usuarios activos al mes). El plan gratis pausa el proyecto tras una semana sin uso; `keepalive.yml` hace una consulta liviana cada 3 días para evitarlo.

## Límites conocidos

- **Google en modo prueba:** solo entran los correos agregados como usuarios de prueba (hasta 100) hasta publicar la app con dominio verificado y política de privacidad.
- **Correo:** la confirmación está desactivada porque el servidor de correo incluido solo envía al equipo; para recuperar contraseñas hace falta un SMTP propio en `auth.email.smtp`.
- **Sincronización:** el tablero se guarda entero; si se edita en dos dispositivos a la vez, gana el último cambio.
