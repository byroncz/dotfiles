#!/usr/bin/env bash
# Ejecutor del revisor de fin de ciclo (DEVKIT-655). Corre un comando dentro del
# worktree de un PR y, si se le pide, comprueba que ese comando falle al mutar
# un archivo. El worktree queda siempre como estaba en su head: el revisor no
# tiene `Edit` ni `Write`, y esta es su única forma de cambiar un archivo.
#
# Uso:
#   pr-verify-correr.sh <N> -- <comando...>
#   pr-verify-correr.sh <N> --mutar <archivo> -- <comando...>
#       el guion de `sed` que muta <archivo> llega por la entrada estándar
#   pr-verify-correr.sh <N> --sin-mutacion "<motivo>"
#       no corre nada: registra por qué no hubo mutación
#
# El worktree es `${DEVKIT_VERIFY_WORKTREE_DIR:-/tmp}/devkit-verify-<N>`. El
# comando corre en su raíz, con la entrada cerrada, un tope de
# `DEVKIT_VERIFY_TIMEOUT` segundos (600) y solo estas variables: PATH, LANG y
# LC_ALL en C.UTF-8, y un HOME y un DEVKIT_RUN_DIR temporales y vacíos. Al
# terminar se matan todos los procesos que dejó vivos, aunque hayan abierto otra
# sesión.
#
# Sin `--mutar` imprime la salida del comando y sale con su código.
#
# Con `--mutar` corre el comando sin cambios (línea base); si pasa, aplica el
# guion, lo corre otra vez y termina con una línea `mutación: <resultado>`:
#   cazada            el comando falló con la mutación puesta
#   no cazada         siguió pasando
#   línea base falla  ya fallaba sin mutar: no se muta
#   no aplica         el guion no cambió el archivo
#   tope              se agotó el tiempo con la mutación puesta
# Sale con 0 sea cual sea el resultado. `sed` corre con `--sandbox`: el guion
# no puede ejecutar comandos ni tocar otro archivo.
#
# Los archivos ignorados que crea el comando se borran; los que ya estaban antes
# se respetan, y lo que el comando cambie en ellos o dentro de un directorio
# ignorado que ya existía no se deshace.
#
# Registro: cada `--mutar` y cada `--sin-mutacion` agregan a
# `<worktree>.mutaciones` una línea `head, resultado, archivo, comando`,
# separados por tabulador. Con `--sin-mutacion`, el resultado es `sin mutación`,
# el archivo `-` y el motivo va en el lugar del comando.
#
# Sale con 2 si se niega (no corre ni registra nada) y con 3 si no pudo dejar el
# worktree como estaba. SIGKILL no se puede atrapar: el worktree queda con
# cambios y la corrida siguiente se niega hasta que se prepare de nuevo.
set -u
tope=${DEVKIT_VERIFY_TIMEOUT:-600}
uso='uso: pr-verify-correr.sh <N> [--mutar <archivo>] -- <comando...> | <N> --sin-mutacion "<motivo>"'

negar() {
  printf 'pr-verify-correr: %s\n' "$1" >&2
  exit 2
}

# El ejecutor se declara «subreaper» (`prctl`, opción 36) y se vuelve a lanzar
# con el mismo PID: un descendiente que pierda a su padre pasa a colgar de él y
# no de init, aunque haya abierto otra sesión con `setsid` o limpiado su entorno.
if [ "${PR_VERIFY_SUBREAPER:-}" != "$$" ]; then
  case "$(uname -m)" in
    x86_64) prctl=157 ;;
    aarch64) prctl=167 ;;
    *) negar "no conozco el número de prctl en $(uname -m)" ;;
  esac
  PR_VERIFY_SUBREAPER=$$ exec perl -e 'syscall(0 + shift, 36, 1, 0, 0, 0) == 0 or die "prctl: $!\n"; exec @ARGV' \
    "$prctl" bash "${BASH_SOURCE[0]}" "$@"
fi

