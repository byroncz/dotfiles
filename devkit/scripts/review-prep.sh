#!/usr/bin/env bash
# Pasos 1 a 5 de `pr-review` en bash (DEVKIT-93): leer el PR, encontrar el
# marcador, comprobar el devkit-fix, delimitar el diff, leer el resultado de CI
# y, para PRs de código, crear el worktree y correr ahí las comprobaciones
# mecánicas de la rúbrica (bash -n, ruff, pytest, git grep de nombres viejos).
# Las autopruebas no corren aquí: las corre CI (DEVKIT-488). Un PR de seis
# líneas de documentación pagó 33 turnos en Opus solo en preparar y comprobar
# lo que este script hace en segundos y sin modelo (DEVKIT-74, Épica DEVKIT-86
# Contexto 4).
#
# Uso:
#   review-prep.sh <número de PR>
#
# Sale con 0 si hay algo que revisar: imprime en stdout el bloque Markdown
# que `devkit-run.sh` agrega al prompt del agente bajo `## Material` (card,
# cuerpo del PR, diff delimitado, hallazgos anteriores y respuesta
# devkit-fix, y el resultado de cada comprobación mecánica). Sale con 3 si no
# hay nada que revisar -PR no abierto, sin card, o ya revisado en ese head
# sin respuesta del corrector, los mismos tres criterios del paso 1 a 3 de la
# skill- con el motivo en stdout, una sola línea. Cualquier otra salida
# distinta de cero es un fallo real (gh o Notion no respondieron, o no pude
# leer `project` de `.devkit/devkit.toml`): el motivo va en stderr, y quien
# llama no debe tratarlo como "nada que revisar".
#
# Tope por comprobación (DEVKIT-380): este script corre antes del agente, así
# que un `pytest` colgado no gasta turnos ni deja rastro, solo consume el tope
# de la skill entera. Cada comprobación mecánica corre bajo `timeout`
# (DEVKIT_REVIEW_CHECK_TIMEOUT, 900 s por defecto), sin entrada estándar; la
# que lo vence queda `No verificado (humano)`. La espera de CI tiene su propio
# tope (DEVKIT_REVIEW_CI_TIMEOUT, 1200 s; DEVKIT_REVIEW_CI_GRACIA, 180 s, si
# no aparece ningún check).
#
# Banco de pruebas (DEVKIT-589): el bloque cierra con `## Banco de pruebas`, el
# resultado de lo que CI ejecutó (pasó, falló o no existe) y, por cada check de
# Actions, las últimas DEVKIT_REVIEW_LOG_LINEAS (80) líneas del log de su job.
# Si el check falló, las del paso que falló. No ejecuta nada del PR.
#
# Plan de Terraform (DEVKIT-597): si ese log trae un plan, antes de las últimas
# líneas va `Plan de Terraform:`, con la línea que anuncia cada recurso (hasta
# DEVKIT_REVIEW_PLAN_LINEAS, 200) y el resumen. Se reconoce por el formato de
# salida de Terraform, no por el nombre del job: el revisor confirma ahí que un
# recurso sale en el plan sin ejecutar `terraform`.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH="${DEVKIT_GH_BIN:-gh}"
RUFF="${DEVKIT_RUFF_BIN:-ruff}"
UV="${DEVKIT_UV_BIN:-uv}"
# /tmp por defecto, igual que el paso 4 actual de la skill; sustituible para
# que la autoprueba no deje worktrees de verdad.
WORKTREE_DIR="${DEVKIT_REVIEW_WORKTREE_DIR:-/tmp}"
CHECK_TIMEOUT="${DEVKIT_REVIEW_CHECK_TIMEOUT:-900}"
CI_TIMEOUT="${DEVKIT_REVIEW_CI_TIMEOUT:-1200}"
CI_GRACIA="${DEVKIT_REVIEW_CI_GRACIA:-180}"
CI_INTERVALO="${DEVKIT_REVIEW_CI_INTERVALO:-30}"
LOG_LINEAS="${DEVKIT_REVIEW_LOG_LINEAS:-80}"
PLAN_LINEAS="${DEVKIT_REVIEW_PLAN_LINEAS:-200}"
LOG_TIMEOUT="${DEVKIT_REVIEW_LOG_TIMEOUT:-60}"

