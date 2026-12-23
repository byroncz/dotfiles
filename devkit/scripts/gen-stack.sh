#!/bin/sh
# ---------------------------------------------------------------------------
#  devkit: tabla de la sección Stack del README, generada desde
#  devkit/scripts/stack.tsv, devkit/Dockerfile y devkit/proxy/Dockerfile. La
#  usa gen-readme.sh al armar el README completo.
#
#    gen-stack.sh          imprime la tabla Herramienta/Descripción/Versión
#    gen-stack.sh --test   autoprueba, sin tocar el README
# ---------------------------------------------------------------------------
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)"   # devkit/

# Lee el valor de un ARG del Dockerfile; falla si no existe o quedó vacío
# (un ARG renombrado no debe pasar desapercibido como versión en blanco,
# H2 DEVKIT-88).
arg_valor() {  # arg_valor <Dockerfile> <ARG>
  valor="$(sed -n "s/^ARG $2=\\(.*\\)/\\1/p" "$1" | head -1)"
  if [ -z "$valor" ]; then
    echo "gen-stack.sh: $1 no define ARG $2" >&2
    return 1
  fi
  printf '%s' "$valor"
}

# Versión de cada fila de stack.tsv, por id. Los ids sin versión propia
# fijada en este repo muestran `—`; sumar una fila con un id nuevo exige
# sumarlo aquí, o falla en vez de quedar en blanco. Cuando el nombre de la
# fila no deja claro a qué componente pertenece la versión (p. ej. "zsh +
# starship" o "rclone + Dropbox"), el valor lleva el nombre del componente
# delante, para no publicar un número sin decir de qué es (H6, DEVKIT-88).
version_de() {  # version_de <id> <Dockerfile> <proxy_dockerfile>
  case "$1" in
    debian)
      valor="$(arg_valor "$2" BASE_IMAGE)" || return 1
      case "$valor" in
        *:*) printf '%s' "$valor" ;;
        *) printf -- '—' ;;
      esac ;;
    tinyproxy)
      valor="$(sed -n 's/^FROM alpine:\(.*\)/\1/p' "$3" | head -1)"
      if [ -z "$valor" ]; then
        echo "gen-stack.sh: $3 no tiene un FROM alpine:<versión>" >&2
        return 1
      fi
      printf 'alpine %s' "$valor" ;;
    zsh)
      valor="$(arg_valor "$2" STARSHIP_VERSION)" || return 1
      printf 'starship %s' "$valor" ;;
    github)
      valor="$(arg_valor "$2" GH_VERSION)" || return 1
      printf 'gh %s' "$valor" ;;
    bws)
      valor="$(arg_valor "$2" BWS_VERSION)" || return 1
      printf 'bws %s' "$valor" ;;
    rclone)
      valor="$(arg_valor "$2" RCLONE_VERSION)" || return 1
      printf 'rclone %s' "$valor" ;;
    docker | claude | codex | git | notion | terminal)
      printf -- '—' ;;
    *)
      echo "gen-stack.sh: id de stack.tsv sin mapeo de versión en version_de: $1" >&2
      return 1 ;;
  esac
}

# Arma la tabla Herramienta/Descripción/Versión desde stack.tsv. Falla si
# alguna fila no puede resolver su versión (no imprime una tabla a medias sin
# avisar).
tabla() {  # tabla <stack.tsv> <Dockerfile> <proxy_dockerfile>
  echo "| Herramienta | Para qué se usa aquí | Versión |"
  echo "|---|---|---|"
  filas="$(mktemp)"
  awk -F ' \\| ' '/^[[:space:]]*#/ { next } /^[[:space:]]*$/ { next } { print $1 "\t" $2 "\t" $3 }' "$1" > "$filas"
  while IFS="$(printf '\t')" read -r id herramienta descripcion; do
    v="$(version_de "$id" "$2" "$3")" || { rm -f "$filas"; return 1; }
    printf '| %s | %s | %s |\n' "$herramienta" "$descripcion" "$v"
  done < "$filas"
  rm -f "$filas"
}

