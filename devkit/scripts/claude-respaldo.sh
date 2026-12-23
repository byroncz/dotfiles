#!/usr/bin/env bash
# Respaldo en GCS de las dos credenciales de Claude del volumen (DEVKIT-479):
# `.credentials.json` (la sesión) y `.claude.json` (configuración y estado).
# El resto de ~/.claude es historial y caché que se regenera solo.
#
#   claude-respaldo.sh subir               lo llama task-close.sh al cerrar
#   claude-respaldo.sh restaurar           lo llama entrypoint.sh: solo escribe
#                                          lo que falta en el volumen
#   claude-respaldo.sh restaurar --forzar  recuperación deliberada: sobrescribe,
#                                          previa confirmación
#   claude-respaldo.sh --test              autoprueba, sin red
#
# Sin gcloud ni llaves: el token sale del servidor de metadatos de la VM y es el
# de su cuenta de servicio, que solo alcanza el bucket (infra/gcp/). Fuera de
# esa VM no hay token: se avisa y sale con 1, sin romper nada a quien lo llama.
# Lo mismo sin DEVKIT_PROJECT, que nombra la carpeta del bucket: suponer una
# pisaría el respaldo de otro proyecto de la VM.
# El nombre del bucket se deriva del proyecto de GCP, igual que en
# proxy/entrypoint.sh e infra/gcp/main.tf.
set -u

DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
PROYECTO="${DEVKIT_PROJECT:-}"
METADATA="${DEVKIT_METADATA_URL:-http://metadata.google.internal/computeMetadata/v1}"
ARCHIVOS=(.credentials.json .claude.json)

say() { printf 'respaldo-claude: %s\n' "$*"; }
err() { printf 'respaldo-claude: %s\n' "$*" >&2; }

meta() {  # meta <ruta>
  # curl ignora HTTP_PROXY en mayúsculas para URLs http: se pasa a mano. Los
  # reintentos cubren un proxy que todavía está arrancando.
  curl -fsS --connect-timeout 5 --max-time 10 --retry 5 --retry-delay 2 \
    --retry-connrefused ${HTTP_PROXY:+--proxy "$HTTP_PROXY"} \
    -H 'Metadata-Flavor: Google' "$METADATA/$1" 2>/dev/null
}

con_proyecto() {
  [ -n "$PROYECTO" ] || { err "falta DEVKIT_PROJECT: no se sube ni se baja nada"; return 1; }
}

# Deja TOKEN y BASE (URL de la carpeta de este proyecto en el bucket).
TOKEN=""
BASE=""
conectar() {
  local gcp
  gcp=$(meta project/project-id) && [ -n "$gcp" ] || return 1
  TOKEN=$(meta instance/service-accounts/default/token | jq -r '.access_token // empty' 2>/dev/null)
  [ -n "$TOKEN" ] || return 1
  BASE="${DEVKIT_GCS_URL:-https://$gcp-devkit-respaldo.storage.googleapis.com}/claude/$PROYECTO"
}

# El token va por stdin (`-H @-`), nunca en la línea de comandos, que se lee
# con `ps`.
gcs() {  # gcs <args de curl...>
  curl -sS --connect-timeout 5 --max-time 20 --retry 2 --retry-delay 2 \
    --retry-connrefused -H @- "$@" <<<"Authorization: Bearer $TOKEN"
}

valido() { jq -e 'type == "object"' "$1" >/dev/null 2>&1; }

subir() {
  local f tmp fallo=0 hay=()
  for f in "${ARCHIVOS[@]}"; do
    [ -f "$DIR/$f" ] && hay+=("$f")
  done
  [ "${#hay[@]}" -gt 0 ] || { say "no hay credenciales en $DIR; nada que subir"; return 0; }
  conectar || { err "no se subió: sin cuenta de servicio o sin salida hacia GCP"; return 1; }
  tmp=$(mktemp -d) || return 1
  for f in "${hay[@]}"; do
    # Se sube una copia: lo que se valida es lo mismo que se envía. Un archivo
    # a medio escribir no debe pisar un respaldo bueno.
    if ! cp "$DIR/$f" "$tmp/$f" || ! valido "$tmp/$f"; then
      err "$f no es JSON válido; no se sube"; fallo=1
    elif gcs -f -o /dev/null -T "$tmp/$f" "$BASE/$f"; then
      say "$f subido"
    else
      err "no se pudo subir $f"; fallo=1
    fi
  done
  rm -rf "$tmp"
  return "$fallo"
}

