#!/usr/bin/env bash
# Prueba de pasada.sh sin red ni GCP: `git`, `gh` y `gcloud` son dobles que
# anotan sus llamadas, y el `git clone` doble deja en el clon un vigilante
# doble que anota lo que recibe. Uso: bash infra/gcp/vigilante/pasada-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tmpdir"

cat >"$tmp/bin/gcloud" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$REGISTRO/gcloud"
[ "$1 $2 $3 $4" = "secrets versions access latest" ] || exit 64
nombre="${5#--secret=}"
if [ "$nombre" = "${SECRETO_SIN_VERSION:-}" ]; then
  printf 'ERROR: NOT_FOUND\nsin versiones\n' >&2
  exit 1
fi
[ "$nombre" != "${SECRETO_VACIO:-}" ] || exit 0
echo "WARNING: aviso de gcloud" >&2
echo "valor-de-$nombre"
FIN
cat >"$tmp/bin/gh" <<'FIN'
#!/usr/bin/env bash
echo "$* token=${GH_TOKEN:-} gitconfig=${GIT_CONFIG_GLOBAL:-}" >>"$REGISTRO/gh-entorno"
echo "$*" >>"$REGISTRO/gh"
[ -z "${GH_ERROR:-}" ] || { printf '%s\n' "$GH_ERROR" >&2; exit 1; }
FIN
cat >"$tmp/bin/git" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$REGISTRO/git"
echo "token=${GH_TOKEN:-}" >>"$REGISTRO/git-entorno"
[ "$1" = clone ] || exit 64
if [ -n "${CLONE_ERROR:-}" ]; then
  printf '%s\n' "$CLONE_ERROR" >&2
  exit 128
fi
echo "Cloning into..." >&2
destino="${!#}"
mkdir -p "$destino/infra/gcp"
[ -n "${SIN_VIGILANTE:-}" ] || cp "$VIGILANTE_REMOTO" "$destino/infra/gcp/vigilante.sh"
FIN
chmod +x "$tmp/bin/gcloud" "$tmp/bin/gh" "$tmp/bin/git"

# El vigilante "de la rama": cada caso puede cambiarlo antes de la pasada.
remoto() { # remoto <marca>
  cat >"$tmp/remoto.sh" <<FIN
echo "vigilante $1"
{
  echo "marca=$1"
  echo "ruta=\$0"
  echo "gh=\$GH_TOKEN"
  echo "notion=\$(cat "\$DEVKIT_NOTION_TOKEN_FILE")"
  echo "permisos=\$(stat -c %a "\$DEVKIT_NOTION_TOKEN_FILE" 2>/dev/null || stat -f %Lp "\$DEVKIT_NOTION_TOKEN_FILE")"
  echo "bot=\$DEVKIT_WATCH_BOT"
  echo "ws=\$DEVKIT_WS"
  echo "run=\$(test -d "\$DEVKIT_RUN_DIR" && echo existe)"
  echo "vm=\${DEVKIT_GCP_PROJECT:-} \${DEVKIT_GCP_ZONE:-} \${DEVKIT_GCP_INSTANCE:-}"
} >"\$REGISTRO/vigilante"
exit \${VIGILANTE_RC:-0}
FIN
}

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FALLA $1"
  sed 's/^/      /' "$tmp/salida"
  fallos=1
}
comprobar() { # comprobar <nombre> <comando>...
  local nombre="$1"
  shift
  if "$@"; then ok "$nombre"; else falla "$nombre"; fi
}

pasada() { # pasada [VAR=valor]...
  rm -rf "$tmp/registro"
  mkdir "$tmp/registro"
  env -u DEVKIT_GCP_PROJECT -u DEVKIT_GCP_ZONE -u DEVKIT_GCP_INSTANCE \
    PATH="$tmp/bin:$PATH" TMPDIR="$tmp/tmpdir" REGISTRO="$tmp/registro" \
    VIGILANTE_REMOTO="$tmp/remoto.sh" \
    DEVKIT_PASADA_REPO=https://github.com/o/r.git DEVKIT_PASADA_RAMA=main \
    DEVKIT_PASADA_SECRETO_NOTION=s-notion DEVKIT_PASADA_SECRETO_GITHUB=s-github \
    DEVKIT_WATCH_BOT=bot "$@" \
    bash "$aqui/pasada.sh" >"$tmp/salida" 2>&1
  rc=$?
}
anoto() { grep -qxF -- "$2" "$tmp/registro/$1"; } # anoto <registro> <línea>
salio_con() { [ "$rc" = "$1" ]; }
sin_restos() { [ -z "$(ls -A "$tmp/tmpdir")" ]; }
# Los valores de los secretos: en el entorno de quien los usa, nunca en los
# argumentos de un proceso ni en la salida.
sin_token_a_la_vista() {
  ! cat "$tmp/salida" "$tmp/registro/gcloud" "$tmp/registro/gh" "$tmp/registro/git" 2>/dev/null |
    grep -qF 'valor-de-'
}
# no_enciende <nombre> <motivo>: rc 1, una sola línea y sin vigilante.
no_enciende() {
  if salio_con 1 && [ "$(wc -l <"$tmp/salida" | tr -d ' ')" = 1 ] &&
    grep -qF -- "devkit-vigilante: no enciendo: $2" "$tmp/salida" &&
    [ ! -e "$tmp/registro/vigilante" ] && sin_token_a_la_vista && sin_restos; then
    ok "$1"
  else
    falla "$1 (rc=$rc)"
  fi
}

