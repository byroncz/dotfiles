#!/usr/bin/env bash
# CI de pull request del repo (DEVKIT-503). Es la única detección: quien
# necesite saber si el repo tiene CI la llama y no la copia.
#
# Uso:
#   ci-pr.sh hay [<rev>...]
#   ci-pr.sh dispara <archivo>
#   ci-pr.sh esperar <PR> <sha>
#   ci-pr.sh --test
#
# `hay` sale con 0 si algún `.yml` o `.yaml` de `.github/workflows/`, en alguna
# de las revisiones dadas (por defecto `origin/main` y `HEAD`), tiene
# `pull_request` como evento de `on:`, y con 1 si ninguno. Una revisión que no
# existe cuenta como sin workflows. Sale con 64 si el uso es incorrecto. El
# repo es `DEVKIT_WS` (por defecto `/workspace`).
#
# `dispara` (DEVKIT-594) aplica la misma detección a un workflow del disco: sale
# con 0 si tiene `pull_request` como evento, con 1 si no y con 64 si no se puede
# leer.
#
# `esperar` (DEVKIT-505) espera en una sola llamada a que terminen los checks
# del commit `<sha>` (completo, de 40 caracteres) del PR. No lee ningún check
# mientras el head del PR no sea `<sha>`: tras un push, GitHub tarda unos
# segundos en moverlo, y los checks serían los del commit anterior. Imprime una
# línea por check (`<nombre>: <resultado> <enlace>`) y, bajo cada fallido de
# Actions, el comando para leer su log. Sale con:
#   0    ninguno falló ni quedó pendiente y al menos uno pasó
#   1    alguno falló o se canceló
#   2    `gh` falló tres consultas seguidas (su error va a stderr)
#   64   uso incorrecto
#   124  sin respuesta: siguen pendientes tras `DEVKIT_CI_TIMEOUT` (1200 s), el
#        head no llegó a `<sha>` o no apareció ningún check tras
#        `DEVKIT_CI_GRACIA` (180 s), todos se saltaron, o `gh` falló al vencer
#        el tope sin haber leído ningún check
# Consulta cada `DEVKIT_CI_INTERVALO` segundos (30); la última pausa se recorta
# a lo que queda del tope. `gh` es `DEVKIT_GH_BIN`.
set -u
WS="${DEVKIT_WS:-/workspace}"
GH="${DEVKIT_GH_BIN:-gh}"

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

# dispara <archivo>: ver la cabecera.
dispara() {
  [ -f "$1" ] && [ -r "$1" ] || { echo "ci-pr.sh: no puedo leer $1" >&2; return 64; }
  disparado_por_pr <"$1"
}

# leer_head <PR> <errores>: imprime el `headRefOid` del PR. Sale con 1 si gh no
# respondió y deja su error en <errores>.
leer_head() {
  local salida
  salida=$("$GH" pr view "$1" --json headRefOid 2>"$2") || return 1
  jq -er '.headRefOid' <<<"$salida" 2>>"$2"
}

# leer_checks <PR> <errores>: imprime el arreglo JSON de checks del PR, `[]` si
# aún no hay ninguno. `gh pr checks` sale con 8 si hay pendientes y con 1 si
# alguno falló, así que manda lo que imprime y no su código.
leer_checks() {
  local salida
  salida=$("$GH" pr checks "$1" --json name,bucket,link 2>"$2")
  if jq -e 'type == "array"' <<<"$salida" >/dev/null 2>&1; then
    printf '%s\n' "$salida"
  elif grep -qi 'no checks reported' "$2"; then
    printf '[]\n'
  else
    return 1
  fi
}

# imprimir_checks <json>: ver `esperar` en la cabecera.
imprimir_checks() {
  local nombre bucket enlace
  while IFS=$'\t' read -r nombre bucket enlace; do
    printf '%s: %s %s\n' "$nombre" "$bucket" "$enlace"
    # Un check que no es de Actions no trae id de corrida: basta su enlace.
    if [ "$bucket" = fail ] && [[ $enlace =~ /actions/runs/([0-9]+) ]]; then
      printf '  gh run view %s --log-failed\n' "${BASH_REMATCH[1]}"
    fi
  done < <(jq -r '.[] | [.name, .bucket, .link] | @tsv' <<<"$1")
}

# dormir <intervalo> <quedan>: pausa de un intervalo, recortada a lo que queda
# del tope: la última consulta empieza en el tope y no después del corte externo
# de task-submit.sh.
dormir() {
  if [ "$2" -gt 0 ] && [ "$2" -lt "$1" ]; then sleep "$2"; else sleep "$1"; fi
}

