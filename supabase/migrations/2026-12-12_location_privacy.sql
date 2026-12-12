-- ============================================================
-- 2026-12-12  Location privacy fix.
--
-- Bug: every Hit version saved the phone's GPS position to the profile each
-- time the app opened, so a player's map position (readable by anyone at
-- ~1 km precision) followed them around, and sometimes their city name too.
--
-- 1. From now on the app can't move a saved position unless the player
--    changes their city themselves (this protects every installed version,
--    including old ones, the moment it runs).
-- 2. Every existing player is moved back to the centre of the city they
--    have saved, so no GPS position stays stored for anyone.
--
-- Safe for all live app versions: editing your city still works exactly as
-- before (the app geocodes the new city and sends its centre).
-- Safe to re-run.
-- ============================================================

-- 1. Guard: a client may only change lat/lng together with the city.
create or replace function public.guard_profile_write()
returns trigger
language plpgsql
as $$
begin
  if current_user in ('anon', 'authenticated') then
    if tg_op = 'INSERT' then
      new.verified := false;
    else
      new.verified := old.verified;
      -- Same city → keep the saved position, whatever the app sends.
      if new.city is not distinct from old.city
         and old.lat is not null and old.lng is not null then
        new.lat := old.lat;
        new.lng := old.lng;
        new.location := old.location;
      end if;
    end if;
  end if;
  return new;
end; $$;

drop trigger if exists trg_guard_profile_write on public.profiles;
create trigger trg_guard_profile_write before insert or update
  on public.profiles for each row execute function public.guard_profile_write();

-- 2. Repair: move every player to the centre of their saved city.
-- (Centres looked up from OpenStreetMap, rounded to 2 decimals like the app.)
with centres(city, lat, lng) as (values
  ('91770', 34.06, -118.08),
  ('Agoura Hills, CA', 34.15, -118.77),
  ('Alameda, CA', 37.77, -122.24),
  ('Alexandria, VA', 38.81, -77.05),
  ('Anaheim, CA', 33.83, -117.91),
  ('Ashburn, VA', 39.03, -77.47),
  ('Barcelona, Barcelona', 41.38, 2.18),
  ('Berkeley, CA', 37.87, -122.27),
  ('Boston, MA', 42.36, -71.06),
  ('Brentwood, CA', 37.93, -121.7),
  ('Castro Valley, CA', 37.71, -122.07),
  ('Centennial, CO', 39.58, -104.88),
  ('Chula Vista, CA', 32.64, -117.08),
  ('Daly City, CA', 37.69, -122.47),
  ('Decatur, GA', 33.77, -84.3),
  ('Dublin, CA', 37.7, -121.94),
  ('El Segundo, CA', 33.92, -118.42),
  ('Emeryville, CA', 37.83, -122.29),
  ('Folsom, CA', 38.68, -121.18),
  ('Fountain Valley, CA', 33.7, -117.96),
  ('Hercules, CA', 38.02, -122.29),
  ('Huntington Beach, CA', 33.68, -118),
  ('irvine', 33.69, -117.83),
  ('Irvine, CA', 33.69, -117.83),
  ('Istanbul, Turkey', 41.01, 28.98),
  ('Lake Elsinore, CA', 33.67, -117.33),
  ('Lathrop, CA', 37.82, -121.28),
  ('los angeles', 34.05, -118.24),
  ('Los Angeles, CA', 34.05, -118.24),
  ('Madera, CA', 36.96, -120.06),
  ('Menlo Park, CA', 37.45, -122.18),
  ('Mililani, HI', 21.45, -158.01),
  ('Milpitas, CA', 37.43, -121.9),
  ('Mountain View, CA', 37.39, -122.08),
  ('Newport Beach, CA', 33.61, -117.87),
  ('Oakland, CA', 37.8, -122.27),
  ('Pasadena, CA', 34.15, -118.14),
  ('Pittsburg, CA', 38.03, -121.89),
  ('Pleasant Hill, CA', 37.95, -122.06),
  ('Pleasanton, CA', 37.66, -121.87),
  ('Rancho Cucamonga, CA', 34.12, -117.57),
  ('Redwood City, CA', 37.49, -122.23),
  ('Richmond, CA', 37.94, -122.35),
  ('Roseville, CA', 38.75, -121.29),
  ('Sacramento, CA', 38.58, -121.49),
  ('San Antonio, Central Luzon', 15.31, 120.85),
  ('San Diego, CA', 32.72, -117.16),
  ('San Francisco, CA', 37.79, -122.41),
  ('San Jacinto, CA', 33.78, -116.96),
  ('San Jose', 37.34, -121.89),
  ('San Jose, CA', 37.34, -121.89),
  ('San Marcos, CA', 33.14, -117.17),
  ('San Rafael, CA', 37.97, -122.53),
  ('San Ramon, CA', 37.76, -121.95),
  ('Santa Ana, CA', 33.75, -117.87),
  ('Santee, CA', 32.84, -116.97),
  ('Union City, CA', 37.59, -122.02),
  ('Vacaville, CA', 38.36, -121.99),
  ('Walnut Creek', 37.9, -122.06),
  ('Walnut Creek, CA', 37.9, -122.06),
  ('聖安娜, CA', 33.75, -117.87)
)
update public.profiles p
   set lat = c.lat, lng = c.lng   -- trg_profiles_location rebuilds `location`
  from centres c
 where p.city = c.city
   and (p.lat is distinct from c.lat or p.lng is distinct from c.lng);