# Descarga a un temporal junto al destino (mismo disco: el `mv` es atómico).
# 0 = listo en <tmp>; 2 = no hay respaldo; 1 = falló.
bajar() {  # bajar <archivo> <tmp>
  local codigo
  codigo=$(gcs -o "$2" -w '%{http_code}' "$BASE/$1") || codigo=000
  case "$codigo" in
    200) valido "$2" && return 0; err "el respaldo de $1 no es JSON válido"; return 1 ;;
    404) say "no hay respaldo de $1 todavía"; return 2 ;;
    *) err "no se pudo bajar $1 (HTTP $codigo)"; return 1 ;;
  esac
}

restaurar() {
  local f tmp rc fallo=0 faltan=()
  for f in "${ARCHIVOS[@]}"; do
    if [ -e "$DIR/$f" ]; then
      say "$f ya existe en el volumen; no se toca"
    else
      faltan+=("$f")
    fi
  done
  [ "${#faltan[@]}" -gt 0 ] || return 0
  conectar || { err "no se restauró ${faltan[*]}: sin cuenta de servicio o sin salida hacia GCP"; return 1; }
  mkdir -p "$DIR"
  for f in "${faltan[@]}"; do
    tmp=$(mktemp "$DIR/.respaldo.XXXXXX") || return 1  # mktemp crea en 600
    bajar "$f" "$tmp"; rc=$?
    if [ "$rc" -eq 0 ]; then
      mv "$tmp" "$DIR/$f" && say "$f restaurado"
    else
      rm -f "$tmp"
      [ "$rc" -eq 2 ] || fallo=1
    fi
  done
  return "$fallo"
}

forzar() {
  local f tmp rc resp="" previo bajados=()
  printf 'Se sobrescriben %s en %s con el último respaldo de "%s".\n' "${ARCHIVOS[*]}" "$DIR" "$PROYECTO"
  printf 'Cierra antes las sesiones de Claude abiertas: al salir pueden reescribir .claude.json.\n'
  printf 'Escribe "si" para seguir: '
  read -r resp || true
  [ "$resp" = si ] || { say "cancelado; no se tocó nada"; return 1; }
  conectar || { err "sin cuenta de servicio o sin salida hacia GCP; no se tocó nada"; return 1; }
  mkdir -p "$DIR"
  tmp=$(mktemp -d "$DIR/.respaldo.XXXXXX") || return 1
  # Primero se baja todo: un fallo a mitad no deja un archivo nuevo y otro viejo.
  for f in "${ARCHIVOS[@]}"; do
    bajar "$f" "$tmp/$f"; rc=$?
    case "$rc" in
      0) bajados+=("$f") ;;
      2) ;;
      *) rm -rf "$tmp"; err "no se tocó nada"; return 1 ;;
    esac
  done
  for f in "${bajados[@]}"; do
    previo=""
    if [ -f "$DIR/$f" ] && cp -p "$DIR/$f" "$DIR/$f.antes-de-restaurar"; then
      previo=" (el anterior quedó en $f.antes-de-restaurar)"
    fi
    chmod 600 "$tmp/$f"
    mv "$tmp/$f" "$DIR/$f" && say "$f restaurado$previo"
  done
  rm -rf "$tmp"
  [ "${#bajados[@]}" -gt 0 ]
}

# --- Autoprueba --------------------------------------------------------------
autoprueba() {
  local tmp fallo=0 yo="${BASH_SOURCE[0]}"
  tmp=$(mktemp -d)
  mkdir -p "$tmp/bin" "$tmp/bucket" "$tmp/vol"
  # curl de mentira: metadata y bucket en disco. CAIDO=1 simula que no hay red;
  # GCS_CAIDO=1, que hay token pero el bucket no responde.
  cat >"$tmp/bin/curl" <<'FIN'
#!/usr/bin/env bash
url="${!#}" out="" sube="" w=""
args=("$@")
for ((i = 0; i < $#; i++)); do
  case "${args[i]}" in
    -o) out="${args[i+1]}" ;;
    -T) sube="${args[i+1]}" ;;
    -w) w=1 ;;
  esac
