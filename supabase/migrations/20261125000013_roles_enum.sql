-- Add operational staff roles: manager (daily ops, no settings/staff) and dispatcher (rider assignment & COD settlement).
alter type public.user_role add value if not exists 'manager';
alter type public.user_role add value if not exists 'dispatcher';
