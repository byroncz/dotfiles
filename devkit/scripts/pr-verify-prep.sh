#!/usr/bin/env bash
# Prepara la verificación de fin de ciclo de un PR (DEVKIT-656): decide si hay
# algo que verificar, deja un worktree suelto en el head y junta en un solo
# texto lo que el revisor necesita, para que no gaste turnos leyendo Notion y
# GitHub. No ejecuta nada del PR, no espera a CI y solo lee: no escribe en
# GitHub ni en Notion.
#
# Uso:
#   pr-verify-prep.sh <número de PR>
#
# Sale con 0 si hay qué verificar e imprime el material por stdout. En
# `${DEVKIT_VERIFY_WORKTREE_DIR:-/tmp}` deja el worktree `devkit-verify-<N>`,
# que reemplaza al de una corrida anterior, y el registro
# `devkit-verify-<N>.mutaciones`, vacío.
#
# Sale con 3, con el motivo en stderr y sin crear nada, si no hay qué
# verificar: el PR no está abierto o es borrador, su título no trae una Clave
# del proyecto, el último informe devkit-review no es `verdict=OK` sobre el
# head actual, o la card no está en `Lista para merge`. No mira si ya hay un
# veredicto para el head: así el humano puede relanzar a mano.
#
# Sale con 1 si GitHub, Notion o git no responden o si no puede leer `project`
# de `.devkit/devkit.toml`, y con 64 si el uso es incorrecto.
#
# El diff del material llega hasta DEVKIT_VERIFY_DIFF_LINEAS líneas (2000).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH="${DEVKIT_GH_BIN:-gh}"
WORKTREE_DIR="${DEVKIT_VERIFY_WORKTREE_DIR:-/tmp}"
DIFF_LINEAS="${DEVKIT_VERIFY_DIFF_LINEAS:-2000}"
[[ $DIFF_LINEAS =~ ^[0-9]+$ ]] || DIFF_LINEAS=2000

err() { printf 'pr-verify-prep: %s\n' "$*" >&2; }
nada() { err "$*; no hay qué verificar"; exit 3; }
fallo() { err "$*"; exit 1; }

# El número entra en la ruta que se borra: solo dígitos.
numero="${1:-}"
if ! [[ $numero =~ ^[0-9]+$ ]]; then
  echo "uso: pr-verify-prep.sh <número de PR>" >&2
  exit 64
fi

# --- La compuerta ------------------------------------------------------------
pr_json=$("$GH" pr view "$numero" --json title,state,isDraft,headRefOid,body,reviews,comments) \
  || fallo "gh pr view $numero no respondió"
estado_pr=$(jq -r '.state // ""' <<<"$pr_json") || fallo "gh pr view $numero no devolvió JSON"
[ "$estado_pr" = OPEN ] || nada "el PR $numero no está abierto (estado: ${estado_pr:-desconocido})"
[ "$(jq -r '.isDraft' <<<"$pr_json")" != true ] || nada "el PR $numero es un borrador"
titulo=$(jq -r '.title // ""' <<<"$pr_json")
head=$(jq -r '.headRefOid // ""' <<<"$pr_json")
[ -n "$head" ] || fallo "gh no dio el head del PR $numero"

