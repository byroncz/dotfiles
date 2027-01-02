#!/usr/bin/env bash
# Autoprueba de `.devkit/autopruebas.sh --carga` (DEVKIT-641). Corre una copia
# sobre un repo temporal con una sola prueba de mentira que cuenta los procesos
# de carga vivos. Nunca corre el real sobre este repo: encontraría esta prueba
# y se llamarían sin fin.
set -u
raiz=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
copia=""
trap '[ -z "$copia" ] || kill "$copia" 2>/dev/null; rm -rf "$tmp"' EXIT
repo="$tmp/repo"
nucleos=$(nproc) || exit 1
fail=0

# cargas <pid>: cuántos procesos de carga de ese `autopruebas.sh` están vivos.
# La usan esta prueba y la de mentira.
cat >"$tmp/cargas.sh" <<'FIN'
cargas() {
  local f n=0
  for f in /proc/[0-9]*/cmdline; do
    case "$(tr '\0' ' ' 2>/dev/null <"$f")" in *" devkit-carga $1 ") n=$((n + 1)) ;; esac
  done
  echo "$n"
}
FIN
# shellcheck source=/dev/null
. "$tmp/cargas.sh"

git init -q "$repo" || exit 1
mkdir -p "$repo/.devkit"
cp "$raiz/.devkit/autopruebas.sh" "$repo/.devkit/"
# La prueba de mentira. Su padre es `timeout`, y el padre de este, la copia.
# Deja en `vistas` cuántos procesos de carga había mientras corría.
{
  printf 'tmp=%q\n' "$tmp"
  cat <<'FIN'
. "$tmp/cargas.sh"
modo=$(cat "$tmp/modo")
script=$(awk '$1 == "PPid:" { print $2 }' "/proc/$PPID/status")
if [ "$modo" = sin ]; then
  sleep 1 # da tiempo a que aparezca uno que no debería existir
else
  for _ in $(seq 200); do
    [ "$(cargas "$script")" -lt "$(nproc)" ] || break
    sleep 0.05
  done
fi
cargas "$script" >"$tmp/vistas"
case "$modo" in
  falla) exit 1 ;;
  colgada) touch "$tmp/lista"; sleep 60 ;;
esac
FIN
} >"$repo/mentira-test.sh"

# lanzar <modo> <límite> [opción]: arranca la copia en segundo plano y deja su
# pid en `copia`. El perl le devuelve SIGINT, que llega ignorado a todo lo que
# un shell no interactivo lanza así.
lanzar() {
  rm -f "$tmp/vistas" "$tmp/lista"
  printf '%s\n' "$1" >"$tmp/modo"
  DEVKIT_AUTOPRUEBA_TIMEOUT="$2" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
    bash "$repo/.devkit/autopruebas.sh" ${3:+"$3"} >"$tmp/salida" 2>&1 &
  copia=$!
}
# comprobar <nombre> <código esperado> <cargas esperadas: todas|ninguna>:
# espera a la copia y revisa su código, las cargas que vio la prueba y que no
# quede ninguna viva.
comprobar() {
  local rc vistas vivas ok=1
  wait "$copia"
  rc=$?
  vivas=$(cargas "$copia")
  copia=""
  vistas=$(cat "$tmp/vistas" 2>/dev/null || echo "nada")
  [ "$rc" = "$2" ] && [ "$vivas" = 0 ] || ok=0
  if [ "$3" = todas ]; then
    [ "$vistas" != nada ] && [ "$vistas" -ge "$nucleos" ] || ok=0
  else
    [ "$vistas" = 0 ] || ok=0
  fi
  if [ "$ok" = 1 ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: salida %s (esperada %s), cargas durante la prueba %s (esperadas %s de %s), vivas después %s\n' \
      "$1" "$rc" "$2" "$vistas" "$3" "$nucleos" "$vivas"
    cat "$tmp/salida"
    fail=1
  fi
}
# dice <nombre> <texto>: la salida de la última corrida lo contiene.
dice() {
  if grep -qF -- "$2" "$tmp/salida"; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: falta "%s" en la salida\n' "$1" "$2"
    cat "$tmp/salida"
    fail=1
  fi
}
# cortar <señal>: con la prueba a medias, manda la señal solo a la copia.
cortar() {
  lanzar colgada 60 --carga
  for _ in $(seq 400); do
    [ ! -e "$tmp/lista" ] || break
    sleep 0.05
  done
  kill "-$1" "$copia"
  comprobar "cortada con $1 no deja procesos de carga" 143 todas
}

lanzar sin 60
comprobar "sin --carga no hay procesos de carga" 0 ninguna
if grep -q 'carga,\|con carga' "$tmp/salida"; then
  printf 'FAIL sin --carga la salida no habla de carga\n'
  cat "$tmp/salida"
  fail=1
else
  echo "ok   sin --carga la salida no habla de carga"
fi

lanzar carga 60 --carga
comprobar "con --carga hay uno por núcleo mientras dura la prueba" 0 todas
dice "la salida anuncia la carga y cuántos procesos" \
  "autopruebas: pasada con carga, $nucleos procesos de CPU"
dice "el resumen también lo dice" "0 con falla (con carga: $nucleos procesos de CPU)"

lanzar falla 60 --carga
comprobar "una prueba que falla no deja procesos de carga" 1 todas

# El límite deja margen para que la prueba cuente antes de vencer.
lanzar colgada 15 --carga
comprobar "una prueba que vence su límite no deja procesos de carga" 1 todas

cortar TERM
cortar INT

exit "$fail"