# esperar <PR> <sha>: ver la cabecera.
esperar() {
  local pr=$1 sha=$2
  local intervalo=${DEVKIT_CI_INTERVALO:-30}
  local timeout=${DEVKIT_CI_TIMEOUT:-1200}
  local gracia=${DEVKIT_CI_GRACIA:-180}
  local inicio=$SECONDS fallos=0 head checks total pendientes rotos pasados
  local leidos="" # los últimos checks no vacíos del commit <sha>
  cd "$WS" || return 2 # gh deduce el repo del directorio actual
  errores=$(mktemp) || return 2 # sin `local`: el trap la lee al salir
  trap 'rm -f "$errores"' EXIT

  while :; do
    checks="" # vacío: aún no se sabe nada del commit <sha>
    if ! head=$(leer_head "$pr" "$errores") ||
      { [ "$head" = "$sha" ] && ! checks=$(leer_checks "$pr" "$errores"); }; then
      fallos=$((fallos + 1))
      if [ "$fallos" -ge 3 ]; then
        echo "ci-pr.sh: gh falló tres veces seguidas sobre el PR $pr:" >&2
        cat "$errores" >&2
        return 2
      fi
      if [ $((SECONDS - inicio)) -ge "$timeout" ]; then
        # Sin más tiempo: vale lo último que se leyó.
        if [ -n "$leidos" ]; then
          checks=$leidos
          break
        fi
        echo "ci-pr.sh: gh no respondió al vencer el tope de ${timeout}s sobre el PR $pr:" >&2
        cat "$errores" >&2
        return 124
      fi
      dormir "$intervalo" $((timeout - (SECONDS - inicio)))
      continue
    fi
    fallos=0

    if [ "$head" != "$sha" ]; then
      if [ $((SECONDS - inicio)) -ge "$gracia" ]; then
        echo "ci-pr.sh: el head del PR $pr es $head y no $sha tras ${gracia}s" >&2
        return 124
      fi
    else
      total=$(jq 'length' <<<"$checks")
      pendientes=$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")
      [ "$total" -eq 0 ] || leidos=$checks
      if [ "$total" -eq 0 ]; then
        if [ $((SECONDS - inicio)) -ge "$gracia" ]; then
          echo "ci-pr.sh: el PR $pr no tiene ningún check tras ${gracia}s" >&2
          return 124
        fi
      elif [ "$pendientes" -eq 0 ] || [ $((SECONDS - inicio)) -ge "$timeout" ]; then
        break
      fi
    fi
    dormir "$intervalo" $((timeout - (SECONDS - inicio)))
  done

  imprimir_checks "$checks"
  # Se cuenta sobre `checks`: tras recuperar `leidos`, el conteo del bucle es viejo.
  pendientes=$(jq '[.[] | select(.bucket == "pending")] | length' <<<"$checks")
  # Un bucket desconocido cuenta como fallo: nunca se da por verde.
  rotos=$(jq '[.[] | select(.bucket | IN("pass", "skipping", "pending") | not)] | length' <<<"$checks")
  pasados=$(jq '[.[] | select(.bucket == "pass")] | length' <<<"$checks")
  [ "$rotos" -eq 0 ] || return 1
  if [ "$pendientes" -gt 0 ]; then
    echo "ci-pr.sh: siguen $pendientes checks pendientes tras ${timeout}s" >&2
    return 124
  fi
  if [ "$pasados" -eq 0 ]; then
    echo "ci-pr.sh: todos los checks se saltaron: CI no verificó $sha" >&2
    return 124
  fi
  return 0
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

  # `dispara` mira un archivo del disco, comiteado o no.
  un_archivo() { bash "$yo" dispara "$1" >/dev/null 2>&1; echo $?; }
  printf 'on: pull_request\n' >"$tmp/si.yml"
  printf 'on: push\n' >"$tmp/no.yml"
  check "dispara: un workflow de pull_request" 0 "$(un_archivo "$tmp/si.yml")"
  check "dispara: un workflow de push" 1 "$(un_archivo "$tmp/no.yml")"
  check "dispara: un archivo que no existe" 64 "$(un_archivo "$tmp/nada.yml")"

  # Sin argumentos mira origin/main y HEAD; aquí HEAD es `sin`.
  g update-ref refs/remotes/origin/main con
  check "por defecto mira origin/main" 0 "$(salida)"
  g update-ref refs/remotes/origin/main sin
  g checkout -q con
  check "por defecto mira HEAD" 0 "$(salida)"

  check "sin subcomando es error de uso" 64 \
    "$(DEVKIT_WS="$repo" bash "$yo" >/dev/null 2>&1; echo $?)"
  check "esperar sin <sha> es error de uso" 64 \
    "$(DEVKIT_WS="$repo" bash "$yo" esperar 7 >/dev/null 2>&1; echo $?)"

  # --- esperar -----------------------------------------------------------------
  # El doble de `gh` contesta la llamada n de `pr view` con `$gh_dir/view.<n>`
  # y la de `pr checks` con `$gh_dir/checks.<n>`; agotadas, repite la última.
  # Como el `gh` real, sale con 8 si hay pendientes y con 1 si algo falló.
  local gh_dir="$tmp/gh" nuevo viejo actions otro tope="" gracia="" intervalo=""
  cat >"$tmp/gh-doble" <<'DOBLE'
#!/usr/bin/env bash
tipo=$2
n=$(($(cat "$GH_DIR/$tipo.n" 2>/dev/null || echo 0) + 1))
echo "$n" >"$GH_DIR/$tipo.n"
i=$n
while [ "$i" -gt 1 ] && [ ! -f "$GH_DIR/$tipo.$i" ]; do i=$((i - 1)); done
respuesta=$(cat "$GH_DIR/$tipo.$i")
case "$respuesta" in
  ERROR* | "no checks reported"*) echo "$respuesta" >&2; exit 1 ;;
