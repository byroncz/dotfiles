#!/usr/bin/env bash
# Autoprueba de `pr-verify-publish.sh` (DEVKIT-654, DEVKIT-657). `gh` es un doble
# que anota cada llamada: el PR es un JSON en disco al que `pr comment` agrega el
# veredicto, así `watch.sh --decide` lee después lo mismo que leería de GitHub.
# `notion.sh` es otro doble, que entrega la card y sus criterios, y `pr-solape.sh`
# otro, que entrega las coincidencias; un caso usa el de verdad. El registro de
# mutaciones se escribe a mano; un caso usa el de `pr-verify-correr.sh`.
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
  "pr list") cat "$LISTA_JSON" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$tmp/bin/gh"
export PR_JSON="$tmp/pr.json" LLAMADAS="$tmp/llamadas" TODAS="$tmp/todas"
: >"$TODAS"

# Doble de notion.sh: la card y, uno por línea, sus criterios.
cat >"$tmp/bin/notion.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LLAMADAS_NOTION"
case "$1" in
  card)
    [ -z "${NOTION_SIN_CARD:-}" ] || exit 1
    echo "{\"id\": \"pagina-9\", \"clave\": \"$2\"}" ;;
  criterios)
    [ -z "${NOTION_SIN_CRITERIOS:-}" ] || exit 1
    cat "$CRITERIOS_TXT" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$tmp/bin/notion.sh"
export LLAMADAS_NOTION="$tmp/llamadas-notion" CRITERIOS_TXT="$tmp/criterios.txt"
: >"$LLAMADAS_NOTION"
printf 'Publica el veredicto.\nRechaza lo incompleto.\n' >"$CRITERIOS_TXT"
# Doble de pr-solape.sh: anota sus argumentos y responde lo que traiga SOLAPE_TXT.
cat >"$tmp/bin/pr-solape.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LLAMADAS_SOLAPE"
if [ -n "${SOLAPE_CAIDO:-}" ]; then
  echo "#5 DEVKIT-5 a medias.sh"
  exit 1
fi
cat "$SOLAPE_TXT"
FIN
chmod +x "$tmp/bin/pr-solape.sh"
export LLAMADAS_SOLAPE="$tmp/llamadas-solape" SOLAPE_TXT="$tmp/solape.txt"
: >"$LLAMADAS_SOLAPE"
: >"$SOLAPE_TXT"
export DEVKIT_VERIFY_WORKTREE_DIR="$tmp"
registro="$tmp/devkit-verify-7.mutaciones"

H=aaaaaaa000000000000000000000000000000000   # head revisado
N=bbbbbbb000000000000000000000000000000000   # head nuevo, sin revisar
MARCA="<!-- devkit-verify sha=$H -->"

# anotar <head> <resultado> <archivo> <comando>: una línea del registro.
anotar() { printf '%s\t%s\t%s\t%s\n' "$@" >>"$registro"; }
anotar "$H" cazada x.sh "bash x-test.sh"
anotar "$N" cazada x.sh "bash x-test.sh"

