#!/usr/bin/env bash
# End-to-end proof against real Postgres, SFTP and S3 servers. Needs only Docker.
set -euo pipefail
cd "$(dirname "$0")/.."

# No argument: run both storage types at once, each in its own containers.
if [ $# = 0 ]; then
  docker build -q -t pgb-test . >/dev/null
  bash test/run.sh sftp & a=$!
  bash test/run.sh s3 & b=$!
  rc=0; wait $a || rc=1; wait $b || rc=1
  [ $rc = 0 ] && echo "ALL PASSED" || echo "FAILED"
  exit $rc
fi
kind=$1
case $kind in sftp|s3) ;; *) echo "usage: $0 [sftp|s3]" >&2; exit 2 ;; esac

P=pgbtest-$kind-$$; T=$(mktemp -d)
cleanup() { docker rm -fv $P-sched $P-db $P-sftp $P-s3 >/dev/null 2>&1 || true; docker network rm $P >/dev/null 2>&1 || true; rm -rf "$T"; }
trap cleanup EXIT
ok()   { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; exit 1; }

docker network create $P >/dev/null

docker run -d --name $P-db --network $P -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=app postgres:17-alpine >/dev/null
mkdir "$T/ssh"
if [ $kind = sftp ]; then
  REPO=sftp:storagebox:data/pg
  ssh-keygen -q -t ed25519 -N '' -f "$T/id_ed25519"
  ssh-keygen -q -t ed25519 -N '' -f "$T/host"
  cp "$T/id_ed25519" "$T/ssh/"
  echo "$P-sftp $(cut -d' ' -f1,2 "$T/host.pub")" > "$T/ssh/known_hosts"
  sed "s/u000000.your-storagebox.de/$P-sftp/; s/u000000/box/; s/Port 23/Port 22/" ssh/config.example > "$T/ssh/config"
  docker create --name $P-sftp --network $P atmoz/sftp:alpine box::1001:100:data >/dev/null
  docker cp -q "$T/id_ed25519.pub" $P-sftp:/home/key.pub
  docker cp -q "$T/host" $P-sftp:/etc/ssh/ssh_host_ed25519_key
  docker start $P-sftp >/dev/null
  docker exec $P-sftp sh -c 'mkdir -p /home/box/.ssh && cp /home/key.pub /home/box/.ssh/authorized_keys && chown -R box /home/box/.ssh && chmod 700 /home/box/.ssh && chmod 600 /home/box/.ssh/authorized_keys'
else
  REPO=s3:http://$P-s3:9000/pgbackups
  docker run -d --name $P-s3 --network $P rclone/rclone serve s3 --addr :9000 --auth-key minio,miniosecret /data >/dev/null
  docker exec $P-s3 mkdir -p /data/pgbackups
fi

sql() { docker exec -i $P-db psql -h 127.0.0.1 -U postgres -v ON_ERROR_STOP=1 -At "$@"; }
for _ in $(seq 60); do sql -d app -c 'select 1' >/dev/null 2>&1 && break; sleep 1; done
sql -q -d app <<'S'
create role app_owner login password 'x';
create table users(id serial primary key, email text unique not null);
create table orders(id serial primary key, user_id int references users, total numeric, meta jsonb);
insert into users(email) select 'CANARY' || g || '@example.com' from generate_series(1, 20000) g;
insert into orders(user_id, total, meta) select g, g * 1.5, jsonb_build_object('n', g) from generate_series(1, 20000) g;
alter table users owner to app_owner;
S
sum() { sql -d "$1" -c "select md5(string_agg(u::text, '' order by id)) from users u; select md5(string_agg(o::text, '' order by id)) from orders o; select tableowner from pg_tables where tablename = 'users'"; }

DBS=app
pgb() {
  docker run ${MODE:---rm} --network $P -v "$T/ssh:/ssh:ro" -e PGHOST=$P-db -e PGUSER=postgres -e PGPASSWORD=secret \
    -e DATABASES="$DBS" -e RESTIC_REPOSITORY="$REPO" -e RESTIC_PASSWORD="${KEY:-testkey}" \
    -e AWS_ACCESS_KEY_ID=minio -e AWS_SECRET_ACCESS_KEY=miniosecret \
    -e CHECK_SUBSET=100% -e CONNECT_TIMEOUT="${CT:-60}" -e VERIFY_DAYS="${VDAYS:-1234567}" -e BACKUP_AT="${AT:-02:00}" pgb-test "$@"
}
count() { pgb list | grep -c '/app.dump' || true; }

new=restored
want=$(sum app)
pgb run;                                         ok "$kind: backup and test restore"
sql -q -d app -c 'delete from orders'
pgb restore app $new
[ "$(sum $new)" = "$want" ] || fail "$kind: data differs"
ok "$kind: deleted data recovered, identical, owner kept"
! pgb restore app $new 2>/dev/null || fail "$kind: overwrote a database"
ok "$kind: refuses to overwrite"
pgb globals | grep 'CREATE ROLE app_owner' >/dev/null || fail "$kind: roles missing"
ok "$kind: roles saved"
# Third run today: newest is kept, plus the oldest while history is short.
VDAYS=0 pgb run 2>/dev/null; VDAYS=0 pgb run 2>/dev/null
[ "$(count)" = 2 ] || fail "$kind: retention, $(count) snapshots"
ok "$kind: old backups pruned"
before=$(pgb list | grep -c '\.dump')
! DBS=missing pgb backup 2>/dev/null || fail "$kind: failed dump reported success"
[ "$(pgb list | grep -c '\.dump')" = "$before" ] || fail "$kind: failed dump stored"
ok "$kind: failed dump is an error and stores nothing"
! KEY=wrong pgb backup 2>/dev/null || fail "$kind: wrong key accepted"
ok "$kind: wrong key rejected"
good=$REPO; REPO=s3:http://nowhere:9000/pgbackups
! CT=5 pgb backup 2>"$T/err" || fail "$kind: unreachable storage accepted"
grep -q 'cannot open repository' "$T/err" || fail "$kind: unreachable storage not explained"
REPO=$good
ok "$kind: unreachable storage fails fast"

# Scheduler: sftp proves a good run, s3 proves it survives a bad one.
if [ $kind = sftp ]; then expect='verified app'; else expect='RUN FAILED'; DBS=missing; fi
MODE="-d --name $P-sched" AT=$(date -u -d '+5 seconds' +%T) pgb schedule >/dev/null
for _ in $(seq 45); do
  out=$(docker logs $P-sched 2>&1)
  [ "$(grep -c 'next run' <<<"$out")" -ge 2 ] && break; sleep 1
done
grep -q "$expect" <<<"$out" && [ "$(grep -c 'next run' <<<"$out")" = 2 ] || { echo "$out"; fail "$kind: scheduler"; }
ok "$kind: scheduler ran on time ($expect) and queued the next run"

if [ $kind = sftp ]; then
  docker exec $P-sftp sh -c 'ls /home/box/data/pg/config >/dev/null && ! grep -rq CANARY /home/box/data' || fail "plaintext in storage"
  ok "sftp: storage holds no plaintext"
fi