done
printf '%s\n' "$url" >>"$FAKE/llamadas"
[ -z "${CAIDO:-}" ] || exit 7
case "$url" in
  */project/project-id) printf 'proy'; exit 0 ;;
  */token) printf '{"access_token":"tok-secreto"}'; exit 0 ;;
esac
cat >"$FAKE/cabeceras"
printf '%s\n' "$*" >>"$FAKE/argv"
[ -z "${GCS_CAIDO:-}" ] || { [ -z "$w" ] || printf 000; exit 28; }
obj="$FAKE/bucket/${url##*/claude/}"
if [ -n "$sube" ]; then
  mkdir -p "$(dirname "$obj")"; cp "$sube" "$obj"
elif [ -f "$obj" ]; then
  cp "$obj" "$out"; printf 200
else
  printf 404
fi
FIN
  chmod +x "$tmp/bin/curl"

  correr() {  # correr <args...>: salida en $tmp/salida, devuelve el rc
    env FAKE="$tmp" PATH="$tmp/bin:$PATH" CLAUDE_CONFIG_DIR="$tmp/vol" DEVKIT_PROJECT=p \
      bash "$yo" "$@" >"$tmp/salida" 2>&1
  }
  check() {  # check <nombre> <esperado> <obtenido>
    if [ "$2" = "$3" ]; then
      printf 'ok   %s\n' "$1"
    else
      printf 'FAIL %s: esperado "%s", obtenido "%s"\n' "$1" "$2" "$3"; fallo=1
    fi
  }
  vol() { cat "$tmp/vol/$1" 2>/dev/null; }
  cubo() { cat "$tmp/bucket/p/$1" 2>/dev/null; }

  echo '{"v":"cred"}' >"$tmp/vol/.credentials.json"
  echo '{"v":"conf"}' >"$tmp/vol/.claude.json"
  correr subir; check "subir: sale con 0" 0 $?
  check "subir: los dos quedan en el bucket" '{"v":"cred"} {"v":"conf"}' \
    "$(cubo .credentials.json) $(cubo .claude.json)"
  check "subir: usa el bucket del proyecto de GCP" 1 \
    "$(grep -cxF 'https://proy-devkit-respaldo.storage.googleapis.com/claude/p/.claude.json' "$tmp/llamadas")"
  check "subir: el token no va en la línea de comandos" 0 "$(grep -c tok-secreto "$tmp/argv")"
  echo '{"v":"cred2"}' >"$tmp/vol/.credentials.json"
  correr subir
  check "subir: sobrescribe el mismo objeto" '{"v":"cred2"}' "$(cubo .credentials.json)"
  echo '{"a medias' >"$tmp/vol/.claude.json"
  correr subir; check "subir: JSON roto sale con 1" 1 $?
  check "subir: JSON roto no pisa el respaldo" '{"v":"conf"}' "$(cubo .claude.json)"
  GCS_CAIDO=1 correr subir; check "subir: GCS caído sale con 1" 1 $?

  echo '{"v":"vivo"}' >"$tmp/vol/.credentials.json"
  echo '{"v":"vivo"}' >"$tmp/vol/.claude.json"
  : >"$tmp/llamadas"
  correr restaurar; check "restaurar con archivos: sale con 0" 0 $?
  check "restaurar con archivos: no los toca" '{"v":"vivo"} {"v":"vivo"}' \
    "$(vol .credentials.json) $(vol .claude.json)"
  check "restaurar con archivos: lo dice en el log" 2 "$(grep -c 'no se toca' "$tmp/salida")"
  check "restaurar con archivos: ni consulta la red" 0 "$(wc -l <"$tmp/llamadas" | tr -d ' ')"

  rm -f "$tmp/vol/.credentials.json" "$tmp/vol/.claude.json"
  correr restaurar; check "restaurar en vacío: sale con 0" 0 $?
  check "restaurar en vacío: trae los dos" '{"v":"cred2"} {"v":"conf"}' \
    "$(vol .credentials.json) $(vol .claude.json)"
  check "restaurar en vacío: permisos 600" "600 600" \
    "$(stat -c %a "$tmp/vol/.credentials.json" "$tmp/vol/.claude.json" | tr '\n' ' ' | sed 's/ $//')"

  rm -f "$tmp/vol/.credentials.json"
  echo '{"v":"vivo"}' >"$tmp/vol/.claude.json"
  correr restaurar
  check "restaurar con uno: trae solo el que falta" '{"v":"cred2"} {"v":"vivo"}' \
    "$(vol .credentials.json) $(vol .claude.json)"

  rm -f "$tmp/vol/.credentials.json" "$tmp/vol/.claude.json"
  CAIDO=1 correr restaurar; check "sin metadata: sale con 1" 1 $?
  check "sin metadata: avisa" 1 "$(grep -c 'sin cuenta de servicio' "$tmp/salida")"
  GCS_CAIDO=1 correr restaurar; check "GCS caído: sale con 1" 1 $?
  check "GCS caído: no deja archivos ni temporales" "" "$(ls -A "$tmp/vol")"
  # Como lo llama entrypoint.sh: con `set -e`, el arranque sigue.
  check "GCS caído: el arranque sigue" listo \
    "$(env FAKE="$tmp" PATH="$tmp/bin:$PATH" CLAUDE_CONFIG_DIR="$tmp/vol" GCS_CAIDO=1 \
        bash -c 'set -euo pipefail; bash "$1" restaurar >/dev/null 2>&1 || true; echo listo' _ "$yo")"
  mv "$tmp/bucket/p" "$tmp/bucket/guardado"
  correr restaurar; check "sin respaldo todavía: sale con 0" 0 $?
  mv "$tmp/bucket/guardado" "$tmp/bucket/p"

  sin_proyecto() {  # sin_proyecto <args...>: como correr, sin DEVKIT_PROJECT
    env -u DEVKIT_PROJECT FAKE="$tmp" PATH="$tmp/bin:$PATH" CLAUDE_CONFIG_DIR="$tmp/vol" \
      bash "$yo" "$@" >"$tmp/salida" 2>&1
  }
  : >"$tmp/llamadas"
  echo '{"v":"ajeno"}' >"$tmp/vol/.credentials.json"
  sin_proyecto subir; check "sin DEVKIT_PROJECT: subir sale con 1" 1 $?
  check "sin DEVKIT_PROJECT: avisa" 1 "$(grep -c 'falta DEVKIT_PROJECT' "$tmp/salida")"
  sin_proyecto restaurar; check "sin DEVKIT_PROJECT: restaurar sale con 1" 1 $?
  echo si | sin_proyecto restaurar --forzar; check "sin DEVKIT_PROJECT: forzar sale con 1" 1 $?
  check "sin DEVKIT_PROJECT: ni consulta la red" 0 "$(wc -l <"$tmp/llamadas" | tr -d ' ')"

  echo '{"v":"vivo"}' >"$tmp/vol/.credentials.json"
  echo no | correr restaurar --forzar; check "forzar sin confirmar: sale con 1" 1 $?
  check "forzar sin confirmar: no toca nada" '{"v":"vivo"}' "$(vol .credentials.json)"
  echo si | GCS_CAIDO=1 correr restaurar --forzar; check "forzar con GCS caído: sale con 1" 1 $?
  check "forzar con GCS caído: no toca nada" '{"v":"vivo"}' "$(vol .credentials.json)"
  echo si | correr restaurar --forzar; check "forzar confirmado: sale con 0" 0 $?
  check "forzar confirmado: sobrescribe y guarda el anterior" '{"v":"cred2"} {"v":"vivo"}' \
    "$(vol .credentials.json) $(vol .credentials.json.antes-de-restaurar)"
  rm -f "$tmp/vol/.credentials.json" "$tmp/vol/.claude.json"
  echo si | correr restaurar --forzar
  check "forzar sin archivo previo: no anuncia una copia" 0 "$(grep -c 'el anterior quedó' "$tmp/salida")"

  rm -rf "$tmp"
  return "$fallo"
}

case "${1:-} ${2:-}" in
  "subir ") con_proyecto && subir ;;
  "restaurar ") con_proyecto && restaurar ;;
  "restaurar --forzar") con_proyecto && forzar ;;
  "--test ") autoprueba ;;
  *) echo "uso: claude-respaldo.sh subir | restaurar [--forzar] | --test" >&2; exit 64 ;;
esac
