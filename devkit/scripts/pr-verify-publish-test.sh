#!/usr/bin/env bash
# Autoprueba de `pr-verify-publish.sh` (DEVKIT-654). `gh` es un doble que anota
# cada llamada: el PR es un JSON en disco al que `pr comment` agrega el
# veredicto, así `watch.sh --decide` lee después lo mismo que leería de GitHub.
# Fija además la guarda de aprobación de watch.sh.
#
# Uso: pr-verify-publish-test.sh
set -u
aqui=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fallos=0

check() {  # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado %s, obtenido %s\n' "$1" "$2" "$3"
    fallos=1
  fi
}

# El doble va también en PATH como `gh`: una llamada que se salte DEVKIT_GH_BIN
# queda anotada igual.
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LLAMADAS"
case "$1 $2" in
  "pr view")
    [ -z "${GH_SIN_VIEW:-}" ] || exit 1
    jq . "$PR_JSON" ;;
  "pr comment")  # pr comment --body-file <archivo> <número>
    [ -z "${GH_SIN_COMMENT:-}" ] || exit 1
    jq --rawfile b "$4" --arg a "${GH_AUTOR:-bot}" \
      '.comments += [{author: {login: $a}, createdAt: "T09", body: $b}]' \
      "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$tmp/bin/gh"
export PR_JSON="$tmp/pr.json" LLAMADAS="$tmp/llamadas" TODAS="$tmp/todas"
: >"$TODAS"

H=aaaaaaa000000000000000000000000000000000   # head revisado
N=bbbbbbb000000000000000000000000000000000   # head nuevo, sin revisar
MARCA="<!-- devkit-verify sha=$H -->"

# preparar <head del PR> <veredicto del informe sobre H> [comentario humano]
preparar() {
  jq -n --arg head "$1" --arg v "$2" --arg h "$H" --arg humano "${3:-}" '{
    state: "OPEN", title: "fix(DEVKIT-9): algo", headRefOid: $head, mergeable: "MERGEABLE",
    reviews: [{author: {login: "bot"}, state: "COMMENTED", submittedAt: "T01",
               body: "<!-- devkit-review sha=\($h) verdict=\($v) -->"}],
    comments: ([{author: {login: "bot"}, createdAt: "T02", body: "<!-- devkit-doc sha=\($h) -->"}]
               + (if $humano == "" then [] else
                    [{author: {login: "humano"}, createdAt: "T03", body: $humano}] end))
  }' >"$PR_JSON"
}

# publicar <texto> [origen]: publica con `-` o, con `archivo`, desde un archivo.
publicar() {
  : >"$LLAMADAS"
  local origen=-
  if [ "${2:-}" = archivo ]; then
    origen="$tmp/veredicto.md"
    printf '%s' "$1" >"$origen"
  fi
  printf '%s' "$1" |
    PATH="$tmp/bin:$PATH" DEVKIT_GH_BIN="$tmp/bin/gh" \
      bash "$aqui/pr-verify-publish.sh" 7 "$origen" >"$tmp/salida" 2>"$tmp/error"
  local rc=$?
  cat "$LLAMADAS" >>"$TODAS"
  echo "$rc"
}
llamadas() { cut -d' ' -f1,2 "$LLAMADAS" | paste -sd, -; }
publicados() { jq '[.comments[] | select(.body | startswith("<!-- devkit-verify "))] | length' "$PR_JSON"; }
decidir() { DEVKIT_WATCH_BOT=bot timeout 30 bash "$aqui/watch.sh" --decide <"$PR_JSON"; }

veredicto="$MARCA
## Veredicto de fin de ciclo
Los criterios se cumplen. Queda a tu criterio aprobar el PR."

# --- Publica ------------------------------------------------------------------
for origen in - archivo; do
  preparar "$H" OK
  check "publica ($origen): sale con 0" 0 "$(publicar "$veredicto" "$origen")"
  check "publica ($origen): solo pr view y pr comment" "pr view,pr comment" "$(llamadas)"
  check "publica ($origen): el comentario es el texto recibido" "$veredicto" \
    "$(jq -r '.comments[-1].body' "$PR_JSON")"
done

# --- Rechaza ------------------------------------------------------------------
# rechaza <nombre> <texto> [llamadas esperadas]
rechaza() {
  check "rechaza $1: sale con 1" 1 "$(publicar "$2")"
  check "rechaza $1: no publica" 0 "$(publicados)"
  check "rechaza $1: llamadas" "${3:-pr view}" "$(llamadas)"
  check "rechaza $1: dice por qué en stderr" si "$([ -s "$tmp/error" ] && echo si || echo no)"
}