codigo_proyecto=$(sed -n 's/^project[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" 2>/dev/null | head -1)
# Vacío, ninguna Clave coincide: sin esto todo PR saldría por `nada`.
[ -n "$codigo_proyecto" ] || fallo "no pude leer project de $WS/.devkit/devkit.toml"
clave=$(printf '%s\n' "$titulo" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p')
if [ -z "$clave" ] || [ "${clave%-*}" != "$codigo_proyecto" ] || [ "${clave##*-}" = 0 ]; then
  nada "el título del PR $numero no trae una Clave del proyecto"
fi

# El último informe y no el último OK: un CAMBIOS posterior lo anula.
informe=$(jq -r '
  [ .reviews[] | . as $r | ($r.body // "")
    | capture("<!-- devkit-review sha=(?<sha>[0-9a-f]+) verdict=(?<verdict>OK|CAMBIOS) -->")
    | . + {at: $r.submittedAt} ]
  | sort_by(.at) | last | if . == null then "" else "\(.sha) \(.verdict)" end
' <<<"$pr_json") || fallo "no pude leer los informes del PR $numero"
[ -n "$informe" ] || nada "el PR $numero no tiene ningún informe devkit-review"
[ "$informe" = "$head OK" ] \
  || nada "el último informe devkit-review (${informe#* } sobre ${informe%% *}) no es OK sobre el head actual $head"

card=$("$NOTION" card "$clave") || fallo "no pude leer $clave en Notion"
estado_card=$(jq -r '.estado // ""' <<<"$card") || fallo "Notion no devolvió la card $clave"
[ "$estado_card" = "Lista para merge" ] || nada "$clave está en \"$estado_card\" y no en \"Lista para merge\""
card_id=$(jq -r '.id // ""' <<<"$card")
titulo_card=$(jq -r '.titulo // ""' <<<"$card")

# --- Lecturas ----------------------------------------------------------------
# Todas antes de crear el worktree: un fallo a medias no deja nada.
contenido=$("$NOTION" contenido "$card_id") || fallo "no pude leer el contenido de $clave en Notion"
criterios=$("$NOTION" criterios "$card_id") || fallo "no pude leer los criterios de $clave en Notion"

tmp=$(mktemp -d) || fallo "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

# `gh pr checks` sale con 8 si hay pendientes y con 1 si alguno falló, así que
# manda lo que imprime y no su código.
checks=$("$GH" pr checks "$numero" --json name,bucket,link 2>"$tmp/error")
if ! jq -e 'type == "array"' <<<"$checks" >/dev/null 2>&1; then
  grep -qi 'no checks reported' "$tmp/error" || {
    cat "$tmp/error" >&2
    fallo "gh pr checks $numero no respondió"
  }
  checks='[]'
fi

git -C "$WS" fetch -q origin "pull/$numero/head" || fallo "no pude hacer git fetch del PR $numero"
git -C "$WS" fetch -q origin main || fallo "no pude hacer git fetch de origin/main"
# El head es el que dio GitHub y el informe aprobó, no FETCH_HEAD: otro fetch
# en el mismo repo puede reescribirlo.
git -C "$WS" cat-file -e "$head^{commit}" 2>/dev/null || fallo "el fetch del PR $numero no trajo el head $head"
archivos=$(git -C "$WS" -c core.quotePath=false diff --name-only "origin/main...$head") \
  || fallo "no pude listar los archivos del PR $numero"
git -C "$WS" diff --no-color --no-ext-diff "origin/main...$head" >"$tmp/diff" \
  || fallo "no pude sacar el diff del PR $numero"

# --- El worktree -------------------------------------------------------------
worktree="$WORKTREE_DIR/devkit-verify-$numero"
git -C "$WS" worktree remove --force "$worktree" 2>/dev/null
rm -rf "$worktree"
git -C "$WS" worktree prune 2>/dev/null
git -C "$WS" worktree add --detach "$worktree" "$head" >/dev/null 2>&1 \
  || fallo "no pude crear el worktree en $worktree"
: >"$worktree.mutaciones" || fallo "no pude vaciar $worktree.mutaciones"

# --- El material -------------------------------------------------------------
echo "## Card"
echo "Clave: $clave"
echo "Título: $titulo_card"
echo
echo "### Objetivo"
awk '/^## / { activo = ($0 == "## Objetivo"); next } activo { print }' <<<"$contenido"
echo
echo "### Criterios de aceptación"
if [ -n "$criterios" ]; then
  awk '{ printf "- CA%d: %s\n", NR, $0 }' <<<"$criterios"
else
  echo "(la card no tiene criterios de aceptación)"
fi

echo
echo "## PR #$numero"
echo "Título: $titulo"
echo "Head: $head"
echo
echo "### Cuerpo"
jq -r '.body // ""' <<<"$pr_json"
echo
echo "### Archivos"
sed 's/^/- /' <<<"$archivos"

echo
echo "## Informes devkit-review y respuestas devkit-fix"
jq -r '
  [ (.reviews[]
     | select((.body // "") | test("<!-- devkit-review sha=[0-9a-f]+ verdict=(OK|CAMBIOS) -->"))
     | {tipo: "Informe devkit-review", at: .submittedAt, body}),
    (.comments[]
     | select((.body // "") | test("<!-- devkit-fix sha=[0-9a-f]+ review=[0-9a-f]+( manual=1)?( merge=1)? -->"))
     | {tipo: "Respuesta devkit-fix", at: .createdAt, body}) ]
  | sort_by(.at)[]
  | "\n### \(.tipo) (\(.at))\n\(.body)"
' <<<"$pr_json"

# Los ids de todos los informes, no solo del último: cada hallazgo del ciclo se
# vuelve a comprobar. Se admite la fila de tabla, anterior a DEVKIT-261.
hallazgos=$(jq -r '
  [ .reviews[]
    | select((.body // "") | test("<!-- devkit-review sha=[0-9a-f]+ verdict=(OK|CAMBIOS) -->")) ]
  | sort_by(.submittedAt)[] | .body
' <<<"$pr_json" | awk '
  /^[[:space:]]*<!-- devkit-findings -->[[:space:]]*$/ { activo = 1; next }
  /^[[:space:]]*<!-- \/devkit-findings -->[[:space:]]*$/ { activo = 0 }
  activo && match($0, /^[[:space:]]*(\|[[:space:]]*)?H[0-9]+[[:space:]]*\|/) {
    id = substr($0, RSTART, RLENGTH)
    gsub(/[^H0-9]/, "", id)
    if (!visto[id]++) lista = lista (lista == "" ? "" : " ") id
  }
  END { print lista }
')
echo
echo "Hallazgos a rehacer: ${hallazgos:-ninguno}"

echo
echo "## Checks de CI del head"
if [ "$(jq 'length' <<<"$checks")" -eq 0 ]; then
  echo "(el PR no tiene ningún check)"
else
  jq -r '.[] | "- \(.name): \(.bucket)\(if .bucket == "pending" then " (sigue en curso)" else "" end) \(.link)"' <<<"$checks"
fi

echo
echo "## Worktree"
echo "$worktree"

echo
echo "## Diff"
# Cuatro comillas: una línea de contexto con ``` no cierra el bloque.
echo '````diff'
head -n "$DIFF_LINEAS" "$tmp/diff"
echo '````'
total=$(wc -l <"$tmp/diff")
if [ "$total" -gt "$DIFF_LINEAS" ]; then
  echo "(quedaron fuera $((total - DIFF_LINEAS)) líneas del diff: tope DEVKIT_VERIFY_DIFF_LINEAS=$DIFF_LINEAS; léelo entero en el worktree)"
fi
exit 0
