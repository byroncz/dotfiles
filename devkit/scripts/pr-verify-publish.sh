#!/usr/bin/env bash
# Publica el veredicto del revisor de fin de ciclo como comentario del PR
# (DEVKIT-654). Un comentario, nunca una review: aprobar sigue siendo del
# humano. No toca la card ni pide review.
#
# Uso:
#   pr-verify-publish.sh <número de PR> <archivo del veredicto>
#   pr-verify-publish.sh <número de PR> -
#
# `-` lee el veredicto de stdin.
#
# Solo publica si el PR está abierto y la primera línea es exactamente
# `<!-- devkit-verify sha=<head> -->`, con el head actual completo. Con ese
# marcador, `watch.sh` no lo toma por un comentario humano. El resto del texto
# no puede traer otro `<!-- devkit-` ni `<!-- /devkit-`: watch.sh reconoce los
# marcadores por el texto, no por el autor, y una revisión o una corrección
# citada en el veredicto contaría como una de verdad.
#
# El veredicto tampoco puede salir incompleto (DEVKIT-657). Debe traer:
#   - bajo `### Criterios de aceptación`, una fila
#     `| CA<k> | <Estado> | <cómo se comprobó> |` por cada criterio de la card
#     (`CA<k>` es la línea k de `notion.sh criterios`), con Estado
#     `Verificado`, `Falla`, `No verificado (permisos)` o
#     `No verificado (humano)`;
#   - bajo `### Hallazgos de pr-review`, una fila
#     `| H<n> | <Estado> | <cómo se comprobó> |` por cada id de los bloques
#     `devkit-findings` de los informes del PR, con Estado `Confirmado` o
#     `No reproducido`. Sin hallazgos, la sección no hace falta.
# Además, el registro de `pr-verify-correr.sh` debe tener al menos una línea
# del head actual con `cazada`, `no cazada` o `sin mutación`.
#
# La Clave sale del título del PR, y los criterios y los hallazgos se leen al
# publicar, no de un material preparado antes. Al final del comentario este
# script agrega dos secciones, y un veredicto que ya trae uno de esos
# encabezados se rechaza:
#   - `### Coincidencias con otros PR abiertos` (DEVKIT-658): una línea por cada
#     archivo del PR que toca también otro PR abierto, según
#     `pr-solape.sh --pr`, o `Ninguna.`. Si la comparación falla no publica: un
#     veredicto sin la sección se leería como «no hay coincidencias»;
#   - `### Mutación`, con cada línea del registro de ese head.
#
# Sus llamadas a GitHub son `gh pr view`, la de `pr-solape.sh` (`gh pr list`) y
# `gh pr comment`; de Notion solo lee la card y sus criterios. La comparación es
# `DEVKIT_SOLAPE_BIN` (por defecto, `pr-solape.sh` junto a este script).
# Sale con 0 si publicó, 1 si no publicó y 64 si faltan argumentos.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GH="${DEVKIT_GH_BIN:-gh}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
SOLAPE="${DEVKIT_SOLAPE_BIN:-$HERE/pr-solape.sh}"

err() { printf 'pr-verify-publish: %s\n' "$*" >&2; }
rechazar() { err "$*; no publico"; exit 1; }

numero="${1:-}"
archivo="${2:-}"
if ! [[ $numero =~ ^[0-9]+$ ]] || [ -z "$archivo" ]; then
  echo "uso: pr-verify-publish.sh <número de PR> <archivo del veredicto|->" >&2
  exit 64
fi

# Se publica la misma copia que se valida.
texto=$(mktemp) || exit 1
trap 'rm -f "$texto"' EXIT
if [ "$archivo" = - ]; then
  cat >"$texto"
else
  cat -- "$archivo" >"$texto" || rechazar "no pude leer $archivo"
fi

pr=$("$GH" pr view "$numero" --json state,headRefOid,title,reviews) || rechazar "gh pr view $numero no respondió"
estado=$(jq -r '.state // ""' <<<"$pr")
head=$(jq -r '.headRefOid // ""' <<<"$pr")
[ "$estado" = OPEN ] || rechazar "el PR $numero no está abierto (estado: ${estado:-desconocido})"
[ -n "$head" ] || rechazar "gh no dio el head del PR $numero"