for estado in CLOSED MERGED; do
  preparar "$H" OK
  jq --arg e "$estado" '.state = $e' "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
  rechaza "PR $estado" "$veredicto"
done

preparar "$H" OK
rechaza "texto vacío" ""
rechaza "sin marcador" "## Veredicto"
rechaza "marcador en la segunda línea" "
$veredicto"
rechaza "marcador de otro head" "<!-- devkit-verify sha=$N -->"
rechaza "marcador con el head abreviado" "<!-- devkit-verify sha=${H:0:7} -->"
rechaza "marcador con texto detrás" "$MARCA listo"
rechaza "marcador con espacio delante" " $MARCA"
rechaza "marcador con fin de línea CRLF" "$MARCA"$'\r\n'"texto"
rechaza "segundo marcador en la primera línea" "$MARCA<!-- devkit-block sha=$H -->"
rechaza "otro devkit-verify" "$veredicto
$MARCA"
rechaza "un devkit-review citado" "$veredicto
El informe era \`<!-- devkit-review sha=$H verdict=OK -->\`."
rechaza "un devkit-fix citado" "$veredicto
<!-- devkit-fix sha=$H review=$H -->"
rechaza "un cierre /devkit- citado" "$veredicto
<!-- /devkit-fixes -->"

preparar "$H" OK
check "archivo que no existe: sale con 1" 1 "$(
  PATH="$tmp/bin:$PATH" DEVKIT_GH_BIN="$tmp/bin/gh" \
    bash "$aqui/pr-verify-publish.sh" 7 "$tmp/no-existe" >/dev/null 2>&1; echo $?)"
check "archivo que no existe: no publica" 0 "$(publicados)"
check "gh pr view falla: sale con 1" 1 "$(GH_SIN_VIEW=1 publicar "$veredicto")"
check "gh pr view falla: no intenta comentar" "pr view" "$(llamadas)"
check "gh pr comment falla: sale con 1" 1 "$(GH_SIN_COMMENT=1 publicar "$veredicto")"
check "gh pr comment falla: no reintenta por otra vía" "pr view,pr comment" "$(llamadas)"

check "ninguna llamada fuera de pr view y pr comment" "" "$(grep -vE '^pr (view|comment) ' "$TODAS")"

# --- El bucle no lo toma por un comentario humano -----------------------------
# decision_igual <nombre> <acción esperada> <head> <veredicto> [comentario humano]
decision_igual() {
  local nombre=$1 accion=$2 autor antes
  shift 2
  for autor in bot humano; do
    preparar "$@"
    antes=$(decidir)
    check "$nombre: sin el comentario, $accion" "$accion" "$(cut -f1 <<<"$antes")"
    check "$nombre, autor $autor: publica" 0 \
      "$(GH_AUTOR=$autor publicar "<!-- devkit-verify sha=$1 -->
Veredicto: aprobar.")"
    check "$nombre, autor $autor: misma decisión con el comentario" "$antes" "$(decidir)"
  done
}

decision_igual "informe OK a la espera de aprobación" nada "$H" OK
decision_igual "informe CAMBIOS a la espera de corrección" fix "$H" CAMBIOS
decision_igual "head nuevo sin revisar" revisar "$N" OK
decision_igual "informe OK con comentario humano posterior" fix-humano "$H" OK "revisa el nombre"

# Control: el mismo texto sin el marcador, de otro autor, sí cambia la
# decisión. Sin esto, las comparaciones de arriba pasarían aunque el
# comentario nunca llegara a `decide`.
preparar "$H" OK
jq '.comments += [{author: {login: "humano"}, createdAt: "T09", body: "Veredicto: aprobar."}]' \
  "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
check "control: sin marcador, el veredicto dispara fix-humano" fix-humano "$(decidir | cut -f1)"

# --- Guarda de aprobación -----------------------------------------------------
# Una aprobación de la cuenta máquina no cuenta. Si una card mueve la guarda o
# agrega otro sitio que lea APPROVED, que lo decida aquí a la vista.
aprobadas=$(grep -F '.state == "APPROVED"' "$aqui/watch.sh")
check "watch.sh: líneas con .state == \"APPROVED\"" 2 "$(grep -c . <<<"$aprobadas")"
check "watch.sh: de ellas, con .author.login != \$bot" 2 \
  "$(grep -cF '.author.login != $bot' <<<"$aprobadas")"

exit "$fallos"