esac
printf '%s\n' "$respuesta"
case "$respuesta" in
  *'"pending"'*) exit 8 ;;
  *'"fail"'* | *'"cancel"'*) exit 1 ;;
esac
DOBLE
  chmod +x "$tmp/gh-doble"
  nuevo='{"headRefOid":"bbbb"}'
  viejo='{"headRefOid":"aaaa"}'
  actions="https://github.com/o/r/actions/runs/111/job/5"
  otro="https://ci.example.com/build/9"
  fila() { # fila <nombre> <bucket> [<enlace>]
    printf '{"name":"%s","bucket":"%s","link":"%s"}' "$1" "$2" "${3:-$actions}"
  }
  guion() { # guion <view|checks> <respuesta>...: respuestas en orden
    local tipo=$1 n=0 r
    shift
    for r in "$@"; do
      n=$((n + 1))
      printf '%s\n' "$r" >"$gh_dir/$tipo.$n"
    done
  }
  nuevo_caso() { # contadores a cero y el head ya en <sha>
    rm -rf "$tmp/gh"
    mkdir -p "$gh_dir"
    guion view "$nuevo"
  }
  # correr <nombre> <código esperado>: deja stdout en $tmp/out y stderr en
  # $tmp/err. Los topes cortos se pasan en `tope` y `gracia`, y la pausa entre
  # consultas (1 s) en `intervalo`.
  correr() {
    DEVKIT_WS="$repo" DEVKIT_GH_BIN="$tmp/gh-doble" GH_DIR="$gh_dir" \
      DEVKIT_CI_INTERVALO="${intervalo:-1}" DEVKIT_CI_TIMEOUT="${tope:-30}" \
      DEVKIT_CI_GRACIA="${gracia:-30}" \
      bash "$yo" esperar 7 bbbb >"$tmp/out" 2>"$tmp/err"
    check "$1" "$2" "$?"
  }
  contiene() { # contiene <nombre> <out|err> <texto>
    check "$1" si "$(grep -qF -- "$3" "$tmp/$2" && echo si || echo no)"
  }
  lineas() { wc -l <"$tmp/out" | tr -d ' '; }
  llamadas() { cat "$gh_dir/$1.n" 2>/dev/null || echo 0; } # llamadas <view|checks>

  nuevo_caso
  guion checks "[$(fila lint pass),$(fila deploy skipping "$otro")]"
  correr "verde con un saltado" 0
  contiene "línea del que pasó" out "lint: pass $actions"
  contiene "línea del saltado" out "deploy: skipping $otro"
  check "verde sin comando de log" 2 "$(lineas)"

  nuevo_caso
  guion checks "[$(fila test fail),$(fila externo fail "$otro"),$(fila lint pass)]"
  correr "rojo" 1
  contiene "comando del log del fallido" out "gh run view 111 --log-failed"
  check "un fallido que no es de Actions no trae comando" 4 "$(lineas)"

  nuevo_caso
  guion checks "[$(fila test cancel),$(fila lint pass)]"
  correr "cancelado" 1

  nuevo_caso
  guion checks "[$(fila test pending)]" "[$(fila test pass)]"
  correr "pendiente que termina en verde" 0
  check "consultó hasta que terminó" 2 "$(llamadas checks)"

  nuevo_caso
  guion checks "[$(fila test fail),$(fila lint pending)]" \
    "[$(fila test fail),$(fila lint pass)]"
  correr "un fallido espera a los pendientes" 1
  contiene "reporta el resultado final de todos" out "lint: pass"

  nuevo_caso
  guion checks "[$(fila test pending)]"
  tope=2 correr "pendiente hasta el tope" 124
  contiene "el tope imprime el pendiente" out "test: pending"

  nuevo_caso
  guion checks "[$(fila test fail),$(fila lint pending)]"
  tope=2 correr "un fallido con pendientes en el tope" 1

  # Intervalo mayor que el tope: la pausa se recorta.
  local antes
  nuevo_caso
  guion checks "[$(fila test pending)]"
  antes=$SECONDS
  intervalo=20 tope=2 correr "intervalo mayor que el tope" 124
  check "no duerme más allá del tope" si \
    "$([ $((SECONDS - antes)) -lt 10 ] && echo si || echo no)"
  check "consulta una última vez al vencer el tope" 2 "$(llamadas checks)"

  nuevo_caso
  guion checks "[$(fila test pending)]" "ERROR: HTTP 502"
  antes=$SECONDS
  intervalo=20 tope=2 correr "gh falla al vencer el tope" 124
  check "tampoco tras un error duerme más allá del tope" si \
    "$([ $((SECONDS - antes)) -lt 10 ] && echo si || echo no)"
  contiene "imprime lo último que leyó" out "test: pending"
  contiene "y dice que seguían pendientes" err "siguen 1 checks pendientes"

  # Una lista vacía deja el conteo en cero: manda el de los checks recuperados.
  nuevo_caso
  guion checks "[$(fila test pass),$(fila lint pending)]" "[]" "ERROR: HTTP 502"
  tope=2 correr "gh falla en el tope tras una lectura vacía" 124
  check "llegó a la consulta que falla" 3 "$(llamadas checks)"
  contiene "recupera el pendiente" out "lint: pending"
  contiene "y lo cuenta" err "siguen 1 checks pendientes"

  nuevo_caso
  guion view "ERROR: sin red"
  intervalo=20 tope=1 correr "gh no respondió en todo el tope" 124
  contiene "lo explica" err "gh no respondió al vencer el tope"

  nuevo_caso
  guion checks "no checks reported on the 'x' branch"
  gracia=2 correr "sin checks" 124
  contiene "sin checks lo explica" err "no tiene ningún check"

  nuevo_caso
  guion checks "no checks reported on the 'x' branch" "[]" "[$(fila test pass)]"
  correr "checks que tardan en registrarse" 0

  nuevo_caso
  guion checks "[$(fila test skipping),$(fila lint skipping)]"
  correr "todos saltados" 124

  nuevo_caso
  guion view "$viejo" "$viejo" "$nuevo"
  guion checks "[$(fila test pass)]"
  correr "head que tarda en actualizarse" 0
  check "no lee checks del commit anterior" 1 "$(llamadas checks)"

  nuevo_caso
  guion view "$viejo"
  guion checks "[$(fila test pass)]"
  gracia=2 correr "head que nunca llega" 124
  check "nunca leyó los checks viejos" 0 "$(llamadas checks)"

  nuevo_caso
  guion view "ERROR: HTTP 502" "$nuevo"
  guion checks "ERROR: HTTP 502" "[$(fila test pass)]"
  correr "errores sueltos de gh no cortan la espera" 0

  nuevo_caso
  guion view "ERROR: sin red"
  correr "gh caído" 2
  contiene "gh caído deja su error en stderr" err "ERROR: sin red"
  check "gh caído corta a la tercera" 3 "$(llamadas view)"

  nuevo_caso
  guion checks "ERROR: HTTP 500"
  correr "solo pr checks caído" 2
  check "pr checks caído corta a la tercera" 3 "$(llamadas checks)"

  rm -rf "$tmp"
  return $fail
}

if [ "${1:-}" = "--test" ]; then
  run_tests
  exit $?
fi

uso() {
  echo "uso: ci-pr.sh hay [<rev>...] | ci-pr.sh dispara <archivo> | ci-pr.sh esperar <PR> <sha>" >&2
  exit 64
}

case "${1:-}" in
  hay) shift; hay "$@" ;;
  dispara) [ $# -eq 2 ] || uso; dispara "$2" ;;
  esperar) [ $# -eq 3 ] || uso; esperar "$2" "$3" ;;
  *) uso ;;
esac
