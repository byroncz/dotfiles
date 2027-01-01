#!/usr/bin/env bash
# Publica la release `vX.Y.Z` de la versión que dice `devkit/VERSION`
# (DEVKIT-606). La llama `.github/workflows/publicar-etiqueta.yml` tras el merge
# que cambia ese archivo. Sin esa etiqueta, el instalador sin `--version` pide un
# tarball que no existe. GitHub crea la etiqueta al publicar la release.
#
# Uso: publicar-etiqueta.sh
#
# La etiqueta va sobre el último commit de la rama que tocó `devkit/VERSION`, no
# sobre su punta. Por eso necesita la historia completa (`fetch-depth: 0`).
#
# Las notas llevan la sección `## Cambios requeridos` del PR mergeado de ese
# commit y debajo la lista de cambios que genera GitHub desde la última release
# publicada (DEVKIT-608). Si no puede leer alguna de las dos cosas, publica igual
# y lo dice en la salida: la etiqueta no se retiene por unas notas.
#
# Sale con 0 si publicó o si `vX.Y.Z` ya está en `origin`. Sale con 1, sin
# publicar, si la versión no tiene la forma `X.Y.Z`, si no tiene etiqueta y no
# es mayor que todas las publicadas, o si no pudo leer `origin`. Si falla
# `gh release create`, sale con su código.
#
# El repo es `DEVKIT_WS` (por defecto, el de este script). `gh` es
# `DEVKIT_GH_BIN`.
set -u
cd "${DEVKIT_WS:-$(dirname "${BASH_SOURCE[0]}")/..}" || exit 1
GH="${DEVKIT_GH_BIN:-gh}"

avisar() { echo "publicar-etiqueta: $1"; }
morir() { avisar "$1" >&2; exit 1; }

# Mismo corte que `seccion` en devkit/scripts/task-document.sh: de su
# encabezado al siguiente `## `. El Markdown llega por stdin.
seccion() { # seccion "## Encabezado"
  awk -v enc="$1" '
    $0 == enc { activo=1; next }
    activo && /^## / { exit }
    activo { print }
  '
}

version=$(cat devkit/VERSION) || morir "no pude leer devkit/VERSION"
# De origin y no de las etiquetas locales, que pueden faltar o sobrar. Un fallo
# aquí no puede pasar por "no hay ninguna etiqueta".
refs=$(git ls-remote --tags origin) || morir "no pude leer las etiquetas de origin"
publicadas=$(sed -nE 's|^.*[[:space:]]refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$|\1|p' <<<"$refs")
ultima=$(sort -V <<<"$publicadas" | tail -n 1)

[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  morir "devkit/VERSION dice \"$version\", sin la forma X.Y.Z; la última publicada es ${ultima:-ninguna}"

if grep -qxF -- "$version" <<<"$publicadas"; then
  avisar "v$version ya publicada; no hay nada que hacer"
  exit 0
fi

[ "$(printf '%s\n' "$ultima" "$version" | sort -V | tail -n 1)" = "$version" ] ||
  morir "devkit/VERSION dice $version, sin etiqueta propia y menor que la última publicada, $ultima"

# --first-parent: si el cambio entró por un merge commit, es ese commit de la
# rama y no el de la rama lateral.
commit=$(git log -1 --first-parent --format=%H -- devkit/VERSION)
[ -n "$commit" ] || morir "ningún commit toca devkit/VERSION"

args=(release create "v$version" --target "$commit" --title "v$version" --generate-notes)

# La lista de cambios arranca en la última release y no en la última etiqueta:
# una etiqueta sin release (v2.0.0) no tiene notas, y sus cambios van en estas.
anterior=$("$GH" api 'repos/{owner}/{repo}/releases/latest' | jq -r '.tag_name // empty')
if [ -n "$anterior" ]; then
  args+=(--notes-start-tag "$anterior")
else
  avisar "no pude leer la última release; GitHub elige desde dónde arma la lista"
fi

notas=$(mktemp) || morir "no pude crear el archivo de notas"
trap 'rm -f "$notas"' EXIT
if ! prs=$("$GH" api "repos/{owner}/{repo}/commits/$commit/pulls"); then
  avisar "no pude leer el PR de $commit; publico solo con las notas generadas"
elif pr=$(jq -c 'map(select(.merged_at != null)) | first // empty' <<<"$prs") && [ -z "$pr" ]; then
  avisar "$commit no tiene un PR mergeado; publico solo con las notas generadas"
else
  numero=$(jq -r .number <<<"$pr")
  # Un cuerpo editado en la web trae CRLF, y el encabezado no coincidiría.
  requeridos=$(jq -r '.body // ""' <<<"$pr" | tr -d '\r' |
    seccion "## Cambios requeridos" | sed '/[^[:space:]]/,$!d')
  if [ -n "$requeridos" ]; then
    printf '## Cambios requeridos\n\n%s\n' "$requeridos" >"$notas"
    args+=(--notes-file "$notas")
    avisar "las notas llevan los «Cambios requeridos» del PR #$numero"
  else
    avisar "el PR #$numero no trae «## Cambios requeridos»; publico solo con las notas generadas"
  fi
fi

"$GH" "${args[@]}"
