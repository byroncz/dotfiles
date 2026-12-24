#!/usr/bin/env bash
# CI de pull request del repo (DEVKIT-503). Es la única detección: quien
# necesite saber si el repo tiene CI la llama y no la copia.
#
# Uso:
#   ci-pr.sh hay [<rev>...]
#   ci-pr.sh --test
#
# `hay` sale con 0 si algún `.yml` o `.yaml` de `.github/workflows/`, en alguna
# de las revisiones dadas (por defecto `origin/main` y `HEAD`), tiene
# `pull_request` como evento de `on:`, y con 1 si ninguno. Una revisión que no
# existe cuenta como sin workflows. Sale con 64 si el uso es incorrecto. El
# repo es `DEVKIT_WS` (por defecto `/workspace`).
set -u
WS="${DEVKIT_WS:-/workspace}"

# disparado_por_pr: lee un workflow por stdin y sale con 0 si `pull_request` es
# uno de sus eventos: `on: pull_request`, las formas de lista o la clave
# `pull_request:` dentro de `on:`. Fuera de ese bloque no cuenta
# (`github.event.pull_request.merged`), y `pull_request_target` es otro evento:
# corre la versión de main y no prueba el código del PR.
disparado_por_pr() {
  awk '
    function es_evento(s) {
      sub(/(^|[[:space:]])#.*/, "", s)
      return s ~ /(^|[^A-Za-z0-9_.])pull_request([^A-Za-z0-9_.]|$)/
    }
    /^[[:space:]]*(#|$)/ { next }
    /^["\047]?on["\047]?[[:space:]]*:/ {
      en_on = 1; sangria = -1
      resto = $0; sub(/^[^:]*:/, "", resto)
      if (es_evento(resto)) hallado = 1
      next
    }
    en_on && /^[^[:space:]-]/ { en_on = 0 }  # otra clave de primer nivel
    en_on {
      # Solo el primer nivel del bloque: más adentro hay filtros, no eventos.
      n = match($0, /[^[:space:]]/)
      if (sangria < 0) sangria = n
      if (n == sangria && es_evento($0)) hallado = 1
    }
    END { exit !hallado }
  '
}

# hay [<rev>...]: ver la cabecera.
hay() {
  local rev f
  [ $# -gt 0 ] || set -- origin/main HEAD
  for rev in "$@"; do
    while IFS= read -r f; do
      case "$f" in *.yml|*.yaml) ;; *) continue ;; esac
      git -C "$WS" show "$rev:$f" 2>/dev/null | disparado_por_pr && return 0
    done < <(git -C "$WS" ls-tree --name-only "$rev" .github/workflows/ 2>/dev/null)
  done
  return 1
}

run_tests() {
  local fail=0 tmp repo yo
  yo="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
  tmp=$(mktemp -d) || return 1
  repo="$tmp/repo"

  check() {  # check <nombre> <esperado> <obtenido>
    if [ "$2" = "$3" ]; then
      printf 'ok   %s\n' "$1"
    else
      printf 'FAIL %s: esperado %s, obtenido %s\n' "$1" "$2" "$3"
      fail=1
    fi
  }
  g() { git -C "$repo" -c user.name=test -c user.email=test@example.com "$@"; }
  # commit [<archivo> <contenido>]: deja ese workflow como el único del repo, o
  # ninguno, y lo comitea.
  commit() {
    rm -rf "$repo/.github"
    if [ $# -gt 0 ]; then
      mkdir -p "$repo/.github/workflows"
      printf '%b' "$2" >"$repo/.github/workflows/$1"
    fi
    g add -A
    g commit -q --allow-empty --no-gpg-sign -m caso
  }
  salida() {  # salida [<rev>...]: el código de `hay` sobre el repo de prueba
    DEVKIT_WS="$repo" bash "$yo" hay "$@" >/dev/null 2>&1
    echo $?
  }
  caso() {  # caso <nombre> <esperado> <archivo> <contenido>
    commit "$3" "$4"
    check "$1" "$2" "$(salida HEAD)"
  }

  git init -q "$repo"

  commit
  check "sin .github/workflows/" 1 "$(salida HEAD)"
  caso "on: pull_request en una línea" 0 ci.yml 'on: pull_request\njobs: {}\n'
  caso "lista en una línea" 0 ci.yml 'on: [push, pull_request]\njobs: {}\n'
  caso "lista en bloque" 0 ci.yml 'on:\n  - push\n  - pull_request\njobs: {}\n'
  caso "lista en bloque sin sangría" 0 ci.yml 'on:\n- pull_request\njobs: {}\n'
  caso "clave del bloque on:" 0 ci.yaml 'on:\n  push:\n  pull_request:\n    branches: [main]\njobs: {}\n'
  caso "pull_request_target no cuenta" 1 ci.yml 'on:\n  pull_request_target:\n    types: [closed]\njobs: {}\n'
  caso "una mención fuera de on: no cuenta" 1 ci.yml \
    'on: push # pull_request\njobs:\n  a:\n    if: github.event.pull_request.merged\n'
  caso "un archivo que no es .yml ni .yaml no cuenta" 1 ci.txt 'on: pull_request\n'

  # Dos revisiones: `con` trae el workflow y `sin` no.
  commit ci.yml 'on: pull_request\n'
  g tag con
  commit
  g tag sin
  check "workflow solo en la primera revisión" 0 "$(salida con sin)"
  check "workflow solo en la segunda revisión" 0 "$(salida sin con)"
  check "workflow en ninguna de las dos" 1 "$(salida sin sin)"

  # Sin argumentos mira origin/main y HEAD; aquí HEAD es `sin`.
  g update-ref refs/remotes/origin/main con
  check "por defecto mira origin/main" 0 "$(salida)"
  g update-ref refs/remotes/origin/main sin
  g checkout -q con
  check "por defecto mira HEAD" 0 "$(salida)"

  check "sin subcomando es error de uso" 64 \
    "$(DEVKIT_WS="$repo" bash "$yo" >/dev/null 2>&1; echo $?)"

  rm -rf "$tmp"
  return $fail
}

if [ "${1:-}" = "--test" ]; then
  run_tests
  exit $?
fi

case "${1:-}" in
  hay) shift; hay "$@" ;;
  *) echo "uso: ci-pr.sh hay [<rev>...]" >&2; exit 64 ;;
esac