# preparar <head del PR> <veredicto del informe sobre H> [comentario humano]
# Los informes traen H1 (fila normalizada) y H2 (fila de tabla completa); H9 va
# en una review sin marcador y no cuenta.
preparar() {
  jq -n --arg head "$1" --arg v "$2" --arg h "$H" --arg humano "${3:-}" '
    def hallazgos($filas): "\n<!-- devkit-findings -->\n\($filas)\n<!-- /devkit-findings -->";
    {
    state: "OPEN", title: "fix(DEVKIT-9): algo", headRefOid: $head, mergeable: "MERGEABLE",
    reviews: [
      {author: {login: "bot"}, state: "COMMENTED", submittedAt: "T00",
       body: ("<!-- devkit-review sha=0000000 verdict=CAMBIOS -->"
              + hallazgos("| H2 | media | x.sh:2 | qué | cómo |"))},
      {author: {login: "bot"}, state: "COMMENTED", submittedAt: "T01",
       body: ("<!-- devkit-review sha=\($h) verdict=\($v) -->"
              + hallazgos("H1 | baja | x.sh:1 | qué | cómo"))},
      {author: {login: "bot"}, state: "COMMENTED", submittedAt: "T01",
       body: hallazgos("H9 | alta | x.sh:1 | qué | cómo")}],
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
    PATH="$tmp/bin:$PATH" DEVKIT_GH_BIN="$tmp/bin/gh" DEVKIT_NOTION_BIN="$tmp/bin/notion.sh" \
      DEVKIT_SOLAPE_BIN="${SOLAPE_BIN:-$tmp/bin/pr-solape.sh}" \
      bash "$aqui/pr-verify-publish.sh" 7 "$origen" >"$tmp/salida" 2>"$tmp/error"
  local rc=$?
  cat "$LLAMADAS" >>"$TODAS"
  echo "$rc"
}
llamadas() { cut -d' ' -f1,2 "$LLAMADAS" | paste -sd, -; }
publicados() { jq '[.comments[] | select(.body | startswith("<!-- devkit-verify "))] | length' "$PR_JSON"; }
decidir() { DEVKIT_WATCH_BOT=bot timeout 30 bash "$aqui/watch.sh" --decide <"$PR_JSON"; }
ultima() { tail -n 1 <<<"$(jq -r '.comments[-1].body' "$PR_JSON")"; }  # última línea publicada

# veredicto_de <head>: un veredicto completo para ese head.
veredicto_de() {
  cat <<FIN
<!-- devkit-verify sha=$1 -->
## Veredicto de fin de ciclo
Los criterios se cumplen. Queda a tu criterio aprobar el PR.

### Criterios de aceptación
| Criterio | Estado | Cómo se comprobó |
|---|---|---|
| CA1 | Verificado | corrí la suite |
| CA2 | No verificado (humano) | pide el host |

### Hallazgos de pr-review
| Hallazgo | Estado | Cómo se comprobó |
|---|---|---|
| H1 | Confirmado | leí x.sh |
| H2 | No reproducido | \`a \\| b\` sale con 0 |
FIN
}
veredicto=$(veredicto_de "$H")
seccion='

### Coincidencias con otros PR abiertos

Ninguna.

### Mutación

| Resultado | Archivo | Comando |
|---|---|---|
| cazada | `x.sh` | `bash x-test.sh` |'

# --- Publica ------------------------------------------------------------------
for origen in - archivo; do
  preparar "$H" OK
  check "publica ($origen): sale con 0" 0 "$(publicar "$veredicto" "$origen")"
  check "publica ($origen): solo pr view y pr comment" "pr view,pr comment" "$(llamadas)"
  check "publica ($origen): el comentario es el texto recibido y la sección Mutación" \
    "$veredicto$seccion" "$(jq -r '.comments[-1].body' "$PR_JSON")"
done

# La plantilla que enseña la skill pasa este script (DEVKIT-659): si uno cambia
# de formato y el otro no, el revisor no podría publicar. La plantilla trae una
# fila por tabla, así que aquí hay un criterio y un hallazgo (H1).
plantilla=$(awk "/<<'VEREDICTO'\$/ { f = 1; next } /^ *VEREDICTO\$/ { f = 0 } f" \
  "$aqui/../agents/skills/pr-verify/SKILL.md" | sed 's/^   //')
preparar "$H" OK
jq '.reviews |= map(select(.submittedAt == "T01"))' "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
head -n 1 "$CRITERIOS_TXT" >"$tmp/criterios-uno.txt"
check "plantilla de la skill: publica" 0 \
  "$(CRITERIOS_TXT="$tmp/criterios-uno.txt" publicar "${plantilla/<head>/$H}")"

dice() {  # dice <nombre> <texto que debe estar en stderr>
  check "$1: stderr nombra \"$2\"" si "$(grep -qF -- "$2" "$tmp/error" && echo si || echo no)"
}
cambiar() { printf '%s\n' "${veredicto/"$1"/"$2"}"; }  # cambiar <fila> <otra>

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
# La primera línea. Cada caso es el veredicto completo con solo esa línea
# cambiada: un texto mínimo lo rechazaría igual la regla de completitud.
# primera_mala <nombre> <texto>
primera_mala() {
  rechaza "$1" "$2"
  dice "$1" 'la primera línea debe ser exactamente'
}
primera_mala "texto vacío" ""
primera_mala "sin marcador" "$(cambiar "$MARCA" "## Veredicto")"
primera_mala "marcador en la segunda línea" "
$veredicto"
primera_mala "marcador de otro head" "$(veredicto_de "$N")"
primera_mala "marcador con el head abreviado" "$(veredicto_de "${H:0:7}")"
primera_mala "marcador con texto detrás" "$(cambiar "$MARCA" "$MARCA listo")"
primera_mala "marcador con espacio delante" " $veredicto"
primera_mala "marcador con fin de línea CRLF" "$(cambiar "$MARCA" "$MARCA"$'\r')"
primera_mala "segundo marcador en la primera línea" \
  "$(cambiar "$MARCA" "$MARCA<!-- devkit-block sha=$H -->")"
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

# --- Veredicto incompleto (DEVKIT-657) ----------------------------------------
# incompleto <nombre> <texto> <parte del mensaje>...
incompleto() {
  local nombre=$1 texto=$2 parte
  shift 2
  rechaza "$nombre" "$texto"
  for parte in "$@"; do dice "$nombre" "$parte"; done
}
sin() { grep -v "^| $1 " <<<"$veredicto"; }          # sin <id>
fila_ca1='| CA1 | Verificado | corrí la suite |'
fila_h1='| H1 | Confirmado | leí x.sh |'

preparar "$H" OK
incompleto "falta una fila de criterio" "$(sin CA2)" 'faltan filas en "### Criterios de aceptación": CA2'
incompleto "faltan las dos" "$(sin 'CA[12]')" ': CA1, CA2'
incompleto "Estado fuera de la lista" "$(cambiar "$fila_ca1" '| CA1 | Verificado (lectura) | x |')" \
  'Estado que no es Verificado, Falla, No verificado (permisos), No verificado (humano)' ': CA1'
incompleto "criterio sin cómo" "$(cambiar "$fila_ca1" '| CA1 | Verificado | |')" \
  'tercera celda vacía en "### Criterios de aceptación": CA1'
incompleto "criterio sin tercera celda" "$(cambiar "$fila_ca1" '| CA1 | Verificado |')" 'tercera celda vacía'
incompleto "fila fuera de su sección" "$(sin CA1)
### Otra cosa
$fila_ca1" ': CA1'
incompleto "sin la sección de criterios" "$(cambiar '### Criterios de aceptación' '### Criterios')" ': CA1, CA2'
incompleto "falta un hallazgo de un informe anterior" "$(sin H2)" \
  'faltan filas en "### Hallazgos de pr-review": H2'
incompleto "falta el hallazgo del último informe" "$(sin H1)" ': H1'
incompleto "hallazgo con Estado de criterio" "$(cambiar "$fila_h1" '| H1 | Verificado | x |')" \
  'Estado que no es Confirmado, No reproducido' ': H1'
incompleto "hallazgo sin cómo" "$(cambiar "$fila_h1" '| H1 | Confirmado |   |')" \
  'tercera celda vacía en "### Hallazgos de pr-review": H1'
check "H9, de una review sin marcador, no se pide" no "$(grep -q H9 "$tmp/error" && echo si || echo no)"
incompleto "varios defectos a la vez" "$(sin 'CA2\|^| H1')" ': CA2' ': H1'

for estado in 'Verificado' 'Falla' 'No verificado (permisos)' 'No verificado (humano)'; do
  preparar "$H" OK
  check "criterio con Estado $estado: publica" 0 \
    "$(publicar "$(cambiar "$fila_ca1" "| CA1 | **$estado** | \`x \\| y\` |")")"
done
preparar "$H" OK
jq '.reviews |= map(.body |= sub("\n<!-- devkit-findings -->.*"; ""; "m"))' \
  "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
check "PR sin hallazgos: no exige la sección" 0 \
  "$(publicar "$(sed '/^### Hallazgos/,$d' <<<"$veredicto")")"

# La sección Mutación es del script.
preparar "$H" OK
for encabezado in '### Mutación' '## Mutación' '### Mutación ' '### Mutacion'; do
  incompleto "veredicto con \"$encabezado\"" "$veredicto

$encabezado
| cazada | x | y |" 'la escribe este script'
done

# De dónde salen los criterios.
preparar "$H" OK
: >"$LLAMADAS_NOTION"
check "veredicto completo: publica" 0 "$(publicar "$veredicto")"
check "a Notion le pide la card y sus criterios" "card DEVKIT-9,criterios pagina-9" \
  "$(paste -sd, "$LLAMADAS_NOTION")"
preparar "$H" OK
check "notion.sh card falla: sale con 1" 1 "$(NOTION_SIN_CARD=1 publicar "$veredicto")"
check "notion.sh criterios falla: sale con 1" 1 "$(NOTION_SIN_CRITERIOS=1 publicar "$veredicto")"
cp "$CRITERIOS_TXT" "$tmp/criterios.bak"
: >"$CRITERIOS_TXT"
incompleto "card sin criterios" "$veredicto" 'no tiene criterios'
cp "$tmp/criterios.bak" "$CRITERIOS_TXT"
printf 'Un tercero.\n' >>"$CRITERIOS_TXT"
incompleto "un criterio agregado después de preparar" "$veredicto" ': CA3'
cp "$tmp/criterios.bak" "$CRITERIOS_TXT"
jq '.title = "algo sin clave"' "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
incompleto "título sin Clave" "$veredicto" 'no pude deducir la Clave'

# --- Mutación -----------------------------------------------------------------
preparar "$H" OK
rm "$registro"
incompleto "sin registro" "$veredicto" "pr-verify-correr.sh 7 --mutar" '--sin-mutacion'
anotar "$N" cazada x.sh "bash x-test.sh"
incompleto "solo mutaciones de otro head" "$veredicto" 'pr-verify-correr.sh'
for resultado in 'línea base falla' 'no aplica' 'tope'; do
  anotar "$H" "$resultado" x.sh "bash x-test.sh"
done
incompleto "ninguna mutación aplicada" "$veredicto" 'pr-verify-correr.sh'

anotar "$H" "no cazada" y.sh "bash y-test.sh"
check "no cazada: publica" 0 "$(publicar "$veredicto")"
check "la tabla trae cada línea del head, y solo de él" "$veredicto

### Coincidencias con otros PR abiertos

Ninguna.

### Mutación

| Resultado | Archivo | Comando |
|---|---|---|
| línea base falla | \`x.sh\` | \`bash x-test.sh\` |
| no aplica | \`x.sh\` | \`bash x-test.sh\` |
| tope | \`x.sh\` | \`bash x-test.sh\` |
| no cazada **hallazgo** | \`y.sh\` | \`bash y-test.sh\` |" "$(jq -r '.comments[-1].body' "$PR_JSON")"

preparar "$H" OK
: >"$registro"
anotar "$H" "sin mutación" - "solo cambia prosa"
check "sin mutación: publica" 0 "$(publicar "$veredicto")"
check "sin mutación: sale como hallazgo con su motivo" \
  '| sin mutación **hallazgo** | `-` | `solo cambia prosa` |' \
  "$(ultima)"

preparar "$H" OK
: >"$registro"
anotar "$H" cazada x.sh 'grep -F "<!-- devkit-block sha=" a.md | grep `id`'
check "comando con marcador, barra y comillas invertidas: publica" 0 "$(publicar "$veredicto")"
check "comando: queda como código, sin marcador y sin partir la celda" \
  '| cazada | `x.sh` | `` grep -F "<! -- devkit-block sha=" a.md \| grep `id` `` |' \
  "$(ultima)"

# El registro que escribe pr-verify-correr.sh es el que lee este script.
wt="$tmp/devkit-verify-7"
: >"$registro"
git init -q "$wt" && git -C "$wt" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
real=$(git -C "$wt" rev-parse HEAD)
bash "$aqui/pr-verify-correr.sh" 7 --sin-mutacion "no hay código" >/dev/null 2>&1
preparar "$real" OK
check "registro de pr-verify-correr.sh: publica" 0 "$(publicar "$(veredicto_de "$real")")"
check "registro de pr-verify-correr.sh: la fila" \
  '| sin mutación **hallazgo** | `-` | `no hay código` |' \
  "$(ultima)"
rm -rf "$wt"

: >"$registro"
anotar "$H" cazada x.sh "bash x-test.sh"
anotar "$N" cazada x.sh "bash x-test.sh"

# --- Coincidencias con otros PR abiertos (DEVKIT-658) -------------------------
# coincidencias: las líneas de la sección en el último comentario.
coincidencias() {
  jq -r '.comments[-1].body' "$PR_JSON" |
    awk '/^### / { activo = ($0 == "### Coincidencias con otros PR abiertos"); next }
         activo && NF'
}

preparar "$H" OK
: >"$LLAMADAS_SOLAPE"
printf '%s\n' "#8 DEVKIT-2 x.sh" "#12 devkit/template-1.2.0 dir/guía nueva.md" >"$SOLAPE_TXT"
check "con coincidencias: publica" 0 "$(publicar "$veredicto")"
check "con coincidencias: compara el PR publicado" "--pr 7" "$(cat "$LLAMADAS_SOLAPE")"
check "con coincidencias: una línea por cada una" \
  '- #8 DEVKIT-2 `x.sh`
- #12 devkit/template-1.2.0 `dir/guía nueva.md`' "$(coincidencias)"
check "con coincidencias: la tabla de mutación sigue al final" \
  '| cazada | `x.sh` | `bash x-test.sh` |' "$(ultima)"

preparar "$H" OK
printf '%s\n' "#8 DEVKIT-2 <!-- devkit-block sha=$H -->.md" >"$SOLAPE_TXT"
check "archivo con marcador: publica" 0 "$(publicar "$veredicto")"
check "archivo con marcador: queda como código y sin marcador" \
  "- #8 DEVKIT-2 \`<! -- devkit-block sha=$H -->.md\`" "$(coincidencias)"

: >"$SOLAPE_TXT"
preparar "$H" OK
check "sin coincidencias: publica" 0 "$(publicar "$veredicto")"
check "sin coincidencias: dice Ninguna." "Ninguna." "$(coincidencias)"

preparar "$H" OK
check "comparación fallando: sale con 1" 1 "$(SOLAPE_CAIDO=1 publicar "$veredicto")"
check "comparación fallando: no publica" 0 "$(publicados)"
check "comparación fallando: no intenta comentar" "pr view" "$(llamadas)"
dice "comparación fallando" "no pude comparar los archivos del PR 7"

for encabezado in '### Coincidencias con otros PR abiertos' '## Coincidencias con otros PR abiertos '; do
  incompleto "veredicto con \"$encabezado\"" "$veredicto

$encabezado
Ninguna." 'la escribe este script'
done

# Con el pr-solape.sh de verdad: la interfaz entre los dos scripts.
export LISTA_JSON="$tmp/lista.json"
jq -n '[{number: 7, headRefName: "fix/DEVKIT-9-algo", files: [{path: "x.sh"}]},
        {number: 8, headRefName: "feat/DEVKIT-2-otra", files: [{path: "x.sh"}, {path: "y.sh"}]}]' \
  >"$LISTA_JSON"
preparar "$H" OK
check "con pr-solape.sh: publica" 0 "$(
  SOLAPE_BIN="$aqui/pr-solape.sh" DEVKIT_WS="$tmp" publicar "$veredicto")"
check "con pr-solape.sh: las llamadas a gh" "pr view,pr list,pr comment" "$(llamadas)"
check "con pr-solape.sh: la coincidencia" '- #8 DEVKIT-2 `x.sh`' "$(coincidencias)"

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
      "$(GH_AUTOR=$autor publicar "$(veredicto_de "$1")")"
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