esperada="<!-- devkit-verify sha=$head -->"
IFS= read -r primera <"$texto"
[ "$primera" = "$esperada" ] || rechazar "la primera línea debe ser exactamente \"$esperada\""
if tail -n +2 "$texto" | grep -qF -e '<!-- devkit-' -e '<!-- /devkit-'; then
  rechazar "el texto trae otro \"<!-- devkit-\" o \"<!-- /devkit-\" además del de la primera línea; quítalo o cítalo sin el \"<!--\""
fi
# seccion_propia <nombre> <patrón>: rechaza un veredicto que ya trae el
# encabezado de una sección que escribe este script.
seccion_propia() {
  if tr -d '\r' <"$texto" | grep -qE "^ {0,3}#{1,6}[[:space:]]+$2[[:space:]#]*\$"; then
    rechazar "el veredicto trae el encabezado \"### $1\"; quítalo, esa sección la escribe este script"
  fi
}
seccion_propia 'Mutación' 'Mutaci(ó|o)n'
seccion_propia 'Coincidencias con otros PR abiertos' 'Coincidencias con otros PR abiertos'

# --- Lo que el veredicto debe cubrir (DEVKIT-657) ----------------------------
titulo=$(jq -r '.title // ""' <<<"$pr")
# Las dos formas que reconoce `key_of` (watch.sh).
clave=$(sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p' <<<"$titulo")
[ -n "$clave" ] || rechazar "no pude deducir la Clave del título \"$titulo\""
card=$("$NOTION" card "$clave") || rechazar "no pude leer $clave en Notion"
card_id=$(jq -r '.id // ""' <<<"$card")
[ -n "$card_id" ] || rechazar "no pude leer $clave en Notion"
criterios=$("$NOTION" criterios "$card_id") || rechazar "no pude leer los criterios de $clave"
[ -n "$criterios" ] || rechazar "$clave no tiene criterios de aceptación en Notion"
ids_criterios=$(awk '{ print "CA" NR }' <<<"$criterios")

ids_hallazgos=$(jq -r '.reviews[]?.body // "" | select(test("<!-- devkit-review "))' <<<"$pr" | tr -d '\r' | awk '
  /<!-- devkit-findings -->/ { activo = 1 }
  activo && match($0, /^[[:space:]]*\|?[[:space:]]*H[0-9]+[[:space:]]*\|/) {
    id = substr($0, 1, RLENGTH)
    gsub(/[^H0-9]/, "", id)
    print id
  }
  /<!-- \/devkit-findings -->/ { activo = 0 }
' | sort -uV)

problemas=()

# revisar_tabla <sección> <estados separados por ;> <ids, uno por línea>
# Imprime una línea por cada tipo de defecto, con los ids que lo tienen.
revisar_tabla() {
  awk -v titulo="### $1" -v estados="$2" -v ids="${3//$'\n'/ }" '
    function recortar(t) { gsub(/^[[:space:]]+|[[:space:]]+$/, "", t); return t }
    function limpiar(t) { gsub(/[*`"]/, "", t); return recortar(t) }
    function avisar(que, lista) { if (lista != "") print que " en \"" titulo "\": " substr(lista, 3) }
    BEGIN {
      n = split(estados, e, ";")
      for (i = 1; i <= n; i++) valido[e[i]] = 1
    }
    { linea = $0; sub(/[[:space:]]+$/, "", linea) }
    linea == titulo { activo = 1; next }
    /^#+[[:space:]]/ { activo = 0 }
    activo && /^[[:space:]]*\|/ {
      # La `\|` de una celda no separa columnas (como en review-publish.sh).
      gsub(/\\\|/, "\001", linea)
      split(linea, celda, "|")
      id = limpiar(celda[2])
      hay[id] = 1
      if (!(limpiar(celda[3]) in valido)) malo[id] = 1
      else if (recortar(celda[4]) == "") vacio[id] = 1
    }
    END {
      n = split(ids, id_de, " ")
      for (i = 1; i <= n; i++) {
        id = id_de[i]
        if (!(id in hay)) sin_fila = sin_fila ", " id
        if (id in malo) fuera = fuera ", " id
        if (id in vacio) sin_como = sin_como ", " id
      }
      avisar("faltan filas", sin_fila)
      gsub(/;/, ", ", estados)
      avisar("Estado que no es " estados, fuera)
      avisar("tercera celda vacía", sin_como)
    }
  ' "$texto"
}

# exigir_filas <sección> <estados> <ids>: suma sus defectos a `problemas`. Si la
# revisión misma falla, no se publica.
exigir_filas() {
  local salida linea
  salida=$(revisar_tabla "$@") || rechazar "no pude revisar \"### $1\""
  while IFS= read -r linea; do
    [ -z "$linea" ] || problemas+=("$linea")
  done <<<"$salida"
}

exigir_filas 'Criterios de aceptación' \
  'Verificado;Falla;No verificado (permisos);No verificado (humano)' "$ids_criterios"
if [ -n "$ids_hallazgos" ]; then
  exigir_filas 'Hallazgos de pr-review' 'Confirmado;No reproducido' "$ids_hallazgos"
fi

# El registro que deja pr-verify-correr.sh: head, resultado, archivo y comando
# separados por tabulador.
registro="${DEVKIT_VERIFY_WORKTREE_DIR:-/tmp}/devkit-verify-$numero.mutaciones"
if ! awk -F'\t' -v head="$head" '
  $1 == head && ($2 == "cazada" || $2 == "no cazada" || $2 == "sin mutación") { hay = 1 }
  END { exit !hay }
' "$registro" 2>/dev/null; then
  problemas+=("no hay ninguna mutación del head $head en $registro. Córrela con $HERE/pr-verify-correr.sh $numero --mutar <archivo> -- <comando de la suite> (el guion de sed entra por stdin) o, si el PR no tiene qué mutar, con $HERE/pr-verify-correr.sh $numero --sin-mutacion \"<motivo>\"")
fi

if [ "${#problemas[@]}" -gt 0 ]; then
  for problema in "${problemas[@]}"; do err "$problema"; done
  rechazar "el veredicto está incompleto"
fi

# --- Las secciones del script -------------------------------------------------
# Todo dato ajeno (archivo, comando, motivo) va como código y sin `<!--`: uno
# que traiga un marcador no puede dejarlo en el comentario, que watch.sh leería
# como uno de verdad. Una celda de tabla escapa además la `|`.
codigo='
  def codigo:
    gsub("<!--"; "<! --") | . as $t
    | (([match("`+"; "g").length] | max // 0) + 1) as $n
    | ("`" * $n) as $cerca
    | if $n == 1 then "`\($t)`" else "\($cerca) \($t) \($cerca)" end;
  def celda: gsub("\\|"; "\\|") | codigo;
'

# Cada línea es `#<PR> <Clave> <archivo>`; solo el archivo puede traer espacios.
solape=$("$SOLAPE" --pr "$numero") || rechazar "no pude comparar los archivos del PR $numero con los de otros PR abiertos"
if [ -n "$solape" ]; then
  coincidencias=$(jq -Rr "$codigo"'
    capture("^(?<pr>[^ ]+) (?<clave>[^ ]+) (?<archivo>.*)$")
    | "- \(.pr) \(.clave) \(.archivo | codigo)"
  ' <<<"$solape") || rechazar "no pude escribir las coincidencias del PR $numero"
else
  coincidencias='Ninguna.'
fi
printf '\n\n### Coincidencias con otros PR abiertos\n\n%s\n' "$coincidencias" >>"$texto"

filas=$(jq -Rr --arg head "$head" "$codigo"'
  split("\t") | select(.[0] == $head)
  | (if .[1] == "no cazada" or .[1] == "sin mutación" then " **hallazgo**" else "" end) as $marca
  | "| \(.[1])\($marca) | \(.[2] // "-" | celda) | \(.[3:] | join(" ") | celda) |"
' "$registro") || rechazar "no pude leer $registro"
printf '\n### Mutación\n\n| Resultado | Archivo | Comando |\n|---|---|---|\n%s\n' "$filas" >>"$texto"

"$GH" pr comment --body-file "$texto" "$numero" >/dev/null || { err "gh pr comment falló sobre el PR $numero"; exit 1; }
echo "pr-verify-publish: PR $numero, veredicto publicado"
