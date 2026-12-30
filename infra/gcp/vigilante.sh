#!/usr/bin/env bash
# El vigilante de la VM de devkit (DEVKIT-534). Corre fuera de la VM, en un
# runner de GitHub o en un job de Cloud Run (`vigilante/pasada.sh`): sin
# /run/devkit, sin Docker y sin procesos del devkit. Cada corrida es una pasada:
# con la VM en TERMINATED y trabajo pendiente en el bucle, la enciende. No
# guarda nada entre pasadas: con la VM ya encendida no hace nada.
# De gcloud usa solo `instances describe` e `instances start`: no puede crear
# una VM.
#
# Entorno:
#   DEVKIT_GCP_PROJECT, DEVKIT_GCP_ZONE, DEVKIT_GCP_INSTANCE
#                     la VM (por defecto, los de variables.tf)
#   DEVKIT_NOTION_TOKEN_FILE, GH_TOKEN, DEVKIT_WATCH_BOT
#                     obligatorios si la VM está apagada
#   DEVKIT_WS         clon del proyecto (por defecto, el de este script)
#   DEVKIT_RUN_DIR    por defecto, un directorio temporal
#
# Sale con 0 si la encendió o si no había que encenderla, y con 1 si no pudo
# saberlo o `start` falló. Uso: bash infra/gcp/vigilante.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
raiz="$(cd "$aqui/../.." && pwd)"

proyecto="${DEVKIT_GCP_PROJECT:-devkit-dcz}"
zona="${DEVKIT_GCP_ZONE:-northamerica-south1-a}"
instancia="${DEVKIT_GCP_INSTANCE:-devkit}"
# El `watch.sh` del mismo clon; la variable es para la prueba.
watch="${DEVKIT_WATCH_BIN:-$raiz/devkit/scripts/watch.sh}"

decir() { echo "devkit-vigilante: $*"; }
fallar() {
  decir "no enciendo: $*"
  exit 1
}
en_una_linea() { printf '%s' "$1" | tr '\n\t' '  '; }

tmp="$(mktemp -d)" || fallar "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

# El estado va primero: es una sola llamada y, con la VM encendida, evita
# consultar Notion y GitHub.
estado="$(gcloud compute instances describe "$instancia" \
  --project="$proyecto" --zone="$zona" --format='value(status)' 2>"$tmp/error")" ||
  fallar "no pude leer el estado de $instancia: $(en_una_linea "$(cat "$tmp/error")")"
[ -n "$estado" ] || fallar "gcloud no dio el estado de $instancia"
# Solo TERMINATED admite `start`. En STOPPING fallaría: la pasada siguiente la
# encuentra TERMINATED.
if [ "$estado" != TERMINATED ]; then
  decir "no enciendo: $instancia está en $estado"
  exit 0
fi

[ -s "${DEVKIT_NOTION_TOKEN_FILE:-}" ] ||
  fallar "falta el token de Notion (DEVKIT_NOTION_TOKEN_FILE)"
[ -n "${GH_TOKEN:-}" ] || fallar "falta GH_TOKEN"
[ -n "${DEVKIT_WATCH_BOT:-}" ] ||
  fallar "falta el login de la cuenta máquina (DEVKIT_WATCH_BOT)"

pendiente="$(DEVKIT_WS="${DEVKIT_WS:-$raiz}" DEVKIT_RUN_DIR="${DEVKIT_RUN_DIR:-$tmp}" \
  bash "$watch" --pendiente 2>"$tmp/error")" ||
  fallar "watch.sh --pendiente falló: $(en_una_linea "$(cat "$tmp/error")")"
primera="${pendiente%%$'\n'*}"
case "$primera" in
  nada)
    decir "no enciendo: no hay trabajo pendiente"
    exit 0
    ;;
  vuelo$'\t'* | cola$'\t'* | pr$'\t'*) ;;
  *) fallar "watch.sh --pendiente dio una respuesta que no entiendo: $(en_una_linea "$pendiente")" ;;
esac

decir "enciendo $instancia, hay trabajo: $(en_una_linea "$primera")"
# `start` espera la operación: falla si, por ejemplo, la zona no tiene capacidad.
salida="$(gcloud compute instances start "$instancia" \
  --project="$proyecto" --zone="$zona" 2>&1)" ||
  fallar "start falló: $(en_una_linea "$salida")"
decir "$instancia encendida"