[ $# -ge 1 ] || negar "$uso"
pr=$1
shift
[[ $pr =~ ^[0-9]+$ ]] || negar "<N> es el número del PR; $uso"
modo=correr
archivo=""
motivo=""
case "${1:-}" in
  --mutar)
    [ $# -ge 2 ] && [ -n "$2" ] || negar "falta el archivo a mutar; $uso"
    modo=mutar
    archivo=$2
    shift 2
    ;;
  --sin-mutacion)
    [ $# -eq 2 ] && [ -n "$2" ] || negar "--sin-mutacion pide un motivo y nada más; $uso"
    modo=sin
    motivo=$2
    shift 2
    ;;
esac
if [ "$modo" != sin ]; then
  [ "${1:-}" = "--" ] && [ $# -ge 2 ] && [ -n "$2" ] || negar "falta el comando después de --; $uso"
  shift
  [[ $tope =~ ^[1-9][0-9]*$ ]] || negar "DEVKIT_VERIFY_TIMEOUT es un entero de segundos mayor que 0, no '$tope'"
fi

# Un GIT_DIR heredado mandaría el `reset --hard` de abajo a otro repo.
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars)
wt="${DEVKIT_VERIFY_WORKTREE_DIR:-/tmp}/devkit-verify-$pr"
[ -d "$wt" ] || negar "el worktree $wt no existe"
wt_real=$(realpath -e -- "$wt") || negar "no pude resolver $wt"
g() { git -C "$wt_real" -c core.hooksPath=/dev/null "$@"; }
# Sin esto, un directorio cualquiera dentro de otro repo operaría sobre ese repo.
[ "$(g rev-parse --show-toplevel 2>/dev/null)" = "$wt_real" ] || negar "$wt no es un worktree de git"
head=$(g rev-parse --verify -q HEAD) || negar "$wt no tiene commits"
ref=$(g symbolic-ref -q HEAD) || ref="" # vacío: HEAD suelto
registro="$wt.mutaciones"

# anotar <resultado> <archivo> <comando o motivo>
anotar() {
  printf '%s\t%s\t%s\t%s\n' "$head" "$1" "${2//[$'\t\n']/ }" "${3//[$'\t\n']/ }" >>"$registro" ||
    { echo "pr-verify-correr: no pude escribir $registro" >&2; exit 1; }
}

if [ "$modo" = sin ]; then
  anotar "sin mutación" - "$motivo"
  echo "mutación: sin mutación"
  exit 0
fi

# Dos corridas a la vez se pisarían: una mediría la mutación de la otra.
exec 9<"$wt_real"
flock -n 9 || negar "ya hay otra corrida en $wt; espera a que termine"
# Restaurar es volver al head: lo que ya estuviera cambiado se perdería.
estado=$(g status --porcelain --untracked-files=normal) || negar "git status falló en $wt"
[ -z "$estado" ] || negar "$wt ya tiene cambios; prepáralo de nuevo antes de correr"

nombre=""
if [ "$modo" = mutar ]; then
  case "$archivo" in /*) negar "$archivo: la ruta es relativa a la raíz del worktree" ;; esac
  case "/$archivo/" in */../*) negar "$archivo: la ruta no admite '..'" ;; esac
  [ -f "$wt_real/$archivo" ] && [ ! -L "$wt_real/$archivo" ] ||
    negar "$archivo no existe en el worktree o no es un archivo regular"
  nombre=$(g --literal-pathspecs ls-files --full-name -- "$archivo")
  # También descarta lo que llega por un directorio que es un enlace.
  [ -n "$nombre" ] && [ "$(realpath -e -- "$wt_real/$archivo")" = "$wt_real/$nombre" ] ||
    negar "$archivo no es un archivo versionado dentro del worktree"
fi

pid=""   # comando en curso
sucio=0  # 1: el worktree puede no estar como en el head
tmp=$(mktemp -d) || exit 1

# ignorados <destino>: los que git ignora en el worktree, ordenados y separados
# por nulo. Un directorio ignorado entero figura como un solo nombre.
ignorados() {
  g ls-files -z --others --ignored --exclude-standard --directory >"$1.bruto" &&
    LC_ALL=C sort -z "$1.bruto" >"$1"
}
# Los que ya están antes de correr se respetan (un `.venv` preparado).
ignorados "$tmp/antes" || negar "no pude listar los ignorados de $wt"

# borrar_ignorados_nuevos: borra los ignorados que no estaban antes de correr.
borrar_ignorados_nuevos() {
  local nombre_nuevo rc_borrar=0
  ignorados "$tmp/despues" || return 1
  LC_ALL=C comm -z -13 "$tmp/antes" "$tmp/despues" >"$tmp/nuevos" || return 1
  while IFS= read -r -d '' nombre_nuevo; do
    rm -rf -- "$wt_real/$nombre_nuevo" || rc_borrar=1
  done <"$tmp/nuevos"
  return "$rc_borrar"
}

# vivos: todos los descendientes del ejecutor, sin contar zombis ni los que crea
# la propia llamada. Se usa siempre como `$(vivos)`.
vivos() {
  local yo=$BASHPID
  ps -e -o pid=,ppid=,stat= | awk -v raiz="$$" -v yo="$yo" '
    { padre[$1] = $2; estado[$1] = $3 }
    END {
      for (p in padre) {
        for (a = padre[p]; a in padre && a != raiz && a != yo; a = padre[a]);
        if (a == raiz && p != yo && estado[p] !~ /^Z/) print p
      }
    }'
}

matar() {
  [ -n "$pid" ] || return 0
  local _ quedan
  for _ in {1..50}; do
    quedan=$(vivos)
    [ -n "$quedan" ] || break
    # shellcheck disable=SC2086
    kill -KILL $quedan 2>/dev/null
    sleep 0.1
  done
  pid=""
}

# Vuelve al head sin mover ninguna otra rama, aunque el comando haya cambiado de
# rama o comiteado.
restaurar() {
  if [ -n "$ref" ]; then
    g symbolic-ref HEAD "$ref"
  else
    g checkout -q -f --detach "$head"
  fi
  g reset -q --hard "$head"
  g clean -q -ffd
  local queda borrados=0
  borrar_ignorados_nuevos || borrados=1
  if [ "$borrados" = 0 ] && [ "$(g rev-parse HEAD)" = "$head" ] &&
    queda=$(g status --porcelain --untracked-files=normal) && [ -z "$queda" ]; then
    sucio=0
    return 0
  fi
  sucio=0 # ya se avisa aquí: al salir no se reintenta
  echo "pr-verify-correr: NO pude restaurar $wt a $head; revísalo con git -C $wt status" >&2
  return 1
}

al_salir() {
  local rc_final=$?
  trap '' INT TERM HUP PIPE
  if [ -n "$pid" ]; then
    # Interrumpido: primero TERM, para que las suites limpien lo suyo.
    # shellcheck disable=SC2046
    kill -TERM $(vivos) 2>/dev/null
    sleep 1
    matar
  fi
  if [ "$sucio" = 1 ]; then restaurar || rc_final=3; fi
  chmod -R u+w "$tmp" 2>/dev/null
  rm -rf "$tmp"
  exit "$rc_final"
}
trap al_salir EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# correr <comando...>: deja el código en `rc`, en `agotado` si venció el tope y
# en `salida` el archivo con todo lo que imprimió.
correr() {
  local base inicio
  base=$(mktemp -d "$tmp/corrida.XXXXXX") && mkdir "$base/home" "$base/run" || exit 1
  salida="$base/salida"
  sucio=1
  inicio=$SECONDS
  # `setsid` separa al comando de la terminal: un Ctrl-C llega solo al
  # ejecutor, que decide cómo cortarlo. Perl devuelve SIGINT y SIGQUIT, que un proceso en segundo plano
  # recibe ignorados (DEVKIT-93). `timeout` avisa con TERM y a los 10 s mata.
  (cd "$wt_real" && exec perl -e '$SIG{INT} = $SIG{QUIT} = "DEFAULT"; exec @ARGV' \
    setsid env -i PATH="$PATH" HOME="$base/home" DEVKIT_RUN_DIR="$base/run" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    timeout --kill-after=10 "$tope" "$@") </dev/null >"$salida" 2>&1 9<&- &
  pid=$!
  wait "$pid"
  rc=$?
  agotado=0
  # 124 y 137 también los puede devolver el comando: cuenta si pasó el tiempo.
  if [ $((SECONDS - inicio)) -ge "$tope" ] && { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; }; then
    agotado=1
  fi
  matar
}

mostrar() {
  cat "$salida"
  [ -z "$(tail -c1 "$salida")" ] || echo
}

if [ "$modo" = correr ]; then
  correr "$@"
  restaurada=0
  restaurar || restaurada=3
  mostrar
  [ "$agotado" = 0 ] || echo "pr-verify-correr: tope de $tope s agotado" >&2
  [ "$restaurada" = 0 ] || exit 3
  exit "$rc"
fi

# El archivo mutado se genera antes de la línea base, para que un guion que no
# sirve se niegue sin haber corrido nada. El tope corta un guion como `:a;ba`.
cat >"$tmp/guion"
timeout --kill-after=1 5 sed --sandbox -f "$tmp/guion" -- "$wt_real/$nombre" \
  </dev/null >"$tmp/mutado" 2>"$tmp/error" ||
  negar "el guion de sed no sirve (salida $?; 124 es que no terminó en 5 s): $(cat "$tmp/error")"

correr "$@"
restaurada=0
restaurar || restaurada=3
echo "== línea base (salida $rc) =="
mostrar
[ "$restaurada" = 0 ] || exit 3

cambio=""
if [ "$rc" -ne 0 ]; then
  resultado="línea base falla"
else
  if cmp -s -- "$tmp/mutado" "$wt_real/$nombre"; then
    resultado="no aplica"
  else
    sucio=1
    cat "$tmp/mutado" >"$wt_real/$nombre" || exit 1
    cambio=$(g diff --no-color --no-ext-diff -- "$nombre")
    correr "$@"
    if [ "$agotado" = 1 ]; then
      resultado=tope
    elif [ "$rc" -eq 0 ]; then
      resultado="no cazada"
    else
      resultado=cazada
    fi
    restaurar || restaurada=3
  fi
fi
anotar "$resultado" "$nombre" "$*"
if [ -n "$cambio" ]; then
  echo "== mutación aplicada =="
  printf '%s\n' "$cambio"
  echo "== con la mutación (salida $rc) =="
  mostrar
fi
echo "mutación: $resultado"
exit "$restaurada"