# --- Autoprueba --------------------------------------------------------------
if [ "${1:-}" = "--test" ]; then
  fail=0
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

  check() {  # check <nombre> <esperado> <obtenido>
    if [ "$2" = "$3" ]; then
      printf 'ok   %-45s %s\n' "$1" "$3"
    else
      printf 'FAIL %-45s esperado "%s", obtenido "%s"\n' "$1" "$2" "$3"
      fail=1
    fi
  }

  printf 'ARG GH_RENOMBRADO=4.5.6\nARG RCLONE_VERSION=7.8.9\nARG BWS_VERSION=1.0.0\nARG STARSHIP_VERSION=2.0.0\n' > "$tmp/Dockerfile-sin-arg"
  arg_valor "$tmp/Dockerfile-sin-arg" GH_VERSION >/dev/null 2>&1
  check "arg_valor falla si un ARG se renombró (H2b)" 1 "$?"

  printf 'ARG BASE_IMAGE=debian:trixie-slim\nARG GH_VERSION=4.5.6\nARG RCLONE_VERSION=7.8.9\nARG BWS_VERSION=1.0.0\nARG STARSHIP_VERSION=2.0.0\n' > "$tmp/Dockerfile-tabla"
  printf 'FROM alpine:3.22\n' > "$tmp/proxy-Dockerfile"
  printf 'docker | Docker | Sin versión propia.\ndebian | Debian | Base sin lenguaje.\ntinyproxy | tinyproxy | Proxy de salida.\nbws | bws | Gestiona secretos.\n' > "$tmp/stack.tsv"
  esperado='| Herramienta | Para qué se usa aquí | Versión |
|---|---|---|
| Docker | Sin versión propia. | — |
| Debian | Base sin lenguaje. | debian:trixie-slim |
| tinyproxy | Proxy de salida. | alpine 3.22 |
| bws | Gestiona secretos. | bws 1.0.0 |'
  check "tabla con versiones por id, con el componente delante (H6)" "$esperado" \
    "$(tabla "$tmp/stack.tsv" "$tmp/Dockerfile-tabla" "$tmp/proxy-Dockerfile")"

  printf 'algo-sin-mapeo | Algo | Descripción.\n' > "$tmp/stack-malo.tsv"
  tabla "$tmp/stack-malo.tsv" "$tmp/Dockerfile-tabla" "$tmp/proxy-Dockerfile" >/dev/null 2>&1
  check "tabla falla si un id no tiene mapeo de versión" 1 "$?"

  printf 'ARG BASE_IMAGE=debian\nARG GH_VERSION=4.5.6\nARG RCLONE_VERSION=7.8.9\nARG BWS_VERSION=1.0.0\nARG STARSHIP_VERSION=2.0.0\n' > "$tmp/Dockerfile-sin-tag"
  printf 'debian | Debian | Base sin lenguaje.\n' > "$tmp/stack-debian.tsv"
  esperado='| Herramienta | Para qué se usa aquí | Versión |
|---|---|---|
| Debian | Base sin lenguaje. | — |'
  check "BASE_IMAGE sin etiqueta muestra — en vez de un dato falso (H6)" "$esperado" \
    "$(tabla "$tmp/stack-debian.tsv" "$tmp/Dockerfile-sin-tag" "$tmp/proxy-Dockerfile")"

  exit $fail
fi

# --- Uso normal ---------------------------------------------------------------
case "${1:-}" in
  '' | --tabla) ;;
  *) echo "uso: gen-stack.sh [--tabla | --test]" >&2; exit 2 ;;
esac
STACK_TSV="${DEVKIT_GEN_STACK_TSV:-$HERE/scripts/stack.tsv}"
DOCKERFILE="${DEVKIT_GEN_STACK_DOCKERFILE:-$HERE/Dockerfile}"
PROXY_DOCKERFILE="${DEVKIT_GEN_STACK_PROXY_DOCKERFILE:-$HERE/proxy/Dockerfile}"

[ -f "$STACK_TSV" ] || { echo "gen-stack.sh: no existe $STACK_TSV" >&2; exit 2; }
[ -f "$DOCKERFILE" ] || { echo "gen-stack.sh: no existe $DOCKERFILE" >&2; exit 2; }
[ -f "$PROXY_DOCKERFILE" ] || { echo "gen-stack.sh: no existe $PROXY_DOCKERFILE" >&2; exit 2; }
tabla "$STACK_TSV" "$DOCKERFILE" "$PROXY_DOCKERFILE" || exit 2
