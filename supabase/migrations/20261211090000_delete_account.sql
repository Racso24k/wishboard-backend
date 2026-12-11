-- Permite que cada persona elimine su cuenta desde la app (lo exige la política de datos de Google).
-- Borrar el usuario de auth.users arrastra en cascada su perfil, nombre privado, tablero,
-- amistades y publicaciones. Las fotos del bucket "media" las borra la app antes de llamar
-- a esta función, porque Storage no permite borrar sus archivos desde SQL.
create or replace function public.delete_my_account()
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'not_authenticated';
  end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;
