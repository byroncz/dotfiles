#!/usr/bin/env bash
# Autoprueba de `--carga`, `--solo` y el tope de `.devkit/autopruebas.sh`
# (DEVKIT-641). Corre una copia sobre un repo temporal con dos pruebas de
# mentira; una cuenta los procesos de carga vivos. Nunca corre el real sobre este repo: encontraría esta prueba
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
  falla-colgada) echo "FAIL caso"; sleep 60 ;;
esac
FIN
} >"$repo/mentira-test.sh"
# La segunda, de la otra forma (`--test`): solo deja constancia de que corrió.
# shellcheck disable=SC2016 # las variables son de la prueba de mentira
printf 'if [ "${1:-}" = "--test" ]; then touch %q; fi\n' "$tmp/otra" >"$repo/otra.sh"

# lanzar <modo> <límite> [opciones]: arranca la copia en segundo plano y deja su
# pid en `copia`. El perl le devuelve SIGINT, que llega ignorado a todo lo que
# un shell no interactivo lanza así.
lanzar() {
  rm -f "$tmp/vistas" "$tmp/lista" "$tmp/otra"
  printf '%s\n' "$1" >"$tmp/modo"
  DEVKIT_AUTOPRUEBA_TIMEOUT="$2" perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
    bash "$repo/.devkit/autopruebas.sh" "${@:3}" >"$tmp/salida" 2>&1 &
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
# corrieron <nombre> <mentira: si|no> <otra: si|no>: cuáles corrieron en la
# última corrida.
corrieron() {
  local m=no o=no
  [ ! -e "$tmp/vistas" ] || m=si
  [ ! -e "$tmp/otra" ] || o=si
  if [ "$m $o" = "$2 $3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: corrieron mentira=%s otra=%s, esperado %s y %s\n' "$1" "$m" "$o" "$2" "$3"
    cat "$tmp/salida"
    fail=1
  fi
}
# sale <nombre> <código>: espera a la copia y revisa solo su código y que no
# quede carga viva; sirve cuando la prueba que cuenta no llega a correr.
sale() {
  local rc vivas
  wait "$copia"
  rc=$?
  vivas=$(cargas "$copia")
  copia=""
  if [ "$rc" = "$2" ] && [ "$vivas" = 0 ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: salida %s (esperada %s), cargas vivas %s\n' "$1" "$rc" "$2" "$vivas"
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

# --solo: lo que recibe es el diff de un PR, con archivos que no son pruebas.
lanzar carga 60 --carga --solo README.md mentira-test.sh .devkit/autopruebas.sh
comprobar "--solo corre la prueba que está entre los archivos" 0 todas
corrieron "--solo deja fuera las demás" si no
lanzar carga 60 --carga --solo otra.sh borrada-test.sh
sale "--solo reconoce un script con --test e ignora una prueba borrada" 0
corrieron "--solo corrió solo ese script" no si
lanzar carga 60 --carga --solo README.md
sale "--solo sin ninguna prueba sale con 0" 0
corrieron "--solo sin ninguna prueba no corre el banco" no no
lanzar carga 60 --carga --solo
sale "--solo sin archivos sale con 0" 0
corrieron "--solo sin archivos no corre el banco" no no
lanzar carga 60 --otra-cosa
sale "una opción desconocida sale con 64" 64
corrieron "una opción desconocida no corre nada" no no

# El tope de la corrida no pone en rojo lo que no alcanzó a auditar, pero sí
# lo que ya había fallado.
DEVKIT_AUTOPRUEBAS_TOPE=10 lanzar colgada 60 --carga
comprobar "la prueba cortada por el tope no es una falla" 0 todas
dice "la cortada y las que faltaban salen sin auditar" \
  "autopruebas: 2 sin auditar por el tope de 10 s"
corrieron "agotado el tope no corre ninguna más" si no
DEVKIT_AUTOPRUEBAS_TOPE=10 lanzar falla-colgada 60 --carga
comprobar "una cortada que ya imprimió FAIL sigue siendo falla" 1 todas
DEVKIT_AUTOPRUEBAS_TOPE=30 lanzar falla 60 --carga
comprobar "una que falla antes del tope sigue siendo falla" 1 todas
DEVKIT_AUTOPRUEBAS_TOPE=-5 lanzar carga 60 --carga
sale "con el tope ya vencido no corre nada y sale con 0" 0
corrieron "con el tope ya vencido no corre ninguna" no no

exit "$fail"
