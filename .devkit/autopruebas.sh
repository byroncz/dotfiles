#!/usr/bin/env bash
# Corre todas las autopruebas del repo (DEVKIT-488). Lo usa el workflow
# `.github/workflows/autopruebas.yml` en cada PR. `.devkit/verify.sh` lo corre
# en local solo como respaldo, si el repo no tiene CI de pull request
# (DEVKIT-504): la misma lista y el mismo entorno en los dos lados.
#
# Uso: autopruebas.sh            corre todas
#      autopruebas.sh --lista    solo dice cuáles correría
#      autopruebas.sh --carga    corre todas con un proceso de CPU por núcleo
#      autopruebas.sh [--carga] --solo [<archivo>...]
#                                corre solo las pruebas que estén entre esos
#                                archivos; sin ninguna, no corre nada
#
# Se encuentran por convención, nunca por una lista de nombres:
#   - todo archivo `*-test.sh` es la prueba entera y corre sin argumentos;
#   - todo `.sh` que atiende `--test` (`[ "${1:-}" = "--test" ]` o una rama
#     `--test)` o `"--test ")` de un `case`) corre con `--test`.
# Una prueba nueva que siga una de las dos formas entra sola. Un `.sh` que
# documenta `<nombre> --test` en su cabecera y usa otra forma hace fallar la
# corrida, para que no se omita en silencio.
#
# Con `--carga` giran `nproc` procesos de CPU mientras dura cada prueba, para
# ver que el resultado no cambia con la máquina ocupada (DEVKIT-641). CI hace
# esa pasada solo sobre las pruebas que el PR agrega o modifica: le pasa a
# `--solo` todo lo que cambió y aquí se decide, por la convención de arriba,
# cuáles de esos archivos son pruebas.
#
# De una prueba que pasa solo se muestran las líneas que empiezan con `nota `:
# lo que deba quedar en el log de CI (DEVKIT-610).
#
# Sale con 1 si alguna falla o vence su límite, o si no encontró ninguna.
# `DEVKIT_AUTOPRUEBA_TIMEOUT` es el límite de cada una en segundos (900).
# `DEVKIT_AUTOPRUEBAS_TOPE` es el tiempo en segundos para toda la corrida (sin
# definir, no hay tope). Lo que no alcance a correr, o quede cortado por él sin
# haber impreso un `FAIL`, se lista como «sin auditar» y no cuenta como falla:
# CI lo usa para que la pasada con carga no venza la espera de `task-submit`.
set -u
lista=0 carga=0 solo=0
elegidas=()
while [ $# -gt 0 ]; do
  case "$1" in
    --lista) lista=1 ;;
    --carga) carga=1 ;;
    --solo) solo=1; elegidas=("${@:2}"); break ;;
    *) echo "autopruebas: opción desconocida: $1" >&2; exit 64 ;;
  esac
  shift
done
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
limite=${DEVKIT_AUTOPRUEBA_TIMEOUT:-900}
tope=${DEVKIT_AUTOPRUEBAS_TOPE:-}

# El entorno del que invoca no puede cambiar el resultado: un agente trae
# `DEVKIT_*` (ronda, modelo, lock) que las pruebas leerían como propias, y el
# locale de la imagen es C.UTF-8.
for variable in $(compgen -e); do
  case "$variable" in DEVKIT_*) unset "$variable" ;; esac
done
export LANG=C.UTF-8 LC_ALL=C.UTF-8

# Anclado al inicio de línea: un comentario que nombre `--test` no cuenta.
patron='^[[:space:]]*("?--test ?"?\)|if \[ "\$\{1:-\}" = "?--test"? \])'
# documenta_test <archivo>: su cabecera (los comentarios del principio) muestra
# `<nombre> --test` como forma de uso.
documenta_test() {
  local nombre
  nombre=$(basename "$1" .sh)
  awk 'NR == 1 && /^#!/ { next } !/^#/ { exit } { print }' "$1" |
    grep -E "^#[[:space:]]*(Uso:[[:space:]]*)?(bash[[:space:]]+)?([^[:space:]]*/)?${nombre}(\.sh)?[[:space:]]+--test([[:space:]]|\$)" >/dev/null
}
yo=".devkit/$(basename "${BASH_SOURCE[0]}")"
pruebas=()
omitidas=()
while IFS= read -r f; do
  [ -f "$f" ] || continue
  [ "$f" != "$yo" ] || continue # correrse a sí mismo no termina nunca
  case "$f" in
    *-test.sh) pruebas+=("$f") ;;
    *)
      if grep -qE "$patron" "$f"; then
        pruebas+=("$f --test")
      elif documenta_test "$f"; then
        omitidas+=("$f")
      fi
      ;;
  esac
done < <(git ls-files --cached --others --exclude-standard -- '*.sh')

[ "${#pruebas[@]}" -gt 0 ] || { echo "autopruebas: no encontré ninguna" >&2; exit 1; }
if [ "${#omitidas[@]}" -gt 0 ]; then
  echo "autopruebas: documentan --test pero no lo atienden con una forma reconocida:" >&2
  printf '  %s\n' "${omitidas[@]}" >&2
  exit 1
