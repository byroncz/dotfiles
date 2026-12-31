#!/usr/bin/env bash
# Prueba de «Comprobar que funciona» de README.md (DEVKIT-586), sin GCP ni red:
#   - `pasadas` corre con un `gcloud` de mentira: resultado, duración y log de
#     una ejecución en curso, una buena y una fallida;
#   - `esperar` termina cuando la VM llega a RUNNING;
#   - el job y los secretos que nombra la sección son los de pasada.tf.
# `bash -n` de los bloques lo corre apagar-dos-caminos-test.sh.
# Uso: bash infra/gcp/comprobar-test.sh
set -u
export LC_ALL=C.UTF-8
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FAIL  $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/      /'
  fallos=1
}
# igual <nombre> <esperado> <obtenido>
igual() {
  if [ "$2" = "$3" ]; then ok "$1"; else falla "$1" "$3"; fi
}

awk '/^## / { s = ($0 == "## Comprobar que funciona") } s' "$aqui/README.md" >"$tmp/seccion.md"
# El primer bloque `sh` de la sección son los atajos.
awk '!b && /^```sh$/ { b = 1; next } b && /^```$/ { exit } b' \
  "$tmp/seccion.md" >"$tmp/atajos.sh"
[ -s "$tmp/atajos.sh" ] || falla "no encontré los atajos"

# Los dobles. El log sale del más nuevo al más viejo, como en Cloud Logging.
cat >"$tmp/dobles.sh" <<'EOF'
gcloud() {
  case "$1 $2 $3" in
    'run jobs executions')
      printf '%s\n' \
        'p-3,2026-01-01T10:20:00Z,2026-01-01T10:20:02Z,,' \
        'p-2,2026-01-01T10:10:00Z,2026-01-01T10:10:03Z,2026-01-01T10:10:24Z,1' \
        'p-1,2026-01-01T10:00:00Z,2026-01-01T10:00:02Z,2026-01-01T10:00:42Z,' ;;
    'logging read '*)
      case "$3" in
        *'"p-2"'*) printf '%s\n' 'devkit-vigilante: segunda' 'devkit-vigilante: primera' ;;
        *'"p-1"'*) echo 'devkit-vigilante: no enciendo: motivo' ;;
      esac ;;
    'compute instances describe') cat "$VM"; echo RUNNING >"$VM" ;;
    'compute operations list') echo 'arranque de mentira' ;;
  esac
}
sleep() { :; }
EOF

# correr <función>: con los atajos y los dobles cargados.
correr() {
  VM="$tmp/vm" bash -c '. "$1"; . "$2"; "$3"' _ "$tmp/dobles.sh" "$tmp/atajos.sh" "$1" 2>&1
}

igual "pasadas: en curso, buena y fallida, con su log en orden" \
  '2026-01-01T10:20:00Z  en curso  -  p-3
2026-01-01T10:10:00Z  bien  21 s  p-2
    devkit-vigilante: primera
    devkit-vigilante: segunda
2026-01-01T10:00:00Z  FALLIDA  40 s  p-1
    devkit-vigilante: no enciendo: motivo' \
  "$(correr pasadas)"

echo TERMINATED >"$tmp/vm"
salida="$(correr esperar)"
if grep -qx '[0-9]* s' <<<"$salida" && grep -qx 'arranque de mentira' <<<"$salida"; then
  ok "esperar: cronometra hasta RUNNING y lista los arranques"
else
  falla "esperar" "$salida"
fi

# Los nombres, contra los de pasada.tf.
job="$(awk '/^resource "google_cloud_run_v2_job" "pasada"/ { s = 1 }
  s && $1 == "name" { gsub(/"/, "", $3); print $3; exit }' "$aqui/pasada.tf")"
usados="$(grep -oE '(--job=|run jobs execute )[a-z-]+' "$tmp/seccion.md" |
  sed -E 's/.*[= ]//' | sort -u)"
igual "el job es el de pasada.tf" "$job" "$usados"
secretos="$(grep -oE '(--secret=|leer el secreto )[a-z-]+|^devkit-[a-z]+-token' "$tmp/seccion.md" |
  sed -E 's/.*[= ]//' | sort -u)"
malos=""
for s in $secretos; do
  grep -qF "\"$s\"" "$aqui/pasada.tf" || malos+="$s"$'\n'
done
if [ -n "$secretos" ] && [ -z "$malos" ]; then
  ok "los secretos son los de pasada.tf"
else
  falla "secretos que pasada.tf no declara" "$malos"
fi

exit "$fallos"
