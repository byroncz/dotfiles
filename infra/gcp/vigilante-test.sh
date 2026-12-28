#!/usr/bin/env bash
# Prueba de vigilante.sh sin VM, red ni Docker: `gcloud` y `watch.sh` son
# dobles que anotan sus llamadas. Uso: bash infra/gcp/vigilante-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# El estado de la VM vive en $ESTADO; un `start` que sale bien la deja RUNNING.
cat > "$tmp/bin/gcloud" <<'FIN'
#!/usr/bin/env bash
echo "$*" >> "$LLAMADAS_GCLOUD"
case "$1 $2 $3" in
  "compute instances describe")
    [ -z "${DESCRIBE_ERROR:-}" ] || { printf '%s\n' "$DESCRIBE_ERROR" >&2; exit 1; }
    echo "WARNING: aviso de gcloud" >&2
    cat "$ESTADO" ;;
  "compute instances start")
    [ -z "${START_ERROR:-}" ] || { printf '%s\n' "$START_ERROR" >&2; exit 1; }
    echo RUNNING > "$ESTADO" ;;
  *) exit 64 ;;
esac
FIN
cat > "$tmp/watch.sh" <<'FIN'
#!/usr/bin/env bash
echo "$* ws=$DEVKIT_WS run=$DEVKIT_RUN_DIR" >> "$LLAMADAS_WATCH"
[ -d "$DEVKIT_RUN_DIR" ] || exit 9
if [ -n "${WATCH_ERROR:-}" ]; then
  printf '%s\n' "$WATCH_ERROR" >&2
  exit 1
fi
printf '%b' "${PENDIENTE-cola\tDEVKIT-9\tLista\npr\tDEVKIT-8\tfix #3\n}"
FIN
chmod +x "$tmp/bin/gcloud"
echo secreto > "$tmp/token"

fallos=0
ok() { echo "ok    $1"; }
falla() { echo "FALLA $1"; sed 's/^/      /' "$tmp/salida"; fallos=1; }

nuevo() {  # nuevo [estado de la VM]: borra los registros
  rm -f "$tmp/gcloud" "$tmp/watch"
  echo "${1:-TERMINATED}" > "$tmp/estado"
}
pasada() {  # pasada [VAR=valor]...
  env -u DEVKIT_WS -u DEVKIT_RUN_DIR -u DEVKIT_GCP_PROJECT -u DEVKIT_GCP_ZONE \
    -u DEVKIT_GCP_INSTANCE PATH="$tmp/bin:$PATH" DEVKIT_WATCH_BIN="$tmp/watch.sh" \
    DEVKIT_NOTION_TOKEN_FILE="$tmp/token" GH_TOKEN=x DEVKIT_WATCH_BOT=bot \
    ESTADO="$tmp/estado" LLAMADAS_GCLOUD="$tmp/gcloud" LLAMADAS_WATCH="$tmp/watch" "$@" \
    bash "$aqui/vigilante.sh" >"$tmp/salida" 2>&1
  rc=$?
}
starts() {
  if [ -f "$tmp/gcloud" ]; then grep -c '^compute instances start ' "$tmp/gcloud"; else echo 0; fi
}
# espera <nombre> <rc> <starts> <texto en la salida>: además, ninguna llamada a
# gcloud fuera de describe y start, y el fallo dicho en una sola línea (aparte
# del aviso de que encendía, si `start` es lo que falló).
espera() {
  local bien=1
  [ "$rc" = "$2" ] || bien=0
  [ "$(starts)" = "$3" ] || bien=0
  grep -qF -- "$4" "$tmp/salida" || bien=0
  if [ "$2" != 0 ]; then
    [ "$(grep -vc '^devkit-vigilante: enciendo ' "$tmp/salida")" = 1 ] || bien=0
  fi
  if grep -qvE '^compute instances (describe|start) ' "$tmp/gcloud" 2>/dev/null; then bien=0; fi
  if [ "$bien" = 1 ]; then ok "$1"; else falla "$1 (rc=$rc, starts=$(starts))"; fi
}
sin_preguntar() {  # sin_preguntar <nombre>
  if [ ! -e "$tmp/watch" ]; then ok "$1: no pregunta por el trabajo"; else falla "$1: no pregunta por el trabajo"; fi
}

