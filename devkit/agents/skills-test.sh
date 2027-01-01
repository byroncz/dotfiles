#!/usr/bin/env bash
# Prueba del texto de las skills (DEVKIT-624): una regla que vive solo en un
# SKILL.md se puede perder al reescribirlo sin que nada lo note.
#
# Hay una función por regla, anclada en pocas palabras de ella: cambiar la
# redacción alrededor no rompe la prueba; perder la regla, sí. Cada ancla se
# demuestra además contra una copia de la skill sin el punto que la trae.
# Uso: bash devkit/agents/skills-test.sh
set -u
export LC_ALL=C.UTF-8
aqui="$(cd "$(dirname "$0")" && pwd)"
epic_plan="$aqui/skills/epic-plan/SKILL.md"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FAIL  $1"
  fallos=1
}

# tiene <archivo> <frase>...: están todas, sin importar los cortes de línea.
tiene() {
  local texto frase
  texto="$(tr -s '[:space:]' ' ' <"$1")"
  shift
  for frase; do
    [[ $texto == *"$frase"* ]] || return 1
  done
}

# sin_punto <frase> <archivo>: el archivo sin el primer punto de lista (o
# párrafo) que trae la frase. Solo el primero: si la frase está repetida, la
# comprobación sigue pasando y delata que el ancla no distingue la regla.
sin_punto() {
  FRASE="$1" awk '
    function cierra(   plano) {
      plano = bloque
      gsub(/[[:space:]]+/, " ", plano)
      if (!quitado && index(plano, ENVIRON["FRASE"])) quitado = 1
      else printf "%s", bloque
      bloque = ""
    }
    /^[[:space:]]*([-*]|[0-9]+\.)[[:space:]]/ || /^#/ || /^[[:space:]]*$/ { cierra() }
    { bloque = bloque $0 "\n" }
    END { cierra() }' "$2"
}

# comprobar <skill> <regla> <frase>...: la skill trae la regla y, sin el punto
# de cualquiera de sus frases, la comprobación falla.
comprobar() {
  local skill="$1" regla="$2" frase
  shift 2
  for frase; do
    if ! tiene "$skill" "$frase"; then
      falla "$regla: falta «$frase»"
      continue
    fi
    sin_punto "$frase" "$skill" >"$tmp/copia.md"
    if tiene "$tmp/copia.md" "$@"; then
      falla "$regla: sin el punto de «$frase» la comprobación sigue pasando"
    else
      ok "$regla: «$frase»"
    fi
  done
}

# epic-plan, paso 3: la prueba que decide si corregir un texto es de la Épica.
regla_texto_falso() {
  comprobar "$epic_plan" 'prueba del texto falso' \
    'deja falso un texto versionado' \
    'corregirlo es parte de la Épica' \
    'seguiría siendo cierto después del cambio, es trabajo nuevo'
}

# epic-plan, paso 3: lo que excede el alcance sigue esperando al humano.
regla_trabajo_nuevo() {
  comprobar "$epic_plan" 'trabajo nuevo a Por refinar' \
    'va a una Épica nueva en Por refinar vía `task-create`' \
    'Trabajo nuevo nunca nace en `Lista`'
}

regla_texto_falso
regla_trabajo_nuevo
exit "$fallos"