fi
if [ "$solo" = 1 ]; then
  todas=("${pruebas[@]}")
  pruebas=()
  for prueba in "${todas[@]}"; do
    for archivo in "${elegidas[@]}"; do
      if [ "${prueba%% *}" = "$archivo" ]; then
        pruebas+=("$prueba")
        break
      fi
    done
  done
  if [ "${#pruebas[@]}" -eq 0 ]; then
    echo "autopruebas: ninguna prueba entre los archivos de --solo; no corro nada" >&2
    exit 0
  fi
fi
if [ "$lista" = 1 ]; then
  printf '%s\n' "${pruebas[@]}"
  exit 0
fi

# `devkit-carga <pid>` identifica en `ps` los procesos de carga de esta
# corrida. Cada uno se apaga solo si este script muere sin poder matarlos
# (SIGKILL).
nucleos=0
aviso=""
if [ "$carga" = 1 ]; then
  nucleos=$(nproc) || exit 1
  aviso=" (con carga: $nucleos procesos de CPU)"
  echo "autopruebas: pasada con carga, $nucleos procesos de CPU (uno por núcleo)"
fi
cargas=()
cargar() {
  local i
  for ((i = 0; i < nucleos; i++)); do
    bash -c 'while kill -0 "$1"; do :; done' devkit-carga "$$" </dev/null >/dev/null 2>&1 &
    cargas+=("$!")
  done
}
descargar() {
  [ "${#cargas[@]}" -gt 0 ] || return 0
  { kill -KILL "${cargas[@]}"; wait "${cargas[@]}"; } 2>/dev/null
  cargas=()
}

salida=$(mktemp) || exit 1
trap 'descargar; rm -f "$salida"' EXIT
# `timeout` abre su propio grupo de procesos: si cortan este script (el límite
# de verify-run.sh, Ctrl-C), hay que pasarle la señal o la prueba en curso
# queda huérfana. Por eso corre en segundo plano y se espera con `wait`.
pid=""
trap '[ -z "$pid" ] || kill "$pid" 2>/dev/null; exit 143' INT TERM
fallidas=()
sin_auditar=()
for prueba in "${pruebas[@]}"; do
  read -r archivo opcion <<<"$prueba"
  limite_prueba=$limite
  if [ -n "$tope" ]; then
    queda=$((tope - SECONDS))
    if [ "$queda" -le 0 ]; then
      sin_auditar+=("$prueba")
      continue
    fi
    [ "$queda" -ge "$limite" ] || limite_prueba=$queda
  fi
  cargar
  inicio=$SECONDS
  # Lanzado en segundo plano por un shell no interactivo, SIGINT llega
  # ignorado y las pruebas de Ctrl-C fallan sin que haya defecto: perl le
  # devuelve la disposición por defecto (DEVKIT-93).
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
    timeout --kill-after=10 "$limite_prueba" bash "$archivo" ${opcion:+"$opcion"} </dev/null >"$salida" 2>&1 &
  pid=$!
  wait "$pid"
  rc=$?
  pid=""
  dur=$((SECONDS - inicio))
  descargar
  if [ "$rc" -eq 0 ]; then
    printf 'ok    %s (%s s)\n' "$prueba" "$dur"
    sed -n 's/^nota /      /p' "$salida"
    continue
  fi
  # Cortada por el tope de la corrida, no por su propio límite: sin un `FAIL`
  # a la vista no se sabe si iba a fallar.
  if [ "$limite_prueba" != "$limite" ] && [ "$dur" -ge "$limite_prueba" ] &&
    { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && ! grep -qE '^FAIL ' "$salida"; then
    sin_auditar+=("$prueba")
    continue
  fi
  fallidas+=("$prueba")
  printf 'FALLA %s (salida %s tras %s s)\n' "$prueba" "$rc" "$dur"
  # Solo lo que sirve para juzgar: las líneas FAIL y el final de la salida.
  { grep -E '^FAIL ' "$salida"; tail -n 30 "$salida"; } | sed 's/^/      /'
done

if [ "${#sin_auditar[@]}" -gt 0 ]; then
  motivo="autopruebas: ${#sin_auditar[@]} sin auditar por el tope de $tope s de la corrida"
  # En Actions, la anotación se ve en el PR sin abrir el log.
  [ -z "${GITHUB_ACTIONS:-}" ] || echo "::warning::$motivo: ${sin_auditar[*]}"
  echo "$motivo:"
  printf '  %s\n' "${sin_auditar[@]}"
fi
printf 'autopruebas: %s corridas, %s con falla%s\n' $((${#pruebas[@]} - ${#sin_auditar[@]})) "${#fallidas[@]}" "$aviso"
[ "${#fallidas[@]}" -eq 0 ] || { printf '  %s\n' "${fallidas[@]}"; exit 1; }
