
#!/usr/bin/env bash
set -eo pipefail

source /usr/cloudberry-db/cloudberry-env.sh

PSQL=(psql -X -v ON_ERROR_STOP=1 -h team-05-nn -U team14 -d idp)
SOURCE=/srv/gpfdist/taxi_small.csv
DEST=/srv/gpfdist/team14/taxi_small.csv

identity=$("${PSQL[@]}" -Atc \
  "SELECT current_user || '/' || current_database()")
echo "Database identity: $identity"
test "$identity" = "team14/idp"

schema=$("${PSQL[@]}" -Atc \
  "SELECT count(*) FROM information_schema.schemata WHERE schema_name='team14'")
test "$schema" = "1"

mkdir -p /srv/gpfdist/team14
cp "$SOURCE" "$DEST"

file_bytes=$(wc -c < "$DEST" | tr -d ' ')
expected=$(($(wc -l < "$DEST") - 1))

echo "CSV bytes: $file_bytes"
echo "CSV data rows: $expected"
test "$expected" -eq 100000

"${PSQL[@]}" <<'SQL'
DROP EXTERNAL TABLE IF EXISTS team14.team14_ext;

CREATE EXTERNAL TABLE team14.team14_ext (
    pickup_day date,
    pickup_zone_id integer,
    passenger_count numeric,
    trip_distance numeric,
    amount_cents bigint,
    vendor_id integer,
    pickup_at timestamp,
    dropoff_at timestamp
)
LOCATION ('gpfdist://team-05-en:8081/team14/taxi_small.csv')
FORMAT 'CSV' (HEADER);

DROP TABLE IF EXISTS team14.team14_daily;
DROP TABLE IF EXISTS team14.team14_taxi;

CREATE TABLE team14.team14_taxi (
    pickup_day date,
    pickup_zone_id integer,
    passenger_count numeric,
    trip_distance numeric,
    amount_cents bigint,
    vendor_id integer,
    pickup_at timestamp,
    dropoff_at timestamp
)
DISTRIBUTED BY (pickup_at);
SQL

external_count=$("${PSQL[@]}" -Atc \
  "SELECT count(*) FROM team14.team14_ext")
echo "External table rows: $external_count"
test "$external_count" -eq "$expected"

"${PSQL[@]}" -c \
  "INSERT INTO team14.team14_taxi SELECT * FROM team14.team14_ext"

actual=$("${PSQL[@]}" -Atc \
  "SELECT count(*) FROM team14.team14_taxi")
echo "Internal table rows: $actual"
test "$actual" -eq "$expected"

echo "Distribution by segments:"
"${PSQL[@]}" -c \
  "SELECT gp_segment_id, count(*) AS rows
   FROM team14.team14_taxi
   GROUP BY gp_segment_id
   ORDER BY gp_segment_id"

stats=$("${PSQL[@]}" -AtF '|' -c \
  "SELECT count(*), min(n), max(n)
   FROM (
     SELECT gp_segment_id, count(*) AS n
     FROM team14.team14_taxi
     GROUP BY gp_segment_id
   ) s")

IFS='|' read -r segments smallest largest <<< "$stats"
test "$segments" -eq 2
test "$smallest" -gt 0
test "$largest" -le "$((smallest * 2))"
echo "Segment distribution check passed"

echo "Analytics query 1:"
"${PSQL[@]}" -c \
  "SELECT pickup_day,
          count(*) AS trips,
          round(sum(amount_cents)::numeric / 100, 2) AS revenue,
          round(avg(trip_distance), 2) AS avg_distance
   FROM team14.team14_taxi
   GROUP BY pickup_day
   ORDER BY pickup_day
   LIMIT 10"

zone_column=$("${PSQL[@]}" -Atc \
  "SELECT column_name
   FROM information_schema.columns
   WHERE table_schema='public'
     AND table_name='taxi_zones'
     AND lower(column_name) IN
         ('locationid','location_id','zone_id','zoneid')
   ORDER BY CASE lower(column_name)
              WHEN 'locationid' THEN 1
              WHEN 'location_id' THEN 2
              ELSE 3
            END
   LIMIT 1")

test -n "$zone_column"
echo "Taxi zones join key: $zone_column"

echo "Analytics query 2 with JOIN:"
"${PSQL[@]}" -v zone_column="$zone_column" <<'SQL'
SELECT t.pickup_zone_id,
       count(*) AS trips,
       round(sum(t.amount_cents)::numeric / 100, 2) AS revenue
FROM team14.team14_taxi t
JOIN public.taxi_zones z
  ON t.pickup_zone_id = z.:"zone_column"
GROUP BY t.pickup_zone_id
ORDER BY trips DESC
LIMIT 10;
SQL

"${PSQL[@]}" <<'SQL'
CREATE TABLE team14.team14_daily AS
SELECT pickup_day,
       count(*) AS trip_count,
       sum(amount_cents)::numeric / 100 AS revenue,
       avg(trip_distance) AS avg_distance
FROM team14.team14_taxi
GROUP BY pickup_day
DISTRIBUTED BY (pickup_day);

ANALYZE team14.team14_taxi;
ANALYZE team14.team14_daily;

SELECT count(*) AS daily_rows
FROM team14.team14_daily;

SELECT sotdtablename,
       sum(coalesce(sotdsize,0)
         + coalesce(sotdtoastsize,0)
         + coalesce(sotdadditionalsize,0)) AS bytes
FROM gp_toolkit.gp_size_of_table_disk
WHERE sotdschemaname='team14'
  AND sotdtablename IN ('team14_taxi','team14_daily')
GROUP BY sotdtablename
ORDER BY sotdtablename;

DROP EXTERNAL TABLE team14.team14_ext;
SQL

rm -f -- "$DEST"
test ! -f "$DEST"

echo "HW6 completed successfully"
