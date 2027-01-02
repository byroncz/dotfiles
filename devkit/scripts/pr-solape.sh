#!/usr/bin/env bash
# Qué PR abiertos de otras cards tocan los mismos archivos que la rama actual
# (DEVKIT-647) o que un PR dado (DEVKIT-658). Sin `--pr`, compara lo que la
# rama cambia respecto de `origin/main`, más lo que sigue sin comitear, con los
# archivos de cada PR abierto. Con `--pr <N>`, compara los archivos del PR `<N>`
# con los de los demás, sin mirar la rama ni el árbol de trabajo: es el modo de
# quien trabaja en un worktree sin rama.
#
# Uso: pr-solape.sh [--pr <número de PR>]
#
# Imprime una línea por coincidencia, `#<número de PR> <Clave> <archivo>`, y
# nada si no hay ninguna; en los dos casos sale con 0. La Clave sale del nombre
# de la rama del PR, sin consultar Notion; si la rama no trae una, va el nombre
# de la rama. Los borradores cuentan; el PR de la rama actual no, ni el PR `<N>`
# de `--pr`. Sale con 1, con el motivo en stderr y sin coincidencias, si fallan
# git, `gh` o `jq`, o si el PR `<N>` no está entre los abiertos.
#
# Hace una sola llamada a GitHub, que ve hasta 100 PR abiertos y los primeros
# 100 archivos de cada uno, los del PR `<N>` incluidos. El repo es `DEVKIT_WS`
# (por defecto `/workspace`) y `gh` es `DEVKIT_GH_BIN`.
set -u
WS="${DEVKIT_WS:-/workspace}"
GH="${DEVKIT_GH_BIN:-gh}"

fallar() {
  echo "pr-solape.sh: $*" >&2
  exit 1
}

pedido=
if [ "${1:-}" = --pr ]; then
  pedido="${2:-}"
  [[ $pedido =~ ^[1-9][0-9]*$ ]] || fallar "uso: pr-solape.sh [--pr <número de PR>]"
fi

# `gh` deduce el repo del directorio en el que corre.
cd "$WS" || fallar "no puedo entrar a $WS"
tmp=$(mktemp -d) || fallar "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

rama=
: >"$tmp/comiteados"
: >"$tmp/pendientes"
if [ -z "$pedido" ]; then
  rama=$(git branch --show-current) || fallar "$WS no es un repo de git"
  # `--no-renames`: un archivo movido cuenta con el nombre viejo y con el nuevo.
  # `-z`: sin él, git entrecomilla las rutas con tildes o espacios.
  git diff -z --name-only --no-renames origin/main...HEAD >"$tmp/comiteados" ||
    fallar "no pude comparar la rama con origin/main"
  git status -z --porcelain --no-renames --untracked-files=all >"$tmp/pendientes" ||
    fallar "no pude leer los cambios sin comitear"
fi

prs=$("$GH" pr list --state open --limit 100 --json number,headRefName,files) ||
  fallar "gh no pudo listar los PR abiertos"
# Sin los archivos del PR pedido no hay comparación: no es lo mismo que no
# coincidir.
if [ -n "$pedido" ]; then
  jq -e --argjson pr "$pedido" 'any(.[]; .number == $pr)' <<<"$prs" >/dev/null ||
    fallar "el PR $pedido no está entre los PR abiertos que respondió gh"
fi

# En `pendientes`, cada ruta va tras dos letras de estado y un espacio.
lineas=$(jq -r --arg rama "$rama" --argjson pr "${pedido:-null}" \
  --rawfile comiteados "$tmp/comiteados" --rawfile pendientes "$tmp/pendientes" '
  def rutas: split("\u0000") | map(select(. != ""));
  (if $pr == null
   then ($comiteados | rutas) + ($pendientes | rutas | map(.[3:]))
   else [.[] | select(.number == $pr) | .files[].path]
   end | map({(.): true}) | add // {}) as $mios
  | sort_by(.number)[]
  | select(if $pr == null then .headRefName != $rama else .number != $pr end)
  | .number as $numero
  | ([.headRefName | match("[A-Z][A-Z0-9]+-[0-9]+").string][0] // .headRefName) as $clave
  | .files[].path
  | select($mios[.])
  | "#\($numero) \($clave) \(.)"
' <<<"$prs") || fallar "gh devolvió algo que no pude leer"

[ -z "$lineas" ] || printf '%s\n' "$lineas"
