#!/usr/bin/env bash
# Una pasada del vigilante dentro de GCP (DEVKIT-561): lo que ejecuta el job de
# Cloud Run. Clona el repositorio, lee los dos tokens de Secret Manager y corre
# el `infra/gcp/vigilante.sh` de ese clon, no una copia guardada en la imagen:
# un cambio mergeado llega a la pasada siguiente sin reconstruir nada.
#
# Entorno:
#   DEVKIT_PASADA_REPO            URL https:// del repositorio
#   DEVKIT_PASADA_RAMA            rama que se clona
#   DEVKIT_PASADA_SECRETO_NOTION  nombre del secreto con el token de Notion
#   DEVKIT_PASADA_SECRETO_GITHUB  nombre del secreto con el token de GitHub
#   DEVKIT_WATCH_BOT              login de la cuenta máquina
#   DEVKIT_GCP_PROJECT, DEVKIT_GCP_ZONE, DEVKIT_GCP_INSTANCE
#                     opcionales: pasan al vigilante (ver su cabecera). El
#                     proyecto es también el de los secretos; sin él, gcloud
#                     usa el del job.
#
# Usa git, gh y gcloud, más lo que pida el vigilante. gcloud toma la identidad
# del job del servidor de metadatos: no hay `gcloud auth` ni llaves.
#
# Sale con el código del vigilante. Si no llega a llamarlo, sale con 1 y una
# línea `devkit-vigilante: no enciendo: <motivo>`.
# Uso: bash infra/gcp/vigilante/pasada.sh
set -u
umask 077
unset GH_TOKEN # solo vale el del secreto

fallar() {
  echo "devkit-vigilante: no enciendo: $(printf '%s' "$*" | tr '\n\t' '  ')"
  exit 1
}

for variable in DEVKIT_PASADA_REPO DEVKIT_PASADA_RAMA DEVKIT_PASADA_SECRETO_NOTION \
  DEVKIT_PASADA_SECRETO_GITHUB DEVKIT_WATCH_BOT; do
  [ -n "${!variable:-}" ] || fallar "falta la variable $variable"
done

tmp="$(mktemp -d)" || fallar "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

# leer_secreto <nombre>: deja el valor en `valor`. No se llama en una
# subshell, para que `fallar` corte el script.
leer_secreto() {
  valor="$(gcloud secrets versions access latest --secret="$1" \
    ${DEVKIT_GCP_PROJECT:+--project="$DEVKIT_GCP_PROJECT"} 2>"$tmp/error")" ||
    fallar "no pude leer el secreto $1: $(cat "$tmp/error")"
  [ -n "$valor" ] || fallar "el secreto $1 está vacío"
}

# `printf` es de bash: el valor no pasa por los argumentos de un proceso.
leer_secreto "$DEVKIT_PASADA_SECRETO_NOTION"
printf '%s' "$valor" >"$tmp/notion_token" || fallar "no pude guardar el token de Notion"
leer_secreto "$DEVKIT_PASADA_SECRETO_GITHUB"
token_github="$valor"

# El clon se autentica con el mismo token, sin ponerlo en la URL: `gh` queda de
# ayudante de credenciales, en una configuración que se borra al salir.
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GH_CONFIG_DIR="$tmp/gh" GIT_TERMINAL_PROMPT=0
GH_TOKEN="$token_github" gh auth setup-git >"$tmp/error" 2>&1 ||
  fallar "gh auth setup-git falló: $(cat "$tmp/error")"
GH_TOKEN="$token_github" git clone --depth 1 --branch "$DEVKIT_PASADA_RAMA" -- \
  "$DEVKIT_PASADA_REPO" "$tmp/clon" >"$tmp/error" 2>&1 ||
  fallar "no pude clonar $DEVKIT_PASADA_REPO ($DEVKIT_PASADA_RAMA): $(cat "$tmp/error")"
vigilante="$tmp/clon/infra/gcp/vigilante.sh"
[ -f "$vigilante" ] || fallar "el clon no trae infra/gcp/vigilante.sh"
mkdir "$tmp/run" || fallar "no pude crear el directorio de la pasada"

# Sin `exec`: al volver, el trap borra el token y el clon.
GH_TOKEN="$token_github" DEVKIT_NOTION_TOKEN_FILE="$tmp/notion_token" \
  DEVKIT_WS="$tmp/clon" DEVKIT_RUN_DIR="$tmp/run" bash "$vigilante"
exit $?
