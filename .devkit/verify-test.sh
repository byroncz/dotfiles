#!/usr/bin/env bash
# Autoprueba de `.devkit/verify.sh` (DEVKIT-504). Corre una copia sobre un repo
# temporal cuyo `.devkit/autopruebas.sh` es de mentira: solo deja una marca y
# sale con 7. Nunca llama al real, que a su vez corre esta prueba.
set -u
raiz=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
repo="$tmp/repo"
marca="$tmp/marca"
fail=0

g() { git -C "$repo" -c user.name=test -c user.email=test@example.com "$@"; }
publicar() { # publicar: comitea todo y lo deja en origin/main
  g add -A
  g commit -q --no-gpg-sign -m caso
  g push -q origin HEAD:main
}
check() { # check <nombre> <código esperado> <autopruebas esperadas: si|no>
  local rc corrio=no
  rm -f "$marca"
  # `DEVKIT_WS` ajeno: verify.sh tiene que mirar el repo desde el que corre.
  (cd "$repo" && DEVKIT_WS="$tmp/otro" bash .devkit/verify.sh) >"$tmp/salida" 2>&1
  rc=$?
  [ ! -f "$marca" ] || corrio=si
  if [ "$rc $corrio" = "$2 $3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado salida %s y autopruebas=%s, obtenido salida %s y autopruebas=%s\n' \
      "$1" "$2" "$3" "$rc" "$corrio"
    cat "$tmp/salida"
    fail=1
  fi
}

git init -q --bare "$tmp/origen.git" || exit 1
git init -q "$repo" || exit 1
g remote add origin "$tmp/origen.git"
mkdir -p "$repo/.devkit" "$repo/devkit/scripts"
cp "$raiz/.devkit/verify.sh" "$repo/.devkit/"
cp "$raiz/devkit/scripts/ci-pr.sh" "$repo/devkit/scripts/"
printf 'touch %q\nexit 7\n' "$marca" >"$repo/.devkit/autopruebas.sh"
publicar

check "sin CI de pull request corre las autopruebas y sale con su código" 7 si
printf 'if then\n' >"$repo/roto.sh"
check "sin CI, un error de sintaxis sale con 1 sin autopruebas" 1 no
rm "$repo/roto.sh"

mkdir -p "$repo/.github/workflows"
printf 'on: pull_request\njobs: {}\n' >"$repo/.github/workflows/ci.yml"
publicar

check "con CI de pull request no corre las autopruebas" 0 no
printf 'if then\n' >"$repo/roto.sh"
check "con CI, un error de sintaxis sale con 1" 1 no

exit "$fail"
