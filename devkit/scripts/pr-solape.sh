#!/usr/bin/env bash
# Qué PR abiertos de otras cards tocan los mismos archivos que la rama actual
# (DEVKIT-647). Compara lo que la rama cambia respecto de `origin/main`, más lo
# que sigue sin comitear, con los archivos de cada PR abierto.
#
# Uso: pr-solape.sh
#
# Imprime una línea por coincidencia, `#<número de PR> <Clave> <archivo>`, y
# nada si no hay ninguna; en los dos casos sale con 0. La Clave sale del nombre
# de la rama del PR, sin consultar Notion; si la rama no trae una, va el nombre
# de la rama. Los borradores cuentan y el PR de la rama actual no. Sale con 1,
# con el motivo en stderr y sin coincidencias, si fallan git, `gh` o `jq`.
#
# Hace una sola llamada a GitHub, que ve hasta 100 PR abiertos y los primeros
# 100 archivos de cada uno. El repo es `DEVKIT_WS` (por defecto `/workspace`) y
# `gh` es `DEVKIT_GH_BIN`.
set -u
WS="${DEVKIT_WS:-/workspace}"
GH="${DEVKIT_GH_BIN:-gh}"

fallar() {
  echo "pr-solape.sh: $*" >&2
  exit 1
}

cd "$WS" || fallar "no puedo entrar a $WS"
tmp=$(mktemp -d) || fallar "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

rama=$(git branch --show-current) || fallar "$WS no es un repo de git"
# `--no-renames`: un archivo movido cuenta con el nombre viejo y con el nuevo.
# `-z`: sin él, git entrecomilla las rutas con tildes o espacios.
git diff -z --name-only --no-renames origin/main...HEAD >"$tmp/comiteados" ||
  fallar "no pude comparar la rama con origin/main"
git status -z --porcelain --no-renames --untracked-files=all >"$tmp/pendientes" ||
  fallar "no pude leer los cambios sin comitear"

prs=$("$GH" pr list --state open --limit 100 --json number,headRefName,files) ||
  fallar "gh no pudo listar los PR abiertos"

# En `pendientes`, cada ruta va tras dos letras de estado y un espacio.
lineas=$(jq -r --arg rama "$rama" \
  --rawfile comiteados "$tmp/comiteados" --rawfile pendientes "$tmp/pendientes" '
  def rutas: split("\u0000") | map(select(. != ""));
  (($comiteados | rutas) + ($pendientes | rutas | map(.[3:]))
    | map({(.): true}) | add // {}) as $mios
  | sort_by(.number)[]
  | select(.headRefName != $rama)
  | .number as $numero
  | ([.headRefName | match("[A-Z][A-Z0-9]+-[0-9]+").string][0] // .headRefName) as $clave
  | .files[].path
  | select($mios[.])
  | "#\($numero) \($clave) \(.)"
' <<<"$prs") || fallar "gh devolvió algo que no pude leer"

[ -z "$lineas" ] || printf '%s\n' "$lineas"
