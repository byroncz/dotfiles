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
# Sus únicas llamadas a GitHub son `gh pr view` y `gh pr comment`.
# Sale con 0 si publicó, 1 si no publicó y 64 si faltan argumentos.
set -u
GH="${DEVKIT_GH_BIN:-gh}"

err() { printf 'pr-verify-publish: %s\n' "$*" >&2; }
rechazar() { err "$*; no publico"; exit 1; }

numero="${1:-}"
archivo="${2:-}"
if [ -z "$numero" ] || [ -z "$archivo" ]; then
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

pr=$("$GH" pr view "$numero" --json state,headRefOid) || rechazar "gh pr view $numero no respondió"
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

"$GH" pr comment --body-file "$texto" "$numero" >/dev/null || { err "gh pr comment falló sobre el PR $numero"; exit 1; }
echo "pr-verify-publish: PR $numero, veredicto publicado"
