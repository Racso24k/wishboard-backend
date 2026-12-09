-- =====================================================================
-- Wishboard: cuentas, perfiles, tablero sincronizado, amistades y publicaciones
--
-- Principios:
--   * Todo con Row Level Security (RLS): la clave pública del frontend no
--     permite leer nada que las políticas no autoricen.
--   * El tablero de cada usuario se guarda como un documento JSONB (boards).
--     Solo su dueño lo lee directamente; los amigos lo ven a través de
--     get_friend_board(), que filtra según lo que el dueño decidió compartir.
--   * El nombre real vive en profile_private y nunca es visible para otros.
-- =====================================================================

create extension if not exists citext with schema extensions;

-- ---------------------------------------------------------------------
-- Tablas
-- ---------------------------------------------------------------------

-- Perfil público (lo que ven los demás usuarios)
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  nickname extensions.citext unique
    check (nickname ~ '^[A-Za-z0-9_.]{3,20}$'),
  avatar_url text,
  bio text check (char_length(bio) <= 160),
  share_wishes boolean not null default true,
  share_owned boolean not null default true,
  share_goals boolean not null default false,
  share_savings boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.profiles is 'Datos públicos del usuario: apodo, foto, bio y qué secciones comparte con sus amigos.';

-- Datos privados (solo el dueño)
create table public.profile_private (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text not null default '' check (char_length(full_name) <= 80),
  updated_at timestamptz not null default now()
);

comment on table public.profile_private is 'Datos básicos privados: solo los ve el propio usuario.';

-- Tablero completo del usuario (deseos, cosas, metas, setup, categorías, memorias del asistente)
create table public.boards (
  user_id uuid primary key references auth.users (id) on delete cascade,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

comment on table public.boards is 'Documento JSON con todos los datos de Wishboard del usuario; se sincroniza desde el navegador.';

-- Amistades: una fila por par de usuarios
create type public.friendship_status as enum ('pending', 'accepted');

create table public.friendships (
  id bigint generated always as identity primary key,
  requester uuid not null references auth.users (id) on delete cascade,
  addressee uuid not null references auth.users (id) on delete cascade,
  status public.friendship_status not null default 'pending',
  created_at timestamptz not null default now(),
  responded_at timestamptz,
  check (requester <> addressee)
);

-- evita duplicados en ambos sentidos (A->B y B->A)
create unique index friendships_pair_idx
  on public.friendships (least(requester, addressee), greatest(requester, addressee));
create index friendships_addressee_idx on public.friendships (addressee);

-- Publicaciones visibles para amigos
create table public.posts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  body text not null check (char_length(body) between 1 and 500),
  image_url text,
  created_at timestamptz not null default now()
);

create index posts_user_created_idx on public.posts (user_id, created_at desc);

-- ---------------------------------------------------------------------
-- Funciones auxiliares
-- ---------------------------------------------------------------------

create or replace function public.touch_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();
create trigger profile_private_touch before update on public.profile_private
  for each row execute function public.touch_updated_at();
create trigger boards_touch before insert or update on public.boards
  for each row execute function public.touch_updated_at();

-- ¿a y b son amigos aceptados?
create or replace function public.are_friends(a uuid, b uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.friendships f
    where f.status = 'accepted'
      and ((f.requester = a and f.addressee = b) or (f.requester = b and f.addressee = a))
  );
$$;

-- ¿el usuario actual ya completó su perfil (tiene apodo)?
create or replace function public.has_profile()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.profiles p where p.id = auth.uid() and p.nickname is not null);
$$;

-- Al registrarse alguien, se crean sus filas de perfil (el nombre viene de Google/GitHub si existe)
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id) values (new.id) on conflict do nothing;
  insert into public.profile_private (id, full_name)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name', ''), 80)
  )
  on conflict do nothing;
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Al aceptar una solicitud se guarda la fecha
create or replace function public.friendship_responded()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status = 'accepted' and old.status = 'pending' then
    new.responded_at := now();
  end if;
  return new;
end;
$$;

create trigger friendships_responded before update on public.friendships
  for each row execute function public.friendship_responded();