err() { printf 'review-prep: %s\n' "$*" >&2; }

numero="${1:-}"
if [ -z "$numero" ]; then
  echo "uso: review-prep.sh <número de PR>" >&2
  exit 64
fi

# --- Paso 1: el PR ----------------------------------------------------------
pr_json=$("$GH" pr view "$numero" --json number,title,state,url,headRefOid,headRefName,body,reviews,comments 2>/dev/null) \
  || { err "gh pr view $numero no respondió"; exit 1; }
estado_pr=$(jq -r '.state // ""' <<<"$pr_json")
if [ "$estado_pr" != "OPEN" ]; then
  echo "PR no abierto"
  exit 3
fi
titulo=$(jq -r '.title // ""' <<<"$pr_json")
cuerpo_pr=$(jq -r '.body // ""' <<<"$pr_json")
head=$(jq -r '.headRefOid // ""' <<<"$pr_json")

# --- Paso 2: la card ---------------------------------------------------------
codigo_proyecto=$(sed -n 's/^project[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" 2>/dev/null | head -1)
# Vacío, ninguna Clave coincide: sin esto todo PR saldría como «sin card».
[ -n "$codigo_proyecto" ] || { err "no pude leer project de $WS/.devkit/devkit.toml"; exit 1; }
clave=$(printf '%s\n' "$titulo" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p')
codigo=${clave%-*}
numero_card=${clave##*-}
if [ -z "$clave" ] || [ "$codigo" != "$codigo_proyecto" ] || [ "$numero_card" = 0 ]; then
  echo "sin card que revisar"
  exit 3
fi
card=$("$NOTION" card "$clave" 2>/dev/null) || { err "no pude leer $clave en Notion"; exit 1; }
estado_card=$(jq -r '.estado // ""' <<<"$card")
card_id=$(jq -r '.id // ""' <<<"$card")
if [ "$estado_card" != "Revisión automática" ]; then
  echo "$estado_card"
  exit 3
fi

# --- Paso 3: el último marcador ---------------------------------------------
marcador=$(jq -r '
  [.reviews[] | select(.body | test("<!-- devkit-review "))] | sort_by(.submittedAt) | last
  | if . == null then "" else "\(.submittedAt)\t\(.body)" end
' <<<"$pr_json")
marcador_sha="" marcador_verdict="" marcador_at="" ciclo_previo=""
if [ -n "$marcador" ]; then
  marcador_at=${marcador%%$'\t'*}
  marcador_body=${marcador#*$'\t'}
  linea_marcador=$(printf '%s' "$marcador_body" | grep -oE '<!-- devkit-review sha=[0-9a-f]+ verdict=(OK|CAMBIOS) -->' | head -1)
  marcador_sha=$(printf '%s' "$linea_marcador" | sed -nE 's/.*sha=([0-9a-f]+).*/\1/p')
  marcador_verdict=$(printf '%s' "$linea_marcador" | sed -nE 's/.*verdict=([A-Z]+).*/\1/p')
fi

# Cualquier marcador previo es un ciclo siguiente (diff incremental), no solo
# el caso de un head igual al del marcador: un head nuevo (código empujado
# tras el informe) también se lee desde el marcador, no desde el principio.
respuesta_fix=""
if [ -n "$marcador_sha" ]; then
  respuesta_fix=$(jq -r --arg sha "$marcador_sha" --arg at "$marcador_at" '
    [.comments[] | select(.body | test("<!-- devkit-fix sha=[0-9a-f]+ review=" + $sha + "( manual=1)? -->"))
                  | select(.createdAt > $at)] | sort_by(.createdAt) | last
    | if . == null then "" else .body end
  ' <<<"$pr_json")
  if [ "$marcador_sha" = "$head" ] && [ -z "$respuesta_fix" ]; then
    echo "ya revisado en $marcador_sha"
    exit 3
  fi
  ciclo_previo=1
fi

# --- Paso 5: delimitar el diff -----------------------------------------------
if ! git -C "$WS" fetch -q origin "pull/$numero/head" 2>/dev/null; then
  err "no pude hacer git fetch del PR $numero"
  exit 1
fi
head_sha=$(git -C "$WS" rev-parse FETCH_HEAD 2>/dev/null)
if [ -z "$head_sha" ]; then
  err "FETCH_HEAD vacío tras el fetch del PR $numero"
  exit 1
fi
# `origin/main` fresco (DEVKIT-262, H3): si la rama mezcló main en medio del
# ciclo (task-fix, sección "Mezclar origin/main"), el diff de tres puntos de
# abajo necesita el main real, no el de un fetch anterior a esa mezcla.
if ! git -C "$WS" fetch -q origin main 2>/dev/null; then
  err "no pude hacer git fetch de origin/main"
  exit 1
fi
archivos=$(git -C "$WS" diff --name-only "origin/main...$head_sha" 2>/dev/null)
diff_completo=$(git -C "$WS" diff "origin/main...$head_sha" 2>/dev/null)
mezcla_desde_marcador=""
if [ -n "$ciclo_previo" ]; then
  if [ -n "$(git -C "$WS" rev-list --merges "$marcador_sha..$head_sha" 2>/dev/null)" ]; then
    # La rama mezcló main después del marcador: el diff incremental
    # marcador..head arrastraría todo lo que trajo esa mezcla y pr-review
    # vería hallazgos falsos sobre código ajeno al PR. Se usa el diff
    # completo contra origin/main y se avisa en el Material.
    diff_mostrado="$diff_completo"
    mezcla_desde_marcador=1
  else
    diff_mostrado=$(git -C "$WS" diff "$marcador_sha" "$head_sha" 2>/dev/null)
  fi
else
  diff_mostrado="$diff_completo"
fi

# --- Clasificación: docs si el diff solo toca .md, .toml de documentación o
# SKILL.md; código en cualquier otro caso. Un archivo .toml "de
# documentación" es uno fuera del control de comportamiento del devkit: vive
# bajo un directorio docs/documentacion o su nombre lo dice.
es_docs() {
  case "$1" in
    *.md) return 0 ;;
    */SKILL.md) return 0 ;;
    *.toml)
      case "$1" in
        */docs/*|*/documentacion/*|*doc.toml|*documentacion*.toml) return 0 ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}
clasificacion=docs
if [ -z "$archivos" ]; then
  clasificacion=docs
else
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    es_docs "$f" || { clasificacion=codigo; break; }
  done <<<"$archivos"
fi

# --- Filas de comprobación, comunes a CI y a las mecánicas -------------------
check_ok=0
check_fail=0
filas=""
agregar_fila() {  # agregar_fila <comprobación> <Verificado|Falla|No verificado (humano)> [salida]
  local nombre=$1 resultado=$2 salida=${3:-}
  # "No verificado" no cuenta ni como Verificado ni como Falla: la
  # comprobación no pudo correr, y el revisor debe saberlo (H2, DEVKIT-447).
  # Aquí la causa siempre es `(humano)`: falta la herramienta, no el permiso
  # (DEVKIT-471).
  case "$resultado" in
    Verificado) check_ok=$((check_ok + 1)) ;;
    "No verificado"*) ;;
    *) check_fail=$((check_fail + 1)) ;;
  esac
  filas="$filas
- **$nombre**: $resultado${salida:+
\`\`\`
$salida
\`\`\`}"
}

# --- CI del PR (DEVKIT-488) --------------------------------------------------
# Las autopruebas las corre CI, no este script ni el revisor: aquí solo se lee
# el resultado, una fila por check. Aplica a todo PR, también de documentación,
# en un repo con un workflow de `pull_request` en main o en el head (mirar los
# dos hace que un PR que borra el workflow no se libre). CI que no corrió, no
# terminó o no salió verde es `Falla`.

hay_ci=""
DEVKIT_WS="$WS" bash "$HERE/ci-pr.sh" hay origin/main "$head_sha"
rc_ci=$?
case "$rc_ci" in
  0) hay_ci=1 ;;
  1) ;;
  # Otro código es un fallo del script, no un repo sin CI.
  *) err "ci-pr.sh hay salió con $rc_ci"; exit 1 ;;
esac

# leer_checks: imprime el arreglo JSON de checks del PR, `[]` si aún no hay
# ninguno. `gh pr checks` sale con 8 si hay pendientes, así que manda lo que
# escribió y no su código. Sale con 1 si gh no respondió.
leer_checks() {
  local salida error
  error=$(mktemp)
  salida=$("$GH" pr checks "$numero" --json name,bucket,link 2>"$error")
  if jq -e 'type == "array"' <<<"$salida" >/dev/null 2>&1; then
    printf '%s\n' "$salida"
  elif grep -qi 'no checks reported' "$error"; then
    printf '[]\n'
  else
    cat "$error" >&2
    rm -f "$error"
    return 1
  fi
  rm -f "$error"
}

# --- Banco de pruebas (DEVKIT-589) ------------------------------------------
# limpiar_log: filtra un log de job y le quita las columnas de job y paso, la
# marca de tiempo y los colores.
limpiar_log() {
  # LC_ALL=C: cada archivo de log trae un BOM, que así se borra byte a byte.
  LC_ALL=C sed -E \
    -e $'s/^[^\t]*\t[^\t]*\t//' \
    -e $'s/^\xef\xbb\xbf//' \
    -e 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' \
    -e $'s/\x1b\\[[0-9;]*[A-Za-z]//g' \
    -e $'s/\r$//'
}

# plan_de_terraform: de un log ya limpio, la línea que anuncia cada recurso
# (hasta PLAN_LINEAS) y la de resumen. Sin resumen no hay plan y no imprime
# nada: así un comentario suelto de otro log no pasa por un recurso.
plan_de_terraform() {
  LC_ALL=C awk -v max="$PLAN_LINEAS" '
    function fuera() {
      if (sobran) bloque = bloque "(quedaron fuera " sobran " líneas de recurso: tope DEVKIT_REVIEW_PLAN_LINEAS=" max ")\n"
      sobran = 0
    }
    /^  # [^(].* ((will|must) be |has moved to |will no longer be managed )/ {
      if (n < max + 0) { n++; bloque = bloque $0 "\n" } else sobran++
      next
    }
    /^(Plan: [0-9]+ to (add|import)|No changes\.)/ { fuera(); bloque = bloque $0 "\n"; hay = 1 }
    END { fuera(); if (hay) printf "%s", bloque }
  '
}

# log_job <id del job> <--log|--log-failed>: imprime el plan de Terraform, si el
# log trae uno, y las últimas líneas del log. La sangría de cuatro espacios deja
# ambos como bloque de código: lo que una prueba imprima no puede pasar por
# encabezado ni cerrar el bloque. Si no hay log, lo dice en una línea.
log_job() {
  local tmp error rc motivo plan
  tmp=$(mktemp)
  error=$(mktemp)
  timeout -k 10 "$LOG_TIMEOUT" "$GH" run view --job "$1" "$2" >"$tmp" 2>"$error" </dev/null
  rc=$?
  if [ "$rc" -eq 0 ] && [ -s "$tmp" ]; then
    plan=$(limpiar_log <"$tmp" | plan_de_terraform)
    if [ -n "$plan" ]; then
      printf '\nPlan de Terraform:\n\n'
      sed 's/^/    /' <<<"$plan"
      printf '\nÚltimas líneas del log:\n'
    fi
    echo
    tail -n "$LOG_LINEAS" "$tmp" | limpiar_log | sed 's/^/    /'
  else
    motivo=$(tr '\n' ' ' <"$error" | sed -E 's/[[:space:]]+$//')
    if [ -z "$motivo" ]; then
      if [ "$rc" -eq 0 ]; then
        motivo="gh no devolvió ninguna línea"
      else
        motivo="gh run view salió con $rc"
      fi
    fi
    printf 'log no disponible: %s\n' "$motivo"
  fi
  rm -f "$tmp" "$error"
}

# banco_de_pruebas: el cuerpo de la sección, a partir de `hay_ci` y `checks`.
banco_de_pruebas() {
  local total rotos pendientes pasados nombre bucket enlace opcion
  if [ -z "$hay_ci" ]; then
    echo "Banco de pruebas: no existe (el repo no tiene CI de \`pull_request\`)"
    return
  fi
  total=$(jq 'length' <<<"$checks")
  if [ "$total" -eq 0 ]; then
    echo "Banco de pruebas: no existe (el PR no tiene ningún check)"
    return
  fi
  pendientes=$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")
  # Un bucket desconocido cuenta como fallo, igual que en ci-pr.sh.
  rotos=$(jq '[.[] | select(.bucket | IN("pass", "skipping", "pending") | not)] | length' <<<"$checks")
  pasados=$(jq '[.[] | select(.bucket == "pass")] | length' <<<"$checks")
  if [ "$rotos" -gt 0 ] || [ "$pendientes" -gt 0 ]; then
    echo "Banco de pruebas: falló"
  elif [ "$pasados" -eq 0 ]; then
    echo "Banco de pruebas: no existe (todos los checks se saltaron)"
  else
    echo "Banco de pruebas: pasó"
  fi
  while IFS=$'\t' read -r nombre bucket enlace; do
    printf '\n### %s (%s)\n%s\n' "$nombre" "$bucket" "$enlace"
    # Un check que no es de Actions no tiene log que bajar: basta su enlace.
    if [[ $enlace =~ /actions/runs/[0-9]+/job/([0-9]+) ]]; then
      opcion=--log
      [ "$bucket" != fail ] || opcion=--log-failed
      log_job "${BASH_REMATCH[1]}" "$opcion"
    fi
  done < <(jq -r '.[] | [.name, .bucket, .link] | @tsv' <<<"$checks")
}

if [ -n "$hay_ci" ]; then
  # Espera sin modelo: el revisor no puede usar `--watch`. Sin ningún check,
  # basta con la gracia que tarda GitHub en registrarlos.
  inicio_ci=$SECONDS
  fallos_ci=0
  while :; do
    # Un error suelto (un 502) no tira la espera: solo tres seguidos.
    if ! checks=$(leer_checks); then
      fallos_ci=$((fallos_ci + 1))
      [ "$fallos_ci" -lt 3 ] || { err "gh pr checks $numero no respondió"; exit 1; }
      sleep "$CI_INTERVALO"
      continue
    fi
    fallos_ci=0
    total=$(jq 'length' <<<"$checks")
    pendientes=$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")
    limite_ci=$CI_TIMEOUT
    [ "$total" -gt 0 ] || limite_ci=$CI_GRACIA
    { [ "$total" -eq 0 ] || [ "$pendientes" -gt 0 ]; } || break
    [ $((SECONDS - inicio_ci)) -lt "$limite_ci" ] || break
    sleep "$CI_INTERVALO"
  done
  if [ "$total" -eq 0 ]; then
    agregar_fila "CI" Falla "CI no corrió: el PR no tiene ningún check tras ${CI_GRACIA}s. Causas usuales: conflicto con main o el workflow no se dispara."
  else
    while IFS=$'\t' read -r nombre bucket enlace; do
      case "$bucket" in
        pass) agregar_fila "CI: $nombre" Verificado "$bucket $enlace" ;;
        # Saltado no es verde: no ejecutó nada (un `if:` del job, por ejemplo).
        skipping) agregar_fila "CI: $nombre" "No verificado (humano)" "se saltó, no ejecutó nada $enlace" ;;
        pending) agregar_fila "CI: $nombre" Falla "no terminó en ${CI_TIMEOUT}s $enlace" ;;
        *) agregar_fila "CI: $nombre" Falla "$bucket $enlace" ;;
      esac
    done < <(jq -r '.[] | [.name, .bucket, .link] | @tsv' <<<"$checks")
  fi
fi

# --- Paso 4: worktree, solo para código --------------------------------------
worktree=""
if [ "$clasificacion" = codigo ]; then
  worktree="$WORKTREE_DIR/devkit-review-$numero"
  git -C "$WS" worktree remove --force "$worktree" 2>/dev/null
  rm -rf "$worktree" 2>/dev/null
  git -C "$WS" worktree prune 2>/dev/null
  if ! git -C "$WS" worktree add --detach "$worktree" "$head_sha" >/dev/null 2>&1; then
    err "no pude crear el worktree en $worktree"
    exit 1
  fi

  # comprobar <nombre> <directorio> <comando...>. La salida va a un archivo y
  # no a `$(...)`: un proceso que la comprobación deje en segundo plano
  # heredaría la tubería y la sustitución esperaría por él más allá del tope.
  comprobar() {
    local nombre=$1 dir=$2 tmp salida rc inicio
    shift 2
    tmp=$(mktemp)
    inicio=$SECONDS
    timeout -k 10 "$CHECK_TIMEOUT" env -C "$dir" "$@" >"$tmp" 2>&1 </dev/null
    rc=$?
    salida=$(cat "$tmp")
    rm -f "$tmp"
    # 124: venció el tope. 137: hizo falta SIGKILL; antes del tope es otra
    # cosa (falta de memoria, por ejemplo) y cuenta como Falla.
    if [ "$rc" -eq 124 ] || { [ "$rc" -eq 137 ] && [ $((SECONDS - inicio)) -ge "$CHECK_TIMEOUT" ]; }; then
      agregar_fila "$nombre" "No verificado (humano)" "superó el tope de ${CHECK_TIMEOUT}s y se mató (DEVKIT_REVIEW_CHECK_TIMEOUT). Mira el CI del PR; si el diff puede causar el cuelgue, es un hallazgo. Últimas líneas:
$(tail -n10 <<<"$salida")"
    elif [ "$rc" -eq 0 ]; then
      agregar_fila "$nombre" Verificado
    else
      agregar_fila "$nombre" Falla "$salida"
    fi
  }

  # bash -n de cada .sh tocado.
  while IFS= read -r f; do
    case "$f" in
      *.sh)
        [ -f "$worktree/$f" ] || continue
        if salida=$(bash -n "$worktree/$f" 2>&1); then
          agregar_fila "bash -n $f" Verificado
        else
          agregar_fila "bash -n $f" Falla "$salida"
        fi
        ;;
    esac
  done <<<"$archivos"

  # ruff y pytest, solo si el worktree trae Python Y la herramienta existe:
  # ni ruff ni uv vienen ya en la imagen (DEVKIT-447), así que un proyecto sin
  # ellos no recibe un "Falla" por una herramienta que no instaló.
  if [ -f "$worktree/pyproject.toml" ]; then
    if command -v "$RUFF" >/dev/null 2>&1; then
      comprobar "ruff check ." "$worktree" "$RUFF" check .
      comprobar "ruff format --check ." "$worktree" "$RUFF" format --check .
    else
      agregar_fila "ruff" "No verificado (humano)" "ruff no está instalado ($RUFF): el worktree trae pyproject.toml y no se pudo correr ruff check ni ruff format --check."
    fi
    if command -v "$UV" >/dev/null 2>&1 \
       && { [ -d "$worktree/tests" ] || grep -qi pytest "$worktree/pyproject.toml" 2>/dev/null; }; then
      comprobar "uv run pytest" "$worktree" "$UV" run pytest
    elif ! command -v "$UV" >/dev/null 2>&1 \
         && { [ -d "$worktree/tests" ] || grep -qi pytest "$worktree/pyproject.toml" 2>/dev/null; }; then
      agregar_fila "uv run pytest" "No verificado (humano)" "uv no está instalado ($UV): el worktree trae pruebas de Python y no se pudo correr pytest."
    fi
  fi

  # git grep de cada identificador que el diff renombra o borra: nombres de
  # función bash (`nombre() {`) o variables en mayúsculas (`NOMBRE=`) que
  # aparecen en una línea borrada y no en ninguna línea agregada. Si sobrevive
  # una referencia al nombre viejo en el árbol nuevo, es un hallazgo (H1 de
  # pr-review típico de un rename a medias).
  #
  # `definiciones_de` solo cuenta una definición real: la línea entera es
  # `nombre() {` (con `function` opcional) o una sola asignación `NOMBRE=`
  # (con `readonly`/`export`/`local` opcional) sin otra asignación después.
  # Descarta así una lista de variables delante de un comando, ej.
  # `DEVKIT_RUN_DIR="$tmp/run" DEVKIT_WS="$tmp" \` (H3 de la revisión del PR
  # 67): esa línea no define nada, solo arma el entorno de una invocación.
  definiciones_de() {
    awk '
      {
        linea = $0
        if (match(linea, /^[[:space:]]*(function[[:space:]]+)?[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{?[[:space:]]*$/)) {
          resto = linea
          sub(/^[[:space:]]*(function[[:space:]]+)?/, "", resto)
          sub(/\(\).*/, "", resto)
          print resto
          next
        }
        resto = linea
        sub(/^[[:space:]]*(readonly[[:space:]]+|export[[:space:]]+|local[[:space:]]+)?/, "", resto)
        if (match(resto, /^[A-Z_][A-Z0-9_]*=/)) {
          nombre = substr(resto, 1, RLENGTH - 1)
          despues = substr(resto, RLENGTH + 1)
          if (despues !~ /[[:space:]][A-Za-z_][A-Za-z0-9_]*=/) print nombre
        }
      }
    '
  }
  borrados=$(printf '%s\n' "$diff_completo" | grep -E '^-[^-]' | sed -E 's/^-//' | definiciones_de | sort -u)
  agregados=$(printf '%s\n' "$diff_completo" | grep -E '^\+[^+]' | sed -E 's/^\+//' | definiciones_de | sort -u)
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    grep -qxF "$id" <<<"$agregados" && continue
    # Sigue definido en el árbol nuevo, aunque no en una línea agregada de
    # este diff (ej. se borró una reasignación duplicada y la definición de
    # verdad vive sin tocar en otra parte del archivo): no es un rename a
    # medias, nada que reportar.
    if git -C "$worktree" grep -qE "^[[:space:]]*(function[[:space:]]+)?${id}\\(\\)|^[[:space:]]*(readonly[[:space:]]+|export[[:space:]]+|local[[:space:]]+)?${id}=" -- . 2>/dev/null; then
      continue
    fi
    if sobrevive=$(git -C "$worktree" grep -n -F -w "$id" -- . 2>/dev/null); then
      agregar_fila "git grep $id (renombrado o borrado)" Falla "$sobrevive"
    else
      agregar_fila "git grep $id (renombrado o borrado)" Verificado
    fi
  done <<<"$borrados"
