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
pr_verify="$aqui/skills/pr-verify/SKILL.md"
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

# paso2 <skill>: solo el paso 2, para que una frase suelta en otro paso no
# cuente.
paso2() {
  awk '/^2\. / { dentro = 1 }
    /^3\. / { exit }
    dentro' "$1"
}

# epic-plan, paso 2: las dos fuentes de la cola y para qué sirve cada una
# (DEVKIT-626).
regla_cola_fuentes() {
  paso2 "$epic_plan" >"$tmp/paso2.md"
  comprobar "$tmp/paso2.md" 'cards en la cola' \
    'cards del proyecto en `Lista` y `En progreso`, con Clave y título' \
    'qué mecanismo se va a cambiar'
  comprobar "$tmp/paso2.md" 'PR abiertos' \
    'archivos que toca cada PR abierto' \
    'fuente autoritativa de qué se está cambiando'
}

# epic-plan, paso 2: leer la cola cuesta dos consultas (DEVKIT-626).
regla_cola_costo() {
  paso2 "$epic_plan" >"$tmp/paso2.md"
  comprobar "$tmp/paso2.md" 'costo de leer la cola' \
    'una sola consulta a Tareas, que trae todas las cards' \
    'una sola consulta a GitHub, que trae todos los PR con sus archivos' \
    'No abras el cuerpo de cada card: solo el de la que'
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

# epic-plan, paso 3: el README de la raíz se genera (DEVKIT-625).
regla_readme_generado() {
  comprobar "$epic_plan" 'README generado' \
    '`README.md` de la raíz no se edita a mano' \
    'se regenera con `devkit/scripts/gen-readme.sh`' \
    'obliga a regenerarlo en la misma card'
}

# epic-plan, paso 3: los archivos del repo del template donde mirar primero.
archivos=(
  'devkit/scripts/comandos.txt'
  'devkit/agents/skills/README.md'
  'infra/gcp/README.md'
  'devkit/agents/skills/*/SKILL.md'
  'devkit/README.tmpl.md'
  'devkit/agents/*.template.*'
  'AGENTS.md'
)

# lista <skill>: solo la lista. Fuera de ella, la skill ya nombra `AGENTS.md`.
lista() {
  awk '/Dónde mirar primero/ { dentro = 1 }
    dentro && /^[[:space:]]*$/ { exit }
    dentro' "$1"
}

# nombra_archivos <skill>: la lista trae cada archivo, entre comillas invertidas.
nombra_archivos() {
  local texto ruta
  texto="$(lista "$1")"
  for ruta in "${archivos[@]}"; do
    [[ $texto == *"\`$ruta\`"* ]] || return 1
  done
}

# rutas_existen <skill>: cada ruta entre comillas invertidas de la lista, salvo
# el nombre genérico `SKILL.md`, existe en el repo (los comodines, con al menos
# un archivo).
rutas_existen() {
  local ruta
  while IFS= read -r ruta; do
    [[ $ruta == SKILL.md ]] && continue
    compgen -G "$aqui/../../$ruta" >/dev/null || return 1
  done < <(lista "$1" | grep -o '`[^`]*`' | tr -d '`')
}

lista_archivos() {
  local ruta texto
  texto="$(<"$epic_plan")"
  if nombra_archivos "$epic_plan"; then
    ok 'lista de archivos: la skill nombra todos'
  else
    falla 'lista de archivos: falta alguno'
  fi
  for ruta in "${archivos[@]}"; do
    printf '%s\n' "${texto//"\`$ruta\`"/}" >"$tmp/copia.md"
    if nombra_archivos "$tmp/copia.md"; then
      falla "lista de archivos: sin «$ruta» la comprobación sigue pasando"
    else
      ok "lista de archivos: «$ruta»"
    fi
  done
  if rutas_existen "$epic_plan"; then
    ok 'lista de archivos: cada ruta existe'
  else
    falla 'lista de archivos: nombra una ruta que no existe'
  fi
  printf '%s\n' "${texto//infra\/gcp\/README.md/infra/gcp/NO-EXISTE.md}" >"$tmp/copia.md"
  if rutas_existen "$tmp/copia.md"; then
    falla 'lista de archivos: una ruta inexistente pasa'
  else
    ok 'lista de archivos: una ruta inexistente falla'
  fi
}

# seccion <título> <skill>: solo esa sección de segundo nivel.
seccion() {
  awk -v titulo="## $1" '$0 == titulo { dentro = 1; print; next }
    /^## / { dentro = 0 }
    dentro' "$2"
}

# epic-plan, paso 3: las hijas se comparan también con la cola (DEVKIT-628).
regla_cola_alcance() {
  comprobar "$epic_plan" 'comparar con la cola' \
    'Compara cada hija con las demás hijas y también con las cards en cola' \
    'También depende la hija que necesita código que otra hija o una card en cola crea'
}

# epic-plan, pasos 3 y 6: mismo archivo, la hija nace esperando (DEVKIT-628).
regla_cola_archivo() {
  comprobar "$epic_plan" 'mismo archivo' \
    'nace con esa card en `Depende de` y con el motivo en sus Notas' \
    'no declares la dependencia inversa: sería un ciclo' \
    'una hija sin hermanas anteriores puede nacer con `Depende de`'
}

# epic-plan, paso 3: mismo mecanismo en archivos distintos (DEVKIT-628).
regla_cola_mecanismo() {
  comprobar "$epic_plan" 'mismo mecanismo' \
    'no hay dependencia; las Notas de la hija nombran la otra card y la convención' \
    'la convención es la que esa card establece' \
    'la convención la decide este plan y va en las Notas de las dos'
}

# conserva_depende <skill>: «Conversión en Tarea» manda dejar `Depende de` como
# estaba.
conserva_depende() {
  seccion 'Conversión en Tarea' "$1" | tr -s '[:space:]' ' ' |
    grep -q '`Depende de`[^.]*quedan\? como estaba'
}

# epic-plan, «Conversión en Tarea»: la card convertida recibe el mismo trato
# (DEVKIT-628).
regla_cola_conversion() {
  seccion 'Conversión en Tarea' "$epic_plan" >"$tmp/conversion.md"
  comprobar "$tmp/conversion.md" 'conversión en Tarea' \
    'suma a `Depende de` la card en cola, sin quitar lo que ya tenía' \
    'añade "Depende de <Clave>: <motivo>."' \
    '"Convención: <la convención>, la de <Clave>."'
  if conserva_depende "$epic_plan"; then
    falla 'conversión en Tarea: deja `Depende de` como estaba'
  else
    ok 'conversión en Tarea: ya no deja `Depende de` como estaba'
  fi
  sed 's/`Tipo` y el resto del cuerpo/`Tipo`, `Depende de` y el resto del cuerpo/' \
    "$epic_plan" >"$tmp/copia.md"
  if conserva_depende "$tmp/copia.md"; then
    ok 'conversión en Tarea: una copia que lo deja como estaba falla'
  else
    falla 'conversión en Tarea: una copia que lo deja como estaba pasa'
  fi
}

# pr-verify: qué cuenta como evidencia y cómo se juzga (DEVKIT-659).
regla_verificar() {
  comprobar "$pr_verify" 'verificación' \
    'son afirmaciones por comprobar, no evidencia' \
    'termina **sin publicar nada**' \
    '`Confirmado`: el problema ocurre en el head' \
    '`No reproducido`: no ocurre en el head'
}

# pr-verify: la suite afectada y la mutación (DEVKIT-659).
regla_verificar_mutacion() {
  comprobar "$pr_verify" 'suite y mutación' \
    'aplica al menos una mutación' \
    'se ejecuta solo con `pr-verify-correr.sh`' \
    'No uses el corredor de todo el banco' \
    'Los casos nuevos del PR deben aparecer' \
    'regístralo con el motivo'
}

# pr-verify: informa y no toca nada (DEVKIT-659).
regla_verificar_limites() {
  comprobar "$pr_verify" 'límites' \
    'No apruebas, no mezclas y no activas el auto-merge' \
    'No editas el PR ni la rama' \
    'No mueves la card' \
    'No corriges lo que encuentras' \
    'Publicas solo con `pr-verify-publish.sh`' \
    'No preguntas al humano'
}

regla_cola_fuentes
regla_cola_costo
regla_texto_falso
regla_trabajo_nuevo
regla_readme_generado
regla_cola_alcance
regla_cola_archivo
regla_cola_mecanismo
regla_cola_conversion
lista_archivos
regla_verificar
regla_verificar_mutacion
regla_verificar_limites
exit "$fallos"