nuevo
pasada; espera "apagada y con trabajo: enciende" 0 1 "enciendo devkit, hay trabajo: cola DEVKIT-9 Lista"
if grep -qF -- "--pendiente ws=$(cd "$aqui/../.." && pwd) run=" "$tmp/watch"; then
  ok "pregunta con --pendiente sobre el mismo clon"
else
  falla "pregunta con --pendiente sobre el mismo clon"
fi
if grep -qF -- "--project=devkit-dcz --zone=northamerica-south1-a" "$tmp/gcloud"; then
  ok "usa los valores de variables.tf"
else
  falla "usa los valores de variables.tf"
fi
pasada; espera "segunda pasada: no repite el start" 0 1 "está en RUNNING"
pasada; espera "tercera pasada: un solo start" 0 1 "está en RUNNING"

nuevo
pasada DEVKIT_GCP_PROJECT=p DEVKIT_GCP_ZONE=z DEVKIT_GCP_INSTANCE=i
espera "otra VM por entorno: enciende" 0 1 "i encendida"
if grep -qxF "compute instances start i --project=p --zone=z" "$tmp/gcloud"; then
  ok "usa proyecto, zona e instancia del entorno"
else
  falla "usa proyecto, zona e instancia del entorno"
fi

nuevo
pasada PENDIENTE='nada\n'; espera "apagada y sin trabajo: no enciende" 0 0 "no hay trabajo pendiente"

for e in RUNNING STAGING PROVISIONING STOPPING SUSPENDING SUSPENDED REPAIRING; do
  nuevo "$e"
  # Sin configuración: con la VM en este estado no hace falta.
  pasada GH_TOKEN= DEVKIT_WATCH_BOT= DEVKIT_NOTION_TOKEN_FILE=
  espera "$e: no enciende" 0 0 "está en $e"
  sin_preguntar "$e"
done

nuevo STOPPING
pasada; espera "apagándose: espera" 0 0 "está en STOPPING"
echo TERMINATED > "$tmp/estado"
pasada; espera "ya apagada: la pasada siguiente enciende" 0 1 "devkit encendida"

nuevo
pasada DESCRIBE_ERROR=$'ERROR: sin permiso\ndetalle'
espera "no puede leer el estado" 1 0 "no pude leer el estado de devkit: ERROR: sin permiso detalle"
sin_preguntar "estado ilegible"
nuevo; : > "$tmp/estado"
pasada; espera "estado vacío" 1 0 "no dio el estado"
sin_preguntar "estado vacío"

nuevo; pasada WATCH_ERROR=$'cola.sh: no pude leer Notion\nHTTP 500'
espera "watch.sh falla" 1 0 "--pendiente falló: cola.sh: no pude leer Notion HTTP 500"
nuevo; pasada PENDIENTE=
espera "watch.sh sale con 0 sin decir nada" 1 0 "no entiendo"
nuevo; pasada PENDIENTE='{"message":"Bad credentials"}\n'
espera "watch.sh responde otra cosa" 1 0 "no entiendo"

sin_configuracion() {  # sin_configuracion <nombre> <texto> VAR=valor
  nuevo; pasada "$3"
  espera "$1" 1 0 "$2"
  sin_preguntar "$1"
}
sin_configuracion "sin token de Notion" "falta el token de Notion" DEVKIT_NOTION_TOKEN_FILE=
sin_configuracion "token de Notion inexistente" "falta el token de Notion" \
  DEVKIT_NOTION_TOKEN_FILE="$tmp/no-existe"
sin_configuracion "sin GH_TOKEN" "falta GH_TOKEN" GH_TOKEN=
sin_configuracion "sin login de la cuenta máquina" "falta el login" DEVKIT_WATCH_BOT=

nuevo; pasada START_ERROR=$'ERROR: ZONE_RESOURCE_POOL_EXHAUSTED\nprueba luego'
espera "start falla" 1 1 "start falló: ERROR: ZONE_RESOURCE_POOL_EXHAUSTED prueba luego"
pasada; espera "tras un start fallido, la pasada siguiente reintenta" 0 2 "devkit encendida"
exit "$fallos"