-- Tablero de un amigo, filtrado según lo que él comparte.
-- Nunca devuelve notas; los montos ahorrados solo si share_savings.
create or replace function public.get_friend_board(target uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  p public.profiles;
  d jsonb;
  result jsonb;
begin
  if auth.uid() is null then
    raise exception 'not_authenticated';
  end if;
  if target <> auth.uid() and not public.are_friends(target, auth.uid()) then
    raise exception 'not_friends';
  end if;

  select * into p from public.profiles where id = target;
  select b.data into d from public.boards b where b.user_id = target;
  d := coalesce(d, '{}'::jsonb);

  result := jsonb_build_object(
    'categories', coalesce(d -> 'categories', '[]'::jsonb),
    'shares', jsonb_build_object(
      'wishes', p.share_wishes, 'owned', p.share_owned,
      'goals', p.share_goals, 'savings', p.share_savings
    )
  );

  if p.share_wishes then
    result := result || jsonb_build_object('wishes', (
      select coalesce(jsonb_agg(
        case when p.share_savings then w - 'notes' else w - 'notes' - 'saved' end
      ), '[]'::jsonb)
      from jsonb_array_elements(coalesce(d -> 'wishes', '[]'::jsonb)) w
    ));
  end if;

  if p.share_owned then
    result := result || jsonb_build_object('owned', (
      select coalesce(jsonb_agg(o - 'notes'), '[]'::jsonb)
      from jsonb_array_elements(coalesce(d -> 'owned', '[]'::jsonb)) o
    ));
  end if;

  if p.share_goals then
    result := result || jsonb_build_object('goals', coalesce(d -> 'goals', '[]'::jsonb));
  end if;

  return result;
end;
$$;

revoke all on function public.get_friend_board(uuid) from public, anon;
grant execute on function public.get_friend_board(uuid) to authenticated;

-- ---------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------

alter table public.profiles enable row level security;
alter table public.profile_private enable row level security;
alter table public.boards enable row level security;
alter table public.friendships enable row level security;
alter table public.posts enable row level security;

-- profiles: los ve quien ya completó su perfil (para buscar amigos) y siempre el dueño
create policy "profiles: leer con perfil completo"
  on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select public.has_profile()));

create policy "profiles: el dueño actualiza"
  on public.profiles for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- profile_private: solo el dueño
create policy "profile_private: el dueño lee"
  on public.profile_private for select to authenticated
  using (id = (select auth.uid()));

create policy "profile_private: el dueño actualiza"
  on public.profile_private for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- boards: solo el dueño (los amigos usan get_friend_board)
create policy "boards: el dueño lee"
  on public.boards for select to authenticated
  using (user_id = (select auth.uid()));

create policy "boards: el dueño crea"
  on public.boards for insert to authenticated
  with check (user_id = (select auth.uid()));

create policy "boards: el dueño actualiza"
  on public.boards for update to authenticated
  using (user_id = (select auth.uid()))
  with check (user_id = (select auth.uid()));

-- friendships
create policy "friendships: ven los involucrados"
  on public.friendships for select to authenticated
  using ((select auth.uid()) in (requester, addressee));

create policy "friendships: enviar solicitud con perfil completo"
  on public.friendships for insert to authenticated
  with check (
    requester = (select auth.uid())
    and status = 'pending'
    and (select public.has_profile())
  );

create policy "friendships: el destinatario acepta"
  on public.friendships for update to authenticated
  using (addressee = (select auth.uid()) and status = 'pending')
  with check (addressee = (select auth.uid()) and status = 'accepted');

create policy "friendships: cualquiera de los dos la borra"
  on public.friendships for delete to authenticated
  using ((select auth.uid()) in (requester, addressee));

-- posts: el dueño y sus amigos
create policy "posts: dueño y amigos leen"
  on public.posts for select to authenticated
  using (user_id = (select auth.uid()) or public.are_friends(user_id, (select auth.uid())));

create policy "posts: publicar con perfil completo"
  on public.posts for insert to authenticated
  with check (user_id = (select auth.uid()) and (select public.has_profile()));

create policy "posts: el dueño borra"
  on public.posts for delete to authenticated
  using (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------
-- Storage: fotos de perfil y de publicaciones
-- Bucket público de lectura (URLs con uuid); cada usuario escribe solo en su carpeta.
-- ---------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('media', 'media', true, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'image/gif'])
on conflict (id) do nothing;

create policy "media: subir a mi carpeta"
  on storage.objects for insert to authenticated
  with check (bucket_id = 'media' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "media: actualizar mi carpeta"
  on storage.objects for update to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = (select auth.uid())::text);

create policy "media: borrar de mi carpeta"
  on storage.objects for delete to authenticated
  using (bucket_id = 'media' and (storage.foldername(name))[1] = (select auth.uid())::text);
