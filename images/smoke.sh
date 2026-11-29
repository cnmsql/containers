#!/usr/bin/env bash
# Smoke test a built image end to end.
#
# Instance images (mysql, mariadb): initialize a data dir, start the server,
# write a row, take a physical backup with the image's own backup tool, prepare
# it, start a server on the prepared backup and read the row back. check-tools.sh
# only proves each binary starts; this proves the pinned server and backup tool
# actually work together (e.g. an XtraBackup too old for the server it is paired
# with fails here).
#
# ProxySQL: start proxysql exactly as the cnmsql pooler manager does (same
# flags, a config shaped like the one it writes, the image's datadir), read
# admin-version from the admin interface on 127.0.0.1:6032 and check it is the
# pinned version, run the PAUSE/RESUME and connection-pool queries the manager
# relies on, then check SIGTERM stops it cleanly.
#
# Usage:
#   images/smoke.sh <image> <mysql|mariadb|proxysql>
#
# Runs in a throwaway container as the image's own user, with no network and a
# mounted BusyBox shell (the image may have none), so the script inside is
# plain POSIX sh. The ProxySQL test reads the admin interface with the pinned
# TEST_CLIENT_IMAGE (images/common.sh), from a second container that shares the
# ProxySQL container's network namespace.
#
# Environment:
#   CONTAINER_TOOL      container CLI (default: docker)
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=images/common.sh
. "${here}/common.sh"

if [ $# -ne 2 ]; then
  echo "usage: $0 <image> <mysql|mariadb|proxysql>" >&2
  exit 2
fi
image="$1"
flavor="$2"

echo ">> smoke testing ${image} (${flavor})"

# smoke_proxysql <image>
smoke_proxysql() {
  local image="$1" tool="${CONTAINER_TOOL:-docker}" platform path dir name version user rc=0
  platform="$(${tool} image inspect --format '{{.Os}}/{{.Architecture}}' "${image}")"
  path="$(${tool} image inspect "${image}" |
    jq -r '.[0].Config.Env // [] | map(select(startswith("PATH=")))[0] // "PATH=/usr/sbin:/usr/bin:/sbin:/bin" | sub("^PATH="; "")')"
  version="$(${tool} image inspect --format '{{index .Config.Labels "co.cnmsql.image.server-version"}}' "${image}")"
  user="$(${tool} image inspect --format '{{.Config.User}}' "${image}")"
  dir="$(test_shell_dir "${platform}")"
  name="cnmsql-smoke-proxysql-$$"

  # The operator runs the pooler pod as uid 999 (cnmsql poolerUID); a local
  # run of the image should behave the same.
  if [ "${user}" != 999 ]; then
    echo "!! image user is '${user}', want 999 (the uid the operator runs the pooler as)" >&2
    return 1
  fi

  # shellcheck disable=SC2064 # expand name now
  trap "${tool} rm -f '${name}' >/dev/null 2>&1 || true" EXIT

  echo "   starting proxysql as the pooler manager does"
  # shellcheck disable=SC2016 # the script expands inside the container
  ${tool} run -d --name "${name}" --network none \
    -v "${dir}:${test_shell_mount}:ro" -e "PATH=${path}:${test_shell_mount}" \
    --entrypoint "${test_shell_mount}/sh" "${image}" -c '
      set -eu
      cfg="$(mktemp -d)/proxysql.cnf"
      cat >"${cfg}" <<EOF
admin_variables=
{
	admin_credentials="admin:smoke-password"
	mysql_ifaces="127.0.0.1:6032"
	restapi_enabled=true
	restapi_port=6070
}

mysql_variables=
{
	interfaces="0.0.0.0:6033;0.0.0.0:6034"
	default_authentication_plugin="caching_sha2_password"
	have_ssl=true
	monitor_enabled=false
	connect_timeout_server_max=10000
}
EOF
      chmod 600 "${cfg}"
      exec proxysql --foreground --exit-on-error -c "${cfg}" -D /var/lib/proxysql
    ' >/dev/null || return 1

  # shellcheck disable=SC2016 # the script expands inside the client container
  ${tool} run --rm -i --network "container:${name}" --entrypoint bash "${TEST_CLIENT_IMAGE}" -s -- "${version}" <<'EOF' || rc=1
set -euo pipefail
want="$1"
sql() {
  mariadb --no-defaults --skip-ssl -h127.0.0.1 -P6032 -uadmin -psmoke-password -N -B -e "$1"
}
for _ in $(seq 60); do
  sql 'SELECT 1' >/dev/null 2>&1 && break
  sleep 1
done
got="$(sql "SELECT variable_value FROM global_variables WHERE variable_name='admin-version'")" ||
  { echo "!! the admin interface did not answer on 127.0.0.1:6032"; exit 1; }
echo "   admin-version is ${got}"
case "${got}" in
  "${want}"|"${want}"[-_]*) ;;
  *) echo "!! admin-version '${got}' is not the pinned ${want}"; exit 1 ;;
