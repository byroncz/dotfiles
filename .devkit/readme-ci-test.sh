#!/usr/bin/env bash
# El job `gen-readme` del CI pone en rojo un PR que cambia una fuente del README
# sin regenerarlo (DEVKIT-523). Toma del workflow el comando del job y lo corre
# sobre una copia de las fuentes reales del repo: así no depende de que el
# README commiteado esté al día (eso ya lo dice el job).
set -u
raiz=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fail=0

check() {  # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado "%s", obtenido "%s"\n' "$1" "$2" "$3"
    fail=1
  fi
}

# El `run:` del job `gen-readme`, y de ningún otro.
comando=$(awk '
  /^  [^ #]/ { en_job = ($0 == "  gen-readme:") }
  en_job && sub(/^ +run: /, "")
' "$raiz/.github/workflows/autopruebas.yml")
check "el job gen-readme corre --check" "bash devkit/scripts/gen-readme.sh --check" "$comando"

cp -R "$raiz/devkit" "$tmp/devkit" || exit 1
cd "$tmp" || exit 1
bash devkit/scripts/gen-readme.sh || exit 1

ci() {  # ci: código de salida del comando del workflow sobre la copia
  bash -c "$comando" >/dev/null 2>&1
  echo $?
}
check "con el README regenerado, en verde" 0 "$(ci)"

printf 'fila-nueva | fila-nueva | Fila de prueba.\n' >>devkit/scripts/comandos.txt
check "fila nueva en comandos.txt sin regenerar, en rojo" 1 "$(ci)"

bash devkit/scripts/gen-readme.sh || exit 1
check "fila nueva con el README regenerado, en verde" 0 "$(ci)"

exit $fail