fi

resultado_mecanico="Comprobaciones mecánicas ($check_ok Verificado, $check_fail Falla):$filas"
if [ -z "$filas" ]; then
  if [ "$clasificacion" = codigo ]; then
    resultado_mecanico="Comprobaciones mecánicas: nada que ejecutar (sin CI, sin .sh, sin Python, sin identificadores borrados)."
  else
    resultado_mecanico="PR de documentación: sin worktree, sin comprobaciones mecánicas."
  fi
fi

# --- Card: Objetivo y Criterios, sin Notas ni Comentarios --------------------
card_md=$("$NOTION" contenido "$card_id" 2>/dev/null | awk '
  /^## / { activo = ($0 == "## Objetivo" || $0 ~ /^## Criterios/) }
  activo { print }
')

# --- El bloque final ----------------------------------------------------------
{
  echo "## Card"
  echo "$card_md"
  echo
  echo "## Cuerpo del PR"
  echo "$cuerpo_pr"
  echo
  if [ -n "$mezcla_desde_marcador" ]; then
    echo "## Diff (completo: la rama mezcló main después del marcador $marcador_sha)"
  elif [ -n "$ciclo_previo" ]; then
    echo "## Diff (desde el marcador $marcador_sha)"
  else
    echo "## Diff (completo)"
  fi
  echo '```diff'
  echo "$diff_mostrado"
  echo '```'
  if [ -n "$ciclo_previo" ]; then
    echo
    echo "## Hallazgos anteriores y respuesta devkit-fix"
    hallazgos_previos=$(printf '%s\n' "$marcador_body" | sed -n '/<!-- devkit-findings -->/,/<!-- \/devkit-findings -->/p')
    if [ -n "$hallazgos_previos" ]; then
      echo "$hallazgos_previos"
    else
      echo "(el informe anterior no traía hallazgos)"
    fi
    if [ -n "$respuesta_fix" ]; then
      echo "$respuesta_fix"
    else
      echo "(sin respuesta devkit-fix todavía sobre ese informe)"
    fi
  fi
  echo
  echo "## Comprobaciones mecánicas"
  echo "$resultado_mecanico"
  if [ -n "$worktree" ]; then
    echo
    echo "Worktree: $worktree (bórralo con \`git worktree remove --force $worktree\` solo si no vas a usar review-publish.sh)."
  fi
  echo
  echo "## Banco de pruebas"
  banco_de_pruebas
}
exit 0
