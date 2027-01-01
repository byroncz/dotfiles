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
# Sale con 0 si publicó o si `vX.Y.Z` ya está en `origin`. Sale con 1, sin
# publicar, si la versión no tiene la forma `X.Y.Z`, si no tiene etiqueta y no
# es mayor que todas las publicadas, o si no pudo leer `origin`. Si falla `gh`,
# sale con su código.
#
# El repo es `DEVKIT_WS` (por defecto, el de este script). `gh` es
# `DEVKIT_GH_BIN`.
set -u
cd "${DEVKIT_WS:-$(dirname "${BASH_SOURCE[0]}")/..}" || exit 1
GH="${DEVKIT_GH_BIN:-gh}"

morir() { echo "publicar-etiqueta: $1" >&2; exit 1; }

version=$(cat devkit/VERSION) || morir "no pude leer devkit/VERSION"
# De origin y no de las etiquetas locales, que pueden faltar o sobrar. Un fallo
# aquí no puede pasar por "no hay ninguna etiqueta".
refs=$(git ls-remote --tags origin) || morir "no pude leer las etiquetas de origin"
publicadas=$(sed -nE 's|^.*[[:space:]]refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$|\1|p' <<<"$refs")
ultima=$(sort -V <<<"$publicadas" | tail -n 1)

[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  morir "devkit/VERSION dice \"$version\", sin la forma X.Y.Z; la última publicada es ${ultima:-ninguna}"

if grep -qxF -- "$version" <<<"$publicadas"; then
  echo "publicar-etiqueta: v$version ya publicada; no hay nada que hacer"
  exit 0
fi

[ "$(printf '%s\n' "$ultima" "$version" | sort -V | tail -n 1)" = "$version" ] ||
  morir "devkit/VERSION dice $version, sin etiqueta propia y menor que la última publicada, $ultima"

# --first-parent: si el cambio entró por un merge commit, es ese commit de la
# rama y no el de la rama lateral.
commit=$(git log -1 --first-parent --format=%H -- devkit/VERSION)
[ -n "$commit" ] || morir "ningún commit toca devkit/VERSION"

exec "$GH" release create "v$version" --target "$commit" --title "v$version" --generate-notes
