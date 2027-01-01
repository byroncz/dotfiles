#!/usr/bin/env bash
# Autoprueba del camino por defecto del instalador (DEVKIT-611): corre el
# `new-project.sh` del repo sin `--version` ni `--ref`, contra GitHub, y
# comprueba que entrega la última etiqueta publicada. Usa red. No necesita
# Docker: un doble atiende la comprobación de que existe.
#
# Pasa si el instalador sale con 0, y el `.env` del proyecto de prueba y el
# `VERSION` del template instalado dicen la última etiqueta sin la `v`.
# Esa versión sale en una línea `nota `, que `autopruebas.sh` deja en el log de CI.
#
# Reintenta mientras la versión que leyó el instalador no sea la última
# etiqueta: `raw.githubusercontent.com` guarda `VERSION` cinco minutos, y entre
# el merge de una versión y la publicación de su etiqueta hay una ventana.
# `INSTALADOR_ESPERA` es el total de esa espera en segundos (420) e
# `INSTALADOR_PAUSA` la pausa entre intentos (30).
set -u
instalador=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/new-project.sh || exit 1
repo=byroncz/dotfiles # el que usa el instalador por defecto
espera=${INSTALADOR_ESPERA:-420}
pausa=${INSTALADOR_PAUSA:-30}
unset DEVKIT_TEMPLATE_REPO
export GIT_TERMINAL_PROMPT=0
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0

# Solo `docker compose version`: si el instalador pidiera otra cosa, fallaría.
mkdir "$tmp/bin" "$tmp/home"
cat >"$tmp/bin/docker" <<'DOBLE'
#!/bin/sh
[ "$*" = "compose version" ] && exit 0
echo "doble de docker: no atiende: $*" >&2
exit 1
DOBLE
chmod +x "$tmp/bin/docker"

check() { # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado "%s", obtenido "%s"\n' "$1" "$2" "$3"
    fail=1
  fi
}
ultima_etiqueta() { # la mayor `vX.Y.Z` publicada, sin la `v`
  git ls-remote --tags "https://github.com/$repo" |
    sed -nE 's|^.*[[:space:]]refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$|\1|p' |
    sort -V | tail -n 1
}
instalar() { # deja el código en $rc, la salida en $tmp/out y la versión en $leida
  rm -rf "$tmp/devkit"
  # HOME también es temporal: si algo ignorara DEVKIT_HOME, no llega a ~/.devkit.
  HOME="$tmp/home" DEVKIT_HOME="$tmp/devkit" PATH="$tmp/bin:$PATH" \
    sh "$instalador" prueba >"$tmp/out" 2>&1
  rc=$?
  leida=$(sed -n 's/^devkit: descargando template (\(.*\))$/\1/p' "$tmp/out")
}

limite=$((SECONDS + espera))
while :; do
  ultima=$(ultima_etiqueta)
  instalar
  [ -n "$ultima" ] && [ "$leida" = "$ultima" ] && break
  [ "$SECONDS" -lt "$limite" ] || break
  printf 'nota el instalador leyó "%s" y la última etiqueta es "%s"; reintento en %s s\n' \
    "$leida" "$ultima" "$pausa"
  sleep "$pausa"
done

check "hay una etiqueta publicada" si "$([ -n "$ultima" ] && echo si || echo no)"
check "el instalador leyó la última etiqueta" "$ultima" "$leida"
check "el instalador sale con 0" 0 "$rc"
env_version=$(sed -n 's/^DEVKIT_VERSION=//p' "$tmp/devkit/prueba/.env" 2>/dev/null)
template_version=$(cat "$tmp/devkit/prueba/template/VERSION" 2>/dev/null)
check ".env dice DEVKIT_VERSION=$ultima" "$ultima" "$env_version"
check "el VERSION del template instalado dice $ultima" "$ultima" "$template_version"
check "no escribe en ~/.devkit" no "$([ -e "$tmp/home/.devkit" ] && echo si || echo no)"

printf 'nota última etiqueta v%s; instalado: DEVKIT_VERSION=%s, VERSION del template %s\n' \
  "$ultima" "$env_version" "$template_version"
[ "$fail" -eq 0 ] || sed 's/^/instalador: /' "$tmp/out"
exit "$fail"