remoto uno
pasada DEVKIT_GCP_PROJECT=p DEVKIT_GCP_ZONE=z DEVKIT_GCP_INSTANCE=i GH_TOKEN=heredado
comprobar "pasada completa: sale con 0" salio_con 0
comprobar "clona el repositorio y la rama del entorno" \
  grep -qE '^clone --depth 1 --branch main -- https://github.com/o/r.git /.+/clon$' "$tmp/registro/git"
comprobar "git recibe el token de GitHub por el entorno" anoto git-entorno "token=valor-de-s-github"
comprobar "gh queda de ayudante de credenciales, en una configuración temporal" \
  grep -qE "^auth setup-git token=valor-de-s-github gitconfig=$tmp/tmpdir/" "$tmp/registro/gh-entorno"
comprobar "corre el vigilante del clon" grep -qE "^ruta=$tmp/tmpdir/.+/clon/infra/gcp/vigilante.sh$" "$tmp/registro/vigilante"
comprobar "le entrega GH_TOKEN del secreto, no el heredado" anoto vigilante "gh=valor-de-s-github"
comprobar "le entrega el token de Notion en un archivo" anoto vigilante "notion=valor-de-s-notion"
comprobar "el archivo del token es solo del dueño" anoto vigilante "permisos=600"
comprobar "le entrega el login de la cuenta máquina" anoto vigilante "bot=bot"
comprobar "le entrega la VM" anoto vigilante "vm=p z i"
comprobar "el workspace es el clon" grep -qE '^ws=.+/clon$' "$tmp/registro/vigilante"
comprobar "el directorio de la pasada existe" anoto vigilante "run=existe"
comprobar "lee los secretos en el proyecto de la VM" \
  anoto gcloud "secrets versions access latest --secret=s-notion --project=p"
comprobar "ningún token en los argumentos ni en la salida" sin_token_a_la_vista
comprobar "al salir borra el directorio temporal" sin_restos

remoto dos
pasada
comprobar "un cambio en la rama llega a la pasada siguiente" anoto vigilante "marca=dos"
comprobar "sin proyecto en el entorno, gcloud usa el suyo" \
  anoto gcloud "secrets versions access latest --secret=s-github"

for codigo in 1 7; do
  pasada VIGILANTE_RC="$codigo"
  comprobar "sale con el código del vigilante ($codigo)" salio_con "$codigo"
  comprobar "con $codigo también borra el directorio temporal" sin_restos
done

for v in DEVKIT_PASADA_REPO DEVKIT_PASADA_RAMA DEVKIT_PASADA_SECRETO_NOTION \
  DEVKIT_PASADA_SECRETO_GITHUB DEVKIT_WATCH_BOT; do
  pasada "$v="
  no_enciende "sin $v" "falta la variable $v"
done

for s in s-notion s-github; do
  pasada SECRETO_SIN_VERSION="$s"
  no_enciende "$s sin versión" "no pude leer el secreto $s: ERROR: NOT_FOUND sin versiones"
  pasada SECRETO_VACIO="$s"
  no_enciende "$s vacío" "el secreto $s está vacío"
done

pasada GH_ERROR=$'gh: algo falló\ndetalle'
no_enciende "gh auth setup-git falla" "gh auth setup-git falló: gh: algo falló detalle"
pasada CLONE_ERROR=$'fatal: Authentication failed\ndetalle'
no_enciende "el clon falla" \
  "no pude clonar https://github.com/o/r.git (main): fatal: Authentication failed detalle"
pasada SIN_VIGILANTE=1
no_enciende "el clon no trae el vigilante" "el clon no trae infra/gcp/vigilante.sh"
exit "$fallos"
