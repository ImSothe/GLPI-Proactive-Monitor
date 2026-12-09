#!/usr/bin/env bash
# Pruebas de punta a punta del agente Linux contra el GLPI falso (tests/fake_glpi.py, solo 127.0.0.1).
# Mismo escenario que tests/GlpiMonitor.E2E.Tests.ps1: copia desactualizada que luego se recupera.
# Uso: bash tests/linux-e2e.sh   (necesita bash, curl, jq, flock y python3; no requiere root)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
agent="$here/../linux/glpi-monitor.sh"
tmp="$(mktemp -d)"
req="$tmp/requests.jsonl"; portfile="$tmp/port"; conf="$tmp/glpi-monitor.conf"; bk="$tmp/bk/nightly.tar.gz"
python3 "$here/fake_glpi.py" "$req" "$portfile" & srv=$!
trap 'kill "$srv" 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 100); do [ -s "$portfile" ] && break; sleep 0.1; done
[ -s "$portfile" ] || { echo "El GLPI falso no arrancó"; exit 2; }
base="http://127.0.0.1:$(cat "$portfile")/apirest.php"
mkdir -p "$(dirname "$bk")"; echo data > "$bk"; touch -d '48 hours ago' "$bk"

write_config() {  # write_config [max_tickets] [app_token] [url]
  cat > "$conf" <<EOF
GLPI_URL="${3:-$base}"
GLPI_APP_TOKEN="${2:-app}"
GLPI_USER_TOKEN="user"
COMPUTER_NAME="srv-e2e"
GROUPS_ID_ASSIGN="3"
DISK_FREE_PCT_MIN=0
DISK_FREE_PCT_CRITICAL=0
SERVICES=""
REBOOT_PENDING_MAX_DAYS=100000
BACKUP_CHECKS=("Nightly|$(dirname "$bk")/*.tar.gz|26")
MAX_TICKETS_PER_RUN=${1:-5}
STATE_DIR="$tmp/state"
LOG_FILE="$tmp/agent.log"
EOF
  chmod 600 "$conf"
}
out=""; code=0
run_agent() { rm -f "$req"; set +e; out="$(bash "$agent" -c "$conf" "$@" 2>&1)"; code=$?; set -e; }
reqs()  { [ -f "$req" ] && jq -c --arg m "$1" --arg p "$2" 'select(.method==$m and .path==$p)' "$req" || true; }
count() { reqs "$1" "$2" | grep -c . || true; }
state() { jq -r "$1" "$tmp/state/state.json"; }

failures=0
check() {  # check <descripción> <valor> <esperado>
  if [ "$2" = "$3" ]; then echo "ok   - $1"
  else echo "FAIL - $1 (esperado '$3', obtenido '$2')"; tail -15 <<<"$out" | sed 's/^/       /'; failures=$((failures + 1)); fi
}

write_config
run_agent --test
check "--test conecta" "$code" 0
check "--test encuentra el equipo" "$(grep -c 'Computer #12' <<<"$out")" 1
check "--test cierra la sesión" "$(count GET killSession)" 1

write_config 5 mal; run_agent --test
check "App-Token incorrecto → código 2" "$code" 2

write_config 5 app "http://glpi.example.com/apirest.php"; run_agent
check "URL http:// no local → código 2" "$code" 2
check "  ... sin contactar con GLPI" "$(count GET initSession)" 0
write_config

run_agent --dry-run
check "--dry-run detecta el fallo" "$code" 1
check "  ... sin llamar a GLPI" "$([ -f "$req" ] && wc -l < "$req" || echo 0)" 0
check "  ... sin guardar tickets en el estado" "$(state '.checks | length')" 0   # --test ya creó un state.json vacío

run_agent
check "primer fallo → código 1" "$code" 1
check "  ... un ticket" "$(count POST Ticket)" 1
ticket="$(reqs POST Ticket | jq -r '.body | fromjson | .input')"
check "  ... vinculado al equipo #12" "$(jq -r '.items_id.Computer[0]' <<<"$ticket")" 12
check "  ... asignado al grupo 3" "$(jq -r '._groups_id_assign' <<<"$ticket")" 3
check "  ... urgencia 4" "$(jq -r '.urgency' <<<"$ticket")" 4
check "  ... título con equipo y copia" "$(jq -r '.name | test("srv-e2e.*Nightly")' <<<"$ticket")" true
check "  ... diagnóstico adjunto" "$(reqs POST Document | grep -c uploadManifest)" 1
check "  ... estado guardado" "$(state '.checks["backup:Nightly"].ticket_id')" 1

run_agent
check "segunda ejecución → sin ticket duplicado" "$(count POST Ticket)" 0
check "  ... consulta el ticket existente" "$(count GET Ticket/1)" 1
check "  ... sin seguimiento antes de 24 h" "$(count POST ITILFollowup)" 0

curl -s -X POST "$base/_admin/ticket/1/status/5" > /dev/null
run_agent
check "ticket resuelto y el fallo sigue → ticket nuevo" "$(count POST Ticket)" 1
check "  ... el estado apunta al nuevo" "$(state '.checks["backup:Nightly"].ticket_id')" 2

touch "$bk"; run_agent
check "copia recuperada → código 0" "$code" 0
check "  ... seguimiento en el ticket #2" "$(reqs POST ITILFollowup | jq -c '.body | fromjson | .input | select(.items_id == 2 and (.content | test("Recuperado")))' | grep -c . || true)" 1
check "  ... estado limpio" "$(state '.checks | length')" 0

write_config 2; run_agent --simulate all
check "--simulate all respeta MAX_TICKETS_PER_RUN=2" "$(count POST Ticket)" 2
write_config; run_agent
check "la siguiente ejecución da los simulacros por recuperados" "$(count POST ITILFollowup)" 2
check "  ... estado limpio" "$(state '.checks | length')" 0

echo; [ "$failures" -eq 0 ] && echo "Todas las pruebas E2E de Linux pasan" || { echo "$failures fallos"; exit 1; }