esac
# What the manager's prestop drain runs.
sql 'PROXYSQL PAUSE' && sql 'PROXYSQL RESUME'
sql 'SELECT SUM(ConnUsed) FROM stats_mysql_connection_pool' >/dev/null
echo "   ok: PAUSE, RESUME and the connection-pool read work"
EOF

  if [ "${rc}" = 0 ]; then
    if [ "$(${tool} inspect --format '{{.State.Running}}' "${name}")" != true ]; then
      echo "!! proxysql exited during the test" >&2
      rc=1
    else
      echo "   stopping proxysql with SIGTERM"
      ${tool} stop --time 30 "${name}" >/dev/null
      local code
      code="$(${tool} inspect --format '{{.State.ExitCode}}' "${name}")"
      if [ "${code}" = 137 ]; then
        echo "!! proxysql did not stop on SIGTERM" >&2
        rc=1
      else
        echo "   ok: proxysql stopped on SIGTERM (exit ${code})"
      fi
    fi
  fi
  if [ "${rc}" != 0 ]; then
    echo "--- proxysql log"
    ${tool} logs --tail 40 "${name}" 2>&1 || true
  fi
  return "${rc}"
}

if [ "${flavor}" = proxysql ]; then
  smoke_proxysql "${image}"
  exit
fi

# shellcheck disable=SC2016 # the script expands inside the container
run_with_shell "${image}" -s -- "${flavor}" <<'EOF'
set -eu
set -o pipefail
flavor="$1"
work="$(mktemp -d)"
sock="${work}/server.sock"

if [ "${flavor}" = mysql ]; then
  server=mysqld client=mysql admin=mysqladmin backup=xtrabackup
  extra="--mysqlx=OFF --secure-file-priv="
else
  server=mariadbd client=mariadb admin=mariadb-admin backup=mariabackup
  extra=""
fi

fail() {
  echo "!! $*"
  for f in "${work}"/*.log; do echo "--- ${f}"; tail -n 30 "${f}"; done
  exit 1
}

start() {
  "${server}" --no-defaults --datadir="$1" --socket="${sock}" --skip-networking \
    --pid-file="${work}/server.pid" --log-error="${work}/server.log" ${extra} &
  for _ in $(seq 120); do
    "${admin}" --no-defaults -uroot -S "${sock}" ping >/dev/null 2>&1 && return 0
    sleep 1
  done
  fail "${server} did not start on $1"
}

stop() {
  "${admin}" --no-defaults -uroot -S "${sock}" shutdown
  wait
}

sql() {
  "${client}" --no-defaults -uroot -S "${sock}" -N -e "$1"
}

echo "   initializing a data dir"
if [ "${flavor}" = mysql ]; then
  "${server}" --no-defaults --initialize-insecure --datadir="${work}/data" \
    --log-error="${work}/init.log" || fail "initialize failed"
else
  mariadb-install-db --no-defaults --datadir="${work}/data" --skip-test-db \
    --auth-root-authentication-method=normal >"${work}/init.log" 2>&1 || fail "mariadb-install-db failed"
fi

start "${work}/data"
echo "   server $(sql 'SELECT VERSION()') is up; writing a row"
sql "CREATE DATABASE smoke; CREATE TABLE smoke.t (id INT PRIMARY KEY); INSERT INTO smoke.t VALUES (42);"

echo "   taking a physical backup with ${backup}"
"${backup}" --no-defaults --backup --target-dir="${work}/backup" --user=root --socket="${sock}" \
  >"${work}/backup.log" 2>&1 || fail "backup failed"
stop

echo "   preparing the backup"
"${backup}" --no-defaults --prepare --target-dir="${work}/backup" \
  >"${work}/prepare.log" 2>&1 || fail "prepare failed"

echo "   starting a server on the prepared backup"
start "${work}/backup"
got="$(sql 'SELECT id FROM smoke.t')"
stop
[ "${got}" = 42 ] || fail "restored row is '${got}', want 42"
echo "   ok: the row survived backup, prepare and restore"
EOF
