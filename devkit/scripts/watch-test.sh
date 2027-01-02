#!/usr/bin/env bash
# Prueba de watch.sh sin tocar GitHub ni gastar cuota. Bloques: la tabla de
# decisión, donde cada caso es un PR sintético (head, reviews, comments) y la
# acción que se espera de `watch.sh --decide`; el relanzamiento por cuota
# agotada, con logs falsos y un doble de `claude`; las alarmas; y el ciclo
# OK -> documentar -> merge -> cerrar con task-close.sh y task-block.sh reales
# contra dobles de `gh` y de notion.sh (DEVKIT-55). Sale con 1 si algún caso
# falla.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/watch.sh"
export DEVKIT_WATCH_BOT="${DEVKIT_WATCH_BOT:-bot}"
export DEVKIT_WATCH_MAX_CYCLES="${DEVKIT_WATCH_MAX_CYCLES:-3}"
BOT="$DEVKIT_WATCH_BOT"
fail=0

# La prueba no escribe en /run/devkit ni en /workspace: los dos directorios que
# usa watch.sh salen a un temporal propio, así corre también fuera del
# contenedor.
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export DEVKIT_RUN_DIR="$TMP/run" DEVKIT_WS="$TMP"
# Ningún caso depende de los `claude -p` que haya en la máquina (DEVKIT-639): un
# `ps` propio, primero en el PATH, esconde de los listados (`-e`) los que no
# nacieron de esta corrida. Son de la corrida los que llevan $TMP en la ruta.
# Para que CI compruebe el filtro en toda la suite, cada listado trae además un
# ajeno fijo (99990) antes de filtrar: el caso que lo vea, falla.
PS_DIR="$TMP/ps-prueba"
mkdir -p "$PS_DIR"
{
  printf '#!/usr/bin/env bash\nreal=${PS_REAL_PRUEBA:-%q}\nraiz=%q\n' "$(command -v ps)" "$TMP"
  cat <<'FIN'
case " $* " in *" -e"*) ;; *) exec "$real" "$@" ;; esac
{ "$real" "$@"; rc=$?; echo '99990 claude -p --model fable'; exit "$rc"; } | awk -v raiz="$raiz/" '
  index($0, raiz) || /devkit-run\.sh/ || !/claude.* -p( |$)/ { print; next }
  $1 == 99990 { printf "" > (raiz "fijo-escondido") }'
exit "${PIPESTATUS[0]}"
FIN
} >"$PS_DIR/ps"
chmod +x "$PS_DIR/ps"
export PATH="$PS_DIR:$PATH"
# devkit-run.sh lee la ronda de task-fix y task-document desde la card en
# Notion (DEVKIT-61). Por defecto, un notion.sh que falla: ninguna prueba toca
# la card real, y la ronda cae a 1. Los bloques que necesitan otra cosa lo
# sobrescriben.
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/notion-caido"
chmod +x "$TMP/notion-caido"
export DEVKIT_NOTION_BIN="$TMP/notion-caido"
# Ningún task-close.sh de estas pruebas respalda las credenciales reales del
# contenedor en GCS (DEVKIT-479). El bloque "ciclo" lo cambia por un doble.
export DEVKIT_RESPALDO_BIN=true
# devkit-run.sh prueba con `claude mcp list` que Notion está conectada antes
# de lanzar, y arranca el `claude -p` con el entorno reducido a una lista
# blanca (DEVKIT-65). Los dobles de `claude` de este archivo no entienden
# `mcp list` y varios simulan su propio estado con variables sueltas (`FIX_DIR`,
# el contador de llamadas de la cuota agotada, ...) fuera de esa lista blanca.
# Las dos comprobaciones son de devkit-run.sh y ya tienen su propia autoprueba;
# aquí se apagan para no acoplar los dos archivos.
export DEVKIT_NOTION_CHECK=0
export DEVKIT_ENV_LIMPIO=0

# Constructores de JSON. Las fechas son etiquetas T01..T10: solo importa el orden
# y se comparan como texto, por eso llevan dos dígitos.
review() { printf '{"author":{"login":"%s"},"state":"%s","submittedAt":"%s","body":"%s"}' "$1" "$2" "$3" "$4"; }
comment() { printf '{"author":{"login":"%s"},"createdAt":"%s","body":"%s"}' "$1" "$2" "$3"; }
rev() { review humano COMMENTED "$1" "<!-- devkit-review sha=$2 verdict=$3 -->"; }
fix() { comment "$BOT" "$1" "<!-- devkit-fix sha=$2 review=$3 -->"; }
fixm() { comment "$BOT" "$1" "<!-- devkit-fix sha=$2 review=$3 manual=1 -->"; }
# devkit-fix H0 de una mezcla de origin/main (DEVKIT-262, sección "Mezclar
# origin/main" de task-fix/SKILL.md): lleva `merge=1` porque no atiende
# ningún hallazgo real ni ningún comentario humano (H1 de la revisión del
# PR 151), así que `decide` debe excluirlo de human_cutoff, ciclos y
# head_fix_body.
fix_merge() { comment "$BOT" "$1" "<!-- devkit-fix sha=$2 review=$3 merge=1 -->\n<!-- devkit-fixes -->\nH0 | atendido | $4\n<!-- /devkit-fixes -->"; }
# devkit-fix con un hallazgo descartado por necesitar aprobación humana
# (DEVKIT-142): el cuerpo completo, marcador y bloque de hallazgos, como lo
# publica task-fix (SKILL.md, paso 8), no solo el marcador.
fix_na() { comment "$BOT" "$1" "<!-- devkit-fix sha=$2 review=$3 -->\n<!-- devkit-fixes -->\n$4 | descartado | necesita aprobación humana: elegir el enfoque\n<!-- /devkit-fixes -->"; }
# devkit-fix cuyo único hallazgo quedó atendido, pero cuyo motivo menciona
# "aprobación humana" de pasada (DEVKIT-142, H2): no debe confundirse con un
# hallazgo todavía pendiente de esa aprobación.
fix_ok_na() { comment "$BOT" "$1" "<!-- devkit-fix sha=$2 review=$3 -->\n<!-- devkit-fixes -->\n$4 | atendido | $5 (opción B, tras la aprobación humana)\n<!-- /devkit-fixes -->"; }
block() { comment "$BOT" "$1" "<!-- devkit-block sha=$2 -->"; }
closed() { comment "$BOT" "$1" "<!-- devkit-closed sha=$2 -->"; }
doc() { comment "$BOT" "$1" "<!-- devkit-doc sha=$2 -->"; }
join() { local IFS=,; printf '%s' "$*"; }

# esperar <comando...>: sondea hasta que salga con 0, con un tope común; sale
# con 1 si vence. Ningún caso duerme un tiempo fijo para "dar tiempo"
# (DEVKIT-640).
TOPE_ESPERA=30
esperar() {
  local fin=$((SECONDS + TOPE_ESPERA))
  until "$@"; do
    [ "$SECONDS" -lt "$fin" ] || return 1
    sleep 0.05
  done
}

# check <nombre> <acción esperada> <head> <reviews...> -- <comments...>
check() {
  local name=$1 want=$2 head=$3; shift 3
  local reviews=() comments=() got
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do reviews+=("$1"); shift; done
  [ $# -eq 0 ] || shift
  comments=("$@")
  got=$(printf '{"headRefOid":"%s","reviews":[%s],"comments":[%s]}' \
          "$head" "$(join "${reviews[@]}")" "$(join "${comments[@]}")" \
        | bash "$WATCH" --decide | cut -f1)
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
    fail=1
  fi
}

# check_tsv <nombre> <campo> <esperado> <head> <reviews...> -- <comments...>:
# como check(), pero compara un campo cualquiera de la salida de --decide, no
# solo la acción (campo 1). La usa DEVKIT-101 para el campo 5 (informe).
check_tsv() {
  local name=$1 field=$2 want=$3 head=$4; shift 4
  local reviews=() comments=() got
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do reviews+=("$1"); shift; done
  [ $# -eq 0 ] || shift
  comments=("$@")
  got=$(printf '{"headRefOid":"%s","reviews":[%s],"comments":[%s]}' \
          "$head" "$(join "${reviews[@]}")" "$(join "${comments[@]}")" \
        | bash "$WATCH" --decide | cut -f"$field")
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
    fail=1
  fi
}

check "PR sin marcadores" revisar a1 --
check "CAMBIOS para el head, sin respuesta" fix a1 "$(rev T01 a1 CAMBIOS)" --
check "CAMBIOS respondido con head nuevo" revisar b2 "$(rev T01 a1 CAMBIOS)" -- "$(fix T02 b2 a1)"
check "CAMBIOS respondido sin cambiar el head (DEVKIT-22)" revisar a1 "$(rev T01 a1 CAMBIOS)" -- "$(fix T02 a1 a1)"
check "OK para el head, sin documentar (DEVKIT-55)" documentar a1 "$(rev T01 a1 OK)" --
check "OK para el head, ya documentado" nada a1 "$(rev T01 a1 OK)" -- "$(doc T02 a1)"
check "OK para un head nuevo, documentado solo el anterior" documentar b2 \
  "$(rev T01 a1 OK)" "$(rev T04 b2 OK)" -- "$(doc T02 a1)" "$(fix T03 b2 a1)"
check "OK y comentario humano antes de documentar: primero corrige" fix-humano a1 \
  "$(rev T01 a1 OK)" -- "$(comment humano T02 'cambia X')"
check "CAMBIOS con documentación de un OK anterior: no documenta" fix b2 \
  "$(rev T01 a1 OK)" "$(rev T03 b2 CAMBIOS)" -- "$(doc T02 a1)"
check "OK y comentario humano posterior" fix-humano a1 "$(rev T01 a1 OK)" -- "$(comment humano T02 'falta la prueba X')"
check "OK y approve humano con texto" nada a1 "$(rev T01 a1 OK)" "$(review humano APPROVED T02 'bien')" -- "$(doc T03 a1)"
check "comentario humano anterior al marcador" nada a1 "$(rev T02 a1 OK)" -- "$(comment humano T01 'antes')" "$(doc T03 a1)"
# Guarda de tres ciclos (DEVKIT-56): solo bloquea con el último CAMBIOS sobre
# el head vigente. Un CAMBIOS sobre un head ya superado se revisa primero.
check "tres ciclos respondidos, CAMBIOS sobre head superado: revisa" revisar d4 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fix T06 d4 c3)"
check "tres ciclos respondidos y CAMBIOS sobre el head vigente" bloquear d4 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" "$(rev T07 d4 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fix T06 d4 c3)"
check "tres ciclos, el último respondido sin push" bloquear c3 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fix T06 c3 c3)"
# Fix manual (PR 38): un task-fix que no lanzó el bucle marca `manual=1` y el
# conteo vuelve a cero. Su head nuevo se revisa, y un CAMBIOS sobre él se
# corrige en vez de bloquear, como sí pasa sin la marca (caso anterior a este).
check "fix manual tras tres CAMBIOS: revisa el head nuevo" revisar d4 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fixm T06 d4 c3)"
check "CAMBIOS sobre el head del fix manual: corrige, no bloquea" fix d4 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" "$(rev T07 d4 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fixm T06 d4 c3)"
check "fix manual sin push tras tres CAMBIOS: revisa" revisar c3 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fixm T06 c3 c3)"
check "tercer CAMBIOS todavía pendiente" fix c3 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)"
check "bloqueo posterior al último informe" bloqueado d4 \
  "$(rev T05 c3 CAMBIOS)" -- "$(fix T06 d4 c3)" "$(block T07 d4)"
check "bloqueo y comentario humano" fix-humano d4 \
  "$(rev T05 c3 CAMBIOS)" -- "$(fix T06 d4 c3)" "$(block T07 d4)" "$(comment humano T08 'sigue así')"
check "bloqueo, comentario humano y respuesta con head nuevo (caso J)" revisar e5 \
  "$(rev T05 c3 CAMBIOS)" -- "$(fix T06 d4 c3)" "$(block T07 d4)" "$(comment humano T08 'sigue así')" "$(fix T09 e5 d4)"
check "informe CAMBIOS nuevo tras el bloqueo reinicia el conteo" fix e5 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" "$(rev T10 e5 CAMBIOS)" -- \
  "$(fix T02 b2 a1)" "$(fix T04 c3 b2)" "$(fix T06 d4 c3)" "$(block T07 d4)" "$(comment humano T08 'sigue')" "$(fix T09 e5 d4)"

# --- El informe habilita un lanzamiento nuevo aunque el head no cambie
# (DEVKIT-101) ----------------------------------------------------------------
# PR 68 (DEVKIT-94): CAMBIOS en 1f31202 (22:23), task-fix respondió sin
# commits (22:30) y una segunda revisión CAMBIOS sobre el mismo head (22:31)
# no relanzaba task-fix, porque `launched` solo llevaba el sha y ya tenía
# `fix:68:1f31202` de la primera ronda. El campo 5 (informe) es el
# `submittedAt` del último devkit-review: cambia en cada ronda aunque el head
# se repita, así que la clave de `launched` que arma watch.sh (`fix:$num:$ref:
# $informe`) también cambia.
check_tsv "DEVKIT-101: informe de la primera ronda CAMBIOS" 5 T01 a1 "$(rev T01 a1 CAMBIOS)" --
check "DEVKIT-101: primera ronda, sin respuesta todavía" fix a1 "$(rev T01 a1 CAMBIOS)" --
check_tsv "DEVKIT-101: informe de la segunda ronda, tras fix sin push" 5 T03 a1 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 a1 CAMBIOS)" -- "$(fix T02 a1 a1)"
check "DEVKIT-101: segundo CAMBIOS sobre el mismo head vuelve a pedir fix" fix a1 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 a1 CAMBIOS)" -- "$(fix T02 a1 a1)"
# Tres rondas de CAMBIOS respondidas sin empujar nunca un commit (el head no
# cambia en ningún momento): la guarda de tres ciclos (DEVKIT-56) sigue
# contando igual y bloquea apenas se responde la tercera, sin esperar una
# cuarta revisión.
check "DEVKIT-101: tercer CAMBIOS respondido sin push bloquea por la guarda" bloquear a1 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 a1 CAMBIOS)" "$(rev T05 a1 CAMBIOS)" -- \
  "$(fix T02 a1 a1)" "$(fix T04 a1 a1)" "$(fix T06 a1 a1)"

# --- Un comentario humano manda sobre corregir, no solo sobre documentar
# (DEVKIT-101, ampliación del 2026-09-18 18:20) -------------------------------
# Antes, `fix-humano` solo salía con el último informe OK: con CAMBIOS
# vigente (respondido o no) el comentario se ignoraba y la rama fix seguía
# chocando con `launched` (PR 68, comentario del humano a las 18:08).
check "DEVKIT-101: CAMBIOS pendiente y comentario humano posterior: atiende el comentario" fix-humano a1 \
  "$(rev T01 a1 CAMBIOS)" -- "$(comment humano T02 'urgente: revierte esto')"
check "DEVKIT-101: CAMBIOS ya respondido y comentario humano posterior: atiende el comentario" fix-humano a1 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix T02 a1 a1)" "$(comment humano T03 'espera, no lo hagas así')"

# --- Un informe no consume un comentario humano pendiente (DEVKIT-101,
# ampliación del 2026-09-18 19:15) --------------------------------------------
# PR 68: comentario humano a las 19:09, informe OK a las 19:13. El corte para
# "qué comentario ya está atendido" era el último marcador de cualquier tipo
# (incluidas las revisiones), así que el informe posterior lo tapaba y el
# comentario se perdía. El corte correcto es el último devkit-fix (o
# devkit-block): un devkit-review no atiende comentarios, solo corrige.
check "DEVKIT-101: comentario humano tras un fix, con un OK posterior: no se pierde" fix-humano a1 \
  "$(rev T03 a1 OK)" -- "$(fix T01 a1 a0)" "$(comment humano T02 'falta validar el caso límite')"
# El caso ya cubierto por "comentario humano anterior al marcador" (arriba)
# sigue sin cambiar: sin ningún devkit-fix todavía, el corte sigue siendo el
# último devkit-review, para no reabrir un comentario que ya quedó atrás
# cuando el ciclo cerró con OK y se documentó.

# --- Hallazgo descartado por necesitar aprobación humana (DEVKIT-142) -------
# PR 102 (DEVKIT-140): task-fix descartó H3/H4 pidiendo una decisión que no
# le correspondía y bloqueó la card en Notion (sin marcador devkit-block en
# el PR); el humano respondió en el PR pero el ciclo, con el informe todavía
# en CAMBIOS, seguía mandando a `revisar` en vez de atender el comentario.
check "DEVKIT-142: hallazgo descartado por aprobación, sin comentario humano: espera" nada a1 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)"
check "DEVKIT-142: hallazgo descartado por aprobación, comentario humano nuevo: atiende" fix-humano a1 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)" "$(comment humano T03 'usa la opción B')"
check_tsv "DEVKIT-142: el comentario humano viaja completo (campo 4, base64)" 4 \
  "$(printf 'usa la opción B' | base64 -w0)" a1 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)" "$(comment humano T03 'usa la opción B')"
# task-fix pudo empujar commits para otros hallazgos y descartar este mismo
# aparte: el head vigente ya no es el que revisó pr-review, pero la espera
# (o la atención del comentario humano) sigue mandando igual, no `revisar`.
check "DEVKIT-142: head nuevo con el mismo hallazgo pendiente, sin comentario: espera" nada b2 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 b2 a1 H3)"
check "DEVKIT-142: head nuevo con el mismo hallazgo pendiente, comentario humano: atiende" fix-humano b2 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 b2 a1 H3)" "$(comment humano T03 'usa la opción B')"
# Una revisión nueva sin responder manda sobre la espera: no hay que quedarse
# mirando un hallazgo ya superado por un informe fresco, aunque el head no
# haya cambiado (una re-revisión sin código nuevo).
check "DEVKIT-142: informe nuevo sin responder manda sobre la espera" fix a1 \
  "$(rev T01 a1 CAMBIOS)" "$(rev T04 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)"
# H2: un devkit-fix posterior sobre un head nuevo, con la aprobación ya
# resuelta (hallazgo "atendido" que solo menciona "aprobación humana" en el
# motivo), no debe quedarse esperando para siempre: el head cambió y toca
# revisar de nuevo.
check "DEVKIT-142 H2: fix-humano atendido que menciona la aprobación no bloquea revisar" revisar c3 \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)" "$(fix_ok_na T03 c3 a1 C1 c3)"

# --- El marcador cubre lo que la frase de DEVKIT-142 se pierde (DEVKIT-246) --
# Caso observado (intrinsica, ITSC-237, PR #56): un task-fix que bloquea por
# aprobación humana, y un bloqueo por dominio con push previo, no dejaban
# marcador -solo Notion- así que `decide` podía relanzar pr-review sobre una
# card ya Bloqueada si la frase fija no coincidía exacto. Con task-block.sh
# publicando el marcador en los dos casos (`block()`, el mismo helper que ya
# usan los casos de bloqueo de arriba), `decide` los reconoce por el marcador,
# sin depender de la frase.
#
# task-fix bloqueó por aprobación humana, pero su hallazgo no repite la frase
# fija de DEVKIT-142 (una variación de redacción, o un motivo distinto): sin
# marcador esto caería en `revisar`; con el marcador que ahora publica
# task-block.sh, el ciclo se corta igual.
check "DEVKIT-246: aprobación humana sin la frase exacta, con marcador: no revisa" bloqueado a1 \
  "$(rev T01 a1 CAMBIOS)" -- \
  "$(comment "$BOT" T02 '<!-- devkit-fix sha=a1 review=a1 -->\n<!-- devkit-fixes -->\nH3 | descartado | pendiente de una decisión de negocio\n<!-- /devkit-fixes -->')" \
  "$(block T03 a1)"
# Bloqueo por dominio con push previo: el commit que agrega el dominio a
# `domains` cambia el head (e5) antes de bloquear, y quien bloquea no publica
# ningún `devkit-fix` (SKILL.md de task-fix, "Un dominio bloqueado"). Sin
# marcador, `$last.sha != $head` manda a `revisar`; con el marcador de
# task-block.sh sobre ese mismo head nuevo, el bloqueo manda primero.
check "DEVKIT-246: bloqueo por dominio tras push previo (sin devkit-fix): no revisa" bloqueado e5 \
  "$(rev T01 a1 CAMBIOS)" -- "$(block T02 e5)"

# --- Bloqueo antes del primer informe (DEVKIT-288) --------------------------
# PR #73 de intrinsica: la card se bloqueó tras abrir el PR y antes de que
# pr-review publicara nada. Se ignoraba el marcador, se gastaba la clave de
# `launched` en un pr-review sin informe y el comentario ya no despertaba.
check "DEVKIT-288: bloqueo sin ningún informe: no revisa" bloqueado a1 -- "$(block T01 a1)"
check "DEVKIT-288: bloqueo sin informe y comentario humano: atiende" fix-humano a1 -- \
  "$(block T01 a1)" "$(comment humano T02 'corre la revisión tal cual')"
check "DEVKIT-288: comentario humano anterior al bloqueo no lo levanta" bloqueado a1 -- \
  "$(comment humano T01 'antes')" "$(block T02 a1)"
check "DEVKIT-288: task-fix responde al comentario: revisa" revisar a1 -- \
  "$(block T01 a1)" "$(comment humano T02 'sigue')" "$(fix T03 a1 a1)"
resume() { comment "$BOT" "$1" "<!-- devkit-resume sha=$2 -->"; }
check "DEVKIT-288: entrega nueva (devkit-resume) sin informe: revisa" revisar b2 -- \
  "$(block T01 a1)" "$(resume T02 b2)"
check "DEVKIT-288: entrega nueva (devkit-resume) con CAMBIOS previo: revisa" revisar b2 \
  "$(rev T01 a1 CAMBIOS)" -- "$(block T02 a1)" "$(resume T03 b2)"
check "DEVKIT-288: bloqueo posterior al devkit-resume vuelve a mandar" bloqueado b2 -- \
  "$(block T01 a1)" "$(resume T02 b2)" "$(block T03 b2)"
# El comentario hecho durante el bloqueo queda atendido por la entrega nueva:
# si siguiera pendiente, `fix-humano` (con la clave ya gastada) taparía el
# informe del head nuevo para siempre.
check "DEVKIT-288: comentario previo al devkit-resume, CAMBIOS nuevo: corrige" fix b2 \
  "$(rev T04 b2 CAMBIOS)" -- "$(block T01 a1)" "$(comment humano T02 'listo')" "$(resume T03 b2)"
check "DEVKIT-288: comentario previo al devkit-resume, OK nuevo: documenta" documentar b2 \
  "$(rev T04 b2 OK)" -- "$(block T01 a1)" "$(comment humano T02 'listo')" "$(resume T03 b2)"
check "DEVKIT-288: comentario posterior al devkit-resume: atiende" fix-humano b2 \
  "$(rev T04 b2 OK)" -- "$(block T01 a1)" "$(resume T02 b2)" "$(comment humano T03 'falta algo')"
# El informe (campo 5) forma la clave de `launched`: tras reanudar, con el
# mismo head y sin informe, `revisar` debe ser un lanzamiento nuevo.
check_tsv "DEVKIT-288: el bloqueo entra en el informe (clave de launched nueva)" 5 "-+T01" a1 -- \
  "$(block T01 a1)" "$(fix T02 a1 a1)"

# --- Conflicto con main (DEVKIT-262) -----------------------------------------
# `mergeable=CONFLICTING` manda por sobre cualquier otra acción, salvo un
# bloqueo ya vigente: no importa en qué punto del ciclo esté el PR (sin
# informe, CAMBIOS pendiente, OK sin documentar), un conflicto contra main
# hay que resolverlo primero. `UNKNOWN` -GitHub todavía calculando tras un
# push reciente- se trata igual que si no hubiera conflicto.
# check_mergeable <nombre> <acción esperada> <head> <mergeable> <reviews...> -- <comments...>
check_mergeable() {
  local name=$1 want=$2 head=$3 mergeable=$4; shift 4
  local reviews=() comments=() got
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do reviews+=("$1"); shift; done
  [ $# -eq 0 ] || shift
  comments=("$@")
  got=$(printf '{"headRefOid":"%s","reviews":[%s],"comments":[%s],"mergeable":"%s"}' \
          "$head" "$(join "${reviews[@]}")" "$(join "${comments[@]}")" "$mergeable" \
        | bash "$WATCH" --decide | cut -f1)
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
    fail=1
  fi
}

check_mergeable "CONFLICTING sin ningún informe: mezcla antes de revisar" mezclar a1 CONFLICTING --
check_mergeable "CONFLICTING con CAMBIOS pendiente: mezcla antes de corregir" mezclar a1 CONFLICTING \
  "$(rev T01 a1 CAMBIOS)" --
check_mergeable "CONFLICTING con OK sin documentar: mezcla antes de documentar" mezclar a1 CONFLICTING \
  "$(rev T01 a1 OK)" --
check_mergeable "CONFLICTING con comentario humano pendiente: mezcla antes que fix-humano" mezclar a1 CONFLICTING \
  "$(rev T01 a1 OK)" -- "$(comment humano T02 'urgente')"
check_mergeable "UNKNOWN se trata como sin conflicto: sigue el flujo normal" fix a1 UNKNOWN \
  "$(rev T01 a1 CAMBIOS)" --
check_mergeable "MERGEABLE no dispara mezclar" revisar a1 MERGEABLE --
check_mergeable "bloqueado manda sobre CONFLICTING" bloqueado d4 CONFLICTING \
  "$(rev T05 c3 CAMBIOS)" -- "$(fix T06 d4 c3)" "$(block T07 d4)"

# --- La respuesta H0 de la mezcla no pesa como un devkit-fix real
# (DEVKIT-262, H1 de la revisión del PR 151) ---------------------------------
# H0 cambia el head (el commit de merge), pero no atiende ningún hallazgo del
# informe vigente ni ningún comentario humano: contarla en human_cutoff,
# ciclos o head_fix_body adelantaría el corte de un comentario humano sin
# responder, sumaría un ciclo que nadie resolvió, o taparía una espera de
# aprobación pendiente. En los tres casos, tras la mezcla y sin una revisión
# nueva sobre el head nuevo, el ciclo sigue con `revisar` (SKILL.md, sección
# "Mezclar origin/main"): no hace falta ningún caso especial para eso.
check_mergeable "DEVKIT-262 H1: tras mezclar con OK previo y sin revisión nueva, revisa" revisar b2 MERGEABLE \
  "$(rev T01 a1 OK)" -- "$(fix_merge T02 b2 a1 m1)"
check_mergeable "DEVKIT-262 H1: tras mezclar con CAMBIOS previo y sin revisión nueva, revisa" revisar b2 MERGEABLE \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_merge T02 b2 a1 m1)"
check_mergeable "DEVKIT-262 H1: H0 no borra la espera de aprobación pendiente" revisar b2 MERGEABLE \
  "$(rev T01 a1 CAMBIOS)" -- "$(fix_na T02 a1 a1 H3)" "$(fix_merge T03 b2 a1 m1)"
# El comentario humano T02 es anterior a H0 (T03): sin excluir H0 de
# human_cutoff, el corte avanza hasta T03 y el comentario se pierde apenas
# llega la revisión siguiente (T04) sobre el head nuevo.
check_mergeable "DEVKIT-262 H1: comentario humano previo a la mezcla sigue dando fix-humano" fix-humano b2 MERGEABLE \
  "$(rev T01 a1 OK)" "$(rev T04 b2 OK)" -- \
  "$(comment humano T02 'urgente: revisa esto')" "$(fix_merge T03 b2 a1 m1)"
# Tres mezclas seguidas, cada una sobre un CAMBIOS real sin atender: sin
# excluir H0 de ciclos, la guarda de tres ciclos (DEVKIT-56) bloquearía la
# card aunque ningún hallazgo real se haya corregido nunca.
check_mergeable "DEVKIT-262 H1: H0 no suma al conteo de la guarda de tres ciclos" fix d4 MERGEABLE \
  "$(rev T01 a1 CAMBIOS)" "$(rev T03 b2 CAMBIOS)" "$(rev T05 c3 CAMBIOS)" "$(rev T07 d4 CAMBIOS)" -- \
  "$(fix_merge T02 b2 a1 m1)" "$(fix_merge T04 c3 b2 m2)" "$(fix_merge T06 d4 c3 m3)"

# --- Rama de cierre: PRs ya mergeados (DEVKIT-24) ---------------------------
# Otra decisión y otra entrada: `--decide-merged` solo mira los comentarios,
# porque un PR mergeado ya no tiene head que revisar.
# check_merged <nombre> <acción esperada> <comments...>
check_merged() {
  local name=$1 want=$2; shift 2
  local got
  got=$(printf '{"comments":[%s]}' "$(join "$@")" \
        | bash "$WATCH" --decide-merged | cut -f1)
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
    fail=1
  fi
}

check_merged "mergeado sin marcador de cierre" cerrar
check_merged "mergeado con el ciclo de revisión, sin cierre" cerrar \
  "$(fix T02 b2 a1)" "$(block T07 d4)" "$(comment humano T08 'gracias')"
check_merged "mergeado y ya cerrado" cerrada "$(closed T09 f6)"
check_merged "cerrado por el humano desde otra sesión" cerrada \
  "$(comment humano T09 '<!-- devkit-closed sha=f6 -->')"
check_merged "cerrado tras el ciclo completo" cerrada \
  "$(fix T02 b2 a1)" "$(closed T09 f6)"
# Un marcador sin sha hexadecimal no es evidencia de cierre: el bucle vuelve a
# lanzar task-close, que con el mismo patrón lo republica bien.
check_merged "marcador sin sha válido" cerrar \
  "$(comment "$BOT" T09 '<!-- devkit-closed sha=null -->')"
check_merged "marcador sin sha" cerrar \
  "$(comment "$BOT" T09 '<!-- devkit-closed -->')"

# El sha del marcador es lo que el bucle registra en el log: se comprueba
# aparte, porque un marcador que no devuelve su sha no serviría de evidencia.
sha=$(printf '{"comments":[%s]}' "$(closed T09 f6)" \
      | bash "$WATCH" --decide-merged | cut -f2)
if [ "$sha" = "f6" ]; then
  printf 'ok   %-58s %s\n' "sha del marcador de cierre" "$sha"
else
  printf 'FAIL %-58s esperado f6, obtenido %s\n' "sha del marcador de cierre" "${sha:-<vacío>}"
  fail=1
fi

# --- Cuota agotada: detección, hora de reinicio y relanzamiento (DEVKIT-27) --
# Nada de esto toca GitHub ni gasta cuota: los hooks `--quota-hit`,
# `--quota-reset` y `--run-skill` de watch.sh reciben logs falsos, y el
# relanzamiento corre contra un doble de `claude` que cuenta sus llamadas.

# check_quota_hit <nombre> <si|no> <texto del log>
check_quota_hit() {
  local name=$1 want=$2 text=$3 got=no
  printf '%s' "$text" | bash "$WATCH" --quota-hit && got=si
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "$got"
    fail=1
  fi
}

check_quota_hit "aviso legible por máquina" si "Claude AI usage limit reached|1757558400"
check_quota_hit "aviso de sesión para el humano" si "You have hit your session limit. Your limit will reset at 3pm (America/Los_Angeles)."
check_quota_hit "aviso semanal" si "Weekly limit reached - resets Feb 3 at 10am"
check_quota_hit "fallo que no es de cuota" no "Error: connection refused al conectar con api.github.com"
check_quota_hit "log de una ejecución normal" no '{"result":"listo","total_cost_usd":0.42,"num_turns":7}'

# check_quota_reset <nombre> <epoch esperado o vacío> <texto del log>
check_quota_reset() {
  local name=$1 want=$2 text=$3 got
  got=$(printf '%s' "$text" | bash "$WATCH" --quota-reset)
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "${got:-<vacío>}"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "${want:-<vacío>}" "${got:-<vacío>}"
    fail=1
  fi
}

check_quota_reset "epoch en segundos" 1757558400 \
  '{"result":"Claude AI usage limit reached|1757558400","is_error":true}'
check_quota_reset "epoch en milisegundos" 1757558400 \
  '{"result":"Claude AI usage limit reached|1757558400000","is_error":true}'
check_quota_reset "sin hora legible" "" \
  "You have hit your usage limit. Try again later."
check_quota_reset "texto que no habla de límites" "" "Error: connection refused"

# La hora del humano se compara con el mismo cálculo de `date`, no con un epoch
# fijo: depende del día en que corra la prueba y de la zona del contenedor.
want_local() {  # want_local <zona o -> <hh:mm>
  local tz=$1 hhmm=$2 t now
  if [ "$tz" = "-" ]; then t=$(date -d "$hhmm" +%s); else t=$(TZ="$tz" date -d "$hhmm" +%s); fi
  now=$(date +%s)
  [ "$t" -le "$now" ] && t=$((t + 86400))
  printf '%s' "$t"
}
check_quota_reset "hora con zona explícita" "$(want_local America/Los_Angeles 15:00)" \
  "You have hit your session limit. Your limit will reset at 3pm (America/Los_Angeles)."
check_quota_reset "hora sin zona, con minutos" "$(want_local - 10:30)" \
  "5-hour limit reached - resets 10:30am"
check_quota_reset "fecha y hora del límite semanal" "$(date -d 'Feb 3 10:00' +%s)" \
  "Weekly limit reached - resets Feb 3 at 10am"

# Relanzamiento de punta a punta, con un doble de `claude` que cuenta sus
# llamadas. `DEVKIT_TEST_FAILS` dice cuántas de ellas mueren por cuota y
# `DEVKIT_TEST_MSG` con qué aviso; el resto responde como una ejecución normal.
# `DEVKIT_TEST_FAIL_TURNS`/`DEVKIT_TEST_FAIL_COST` (1 y 0 por defecto): turnos
# y costo que trae la respuesta de un fallo, igual que un `claude -p` real -la
# evidencia de DEVKIT-124 mostraba turnos=1 costo=0 en un 529-. Las pruebas de
# error transitorio los suben para comprobar que un fallo con trabajo real
# (turnos > 1) no se reintenta.
DOBLE="$TMP/claude"
cat >"$DOBLE" <<'FIN'
#!/usr/bin/env bash
n=$(( $(cat "$DEVKIT_TEST_COUNT" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$DEVKIT_TEST_COUNT"
if [ "$n" -le "${DEVKIT_TEST_FAILS:-1}" ]; then
  printf '{"result":"%s","is_error":true,"num_turns":%s,"total_cost_usd":%s}\n' \
    "${DEVKIT_TEST_MSG:-Claude AI usage limit reached|@RESET@}" \
    "${DEVKIT_TEST_FAIL_TURNS:-1}" "${DEVKIT_TEST_FAIL_COST:-0}" \
    | sed "s/@RESET@/$(( $(date +%s) + 2 ))/"
  exit 1
fi
[ "${DEVKIT_TEST_SLEEP:-0}" = "0" ] || sleep "$DEVKIT_TEST_SLEEP"
printf '{"result":"%s","total_cost_usd":0.01,"num_turns":3}\n' "${DEVKIT_TEST_RESULT:-listo}"
FIN
chmod +x "$DOBLE"

# Doble de review-prep.sh (DEVKIT-93): estas pruebas son sobre cuota, alarmas
# y el lanzador, no sobre la preparación de pr-review, así que siempre dice
# "hay algo que revisar" y no toca gh ni Notion. `run_claude` lo llama antes
# del doble de `claude` para cualquier prompt "/pr-review ...".
REVIEW_PREP_DOBLE="$TMP/review-prep"
cat >"$REVIEW_PREP_DOBLE" <<'FIN'
#!/usr/bin/env bash
echo "## Card
material de prueba"
FIN
chmod +x "$REVIEW_PREP_DOBLE"

# Cache de disponibilidad de frontera, precargada como "si" para los tres
# modelos de `devkit/agents/roles.toml` (DEVKIT-54): sin esto,
# `devkit-run.sh --rol` invocaría el doble una vez más solo para comprobar
# disponibilidad, y esa llamada de más contaría como un lanzamiento real y se
# llevaría el turno de "falla por cuota" que arman las pruebas de abajo.
FRONTERA_CACHE="$TMP/frontera-cache"
mkdir -p "$FRONTERA_CACHE"
for m in fable opus sonnet; do printf 'si' > "$FRONTERA_CACHE/$m"; done

OUT=""  # log de la última corrida del doble, que miran las comprobaciones
LLAMADAS=0

# corre_doble <fallos> [aviso]: una ejecución de run_skill contra el doble,
# en su propio RUN_DIR. Deja el log en $OUT y el conteo en $LLAMADAS.
# ROLES_OVERRIDE, NOTION_OVERRIDE, BLOCK_OVERRIDE y CLAVE_OVERRIDE (variables
# de entorno, vacías por defecto y sin efecto en ese caso): los usa el caso de
# presupuesto de turnos (DEVKIT-94) para forzar un roles.toml con un tope bajo
# y comprobar el bloqueo, sin tocar los casos de cuota de arriba.
corre_doble() {
  local dir
  dir=$(mktemp -d -p "$TMP")
  OUT="$dir/watch.log"
  # PRESEED simula lo que ya hay en `launched` cuando arranca la ejecución.
  if [ -n "${PRESEED:-}" ]; then mkdir -p "$dir/run"; echo "$PRESEED" > "$dir/run/launched"; fi
  DEVKIT_TEST_COUNT="$dir/llamadas" DEVKIT_TEST_FAILS="$1" DEVKIT_TEST_MSG="${2:-}" \
  DEVKIT_TEST_SLEEP="${DEVKIT_TEST_SLEEP:-0}" DEVKIT_TEST_RESULT="${DEVKIT_TEST_RESULT:-listo}" \
  DEVKIT_TEST_FAIL_TURNS="${DEVKIT_TEST_FAIL_TURNS:-1}" DEVKIT_TEST_FAIL_COST="${DEVKIT_TEST_FAIL_COST:-0}" \
  DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_REVIEW_PREP_BIN="${REVIEW_PREP_OVERRIDE:-$REVIEW_PREP_DOBLE}" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
  DEVKIT_ROLES_FILE="${ROLES_OVERRIDE:-}" DEVKIT_NOTION_BIN="${NOTION_OVERRIDE:-}" \
  DEVKIT_TASK_BLOCK_BIN="${BLOCK_OVERRIDE:-}" \
  DEVKIT_WATCH_QUOTA_MIN_WAIT=1 DEVKIT_WATCH_QUOTA_WAIT=2 \
  DEVKIT_WATCH_QUOTA_RETRIES="${RETRIES:-3}" \
  DEVKIT_WATCH_TRANSIENT_WAITS="${TRANSIENT_WAITS_OVERRIDE:-1,1,1}" \
  DEVKIT_WATCH_SKILL_TIMEOUT="${DEVKIT_WATCH_SKILL_TIMEOUT:-1200}" \
  DEVKIT_WATCH_SKILL_POLL="${DEVKIT_WATCH_SKILL_POLL:-5}" \
  DEVKIT_WATCH_SKILL_KILL="${DEVKIT_WATCH_SKILL_KILL:-3600}" \
    bash "$WATCH" --run-skill "${NOMBRE:-pr-review-9-abc1234}" "${PROMPT:-/pr-review 9}" "revisar:9:abc1234" \
    "${CLAVE_OVERRIDE:-}" \
    >"$OUT" 2>&1
  LLAMADAS_FILE="$dir/llamadas"
  LLAMADAS=$(cat "$LLAMADAS_FILE" 2>/dev/null || echo 0)
  LAUNCHED_FILE="$dir/run/launched"
  # `forzar_task_block` (devkit-run.sh) escribe su ALARMA directo en
  # `$RUN_DIR/watch.log`, no por stdout: no queda en $OUT, que aquí es un
  # archivo distinto (DEVKIT-94).
  RUN_WATCH_LOG="$dir/run/watch.log"
}

# esperar_llamadas <esperadas> [décimas de segundo de tope]: un reintento
# encadenado (DEVKIT-124) se agenda desde un subshell que ya corre en segundo
# plano, así que cada nivel nuevo queda huérfano del `wait` que hace el hook
# `--run-skill` -solo alcanza al primer nivel-. Sigue escribiendo en el mismo
# $LLAMADAS_FILE y en el mismo $OUT (descriptores heredados), así que alcanza
# con sondear hasta que el conteo esperado aparece, en vez de tocar la
# cascada real. Actualiza $LLAMADAS al volver.
esperar_llamadas() {
  local esperadas=$1 tope=${2:-50} i
  for ((i = 0; i < tope; i++)); do
    LLAMADAS=$(cat "$LLAMADAS_FILE" 2>/dev/null || echo 0)
    [ "$LLAMADAS" -ge "$esperadas" ] 2>/dev/null && return 0
    sleep 0.1
  done
  return 1
}

# check_log <nombre> <patrón>
check_log() {
  if grep -qE "$2" "$OUT"; then
    printf 'ok   %-58s %s\n' "$1" "$(grep -oE "$2" "$OUT" | head -1)"
  else
    printf 'FAIL %-58s no aparece /%s/ en el log\n' "$1" "$2"
    fail=1
  fi
}

# check_igual <nombre> <esperado> <obtenido>
check_igual() {
  if [ "$2" = "$3" ]; then
    printf 'ok   %-58s %s\n' "$1" "$3"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$1" "$2" "${3:-<vacío>}"
    fail=1
  fi
}

# El filtro del `ps` de la prueba (arriba), con una tabla fija.
printf '#!/usr/bin/env bash\necho "101 claude -p --model fable"\necho "102 bash %s/claude -p --model modelo-x"\n' \
  "$TMP" >"$PS_DIR/tabla-fija"
chmod +x "$PS_DIR/tabla-fija"
PS_FILTRADO=$(PS_REAL_PRUEBA="$PS_DIR/tabla-fija" ps -eo pid=,args= -ww)
check_igual "ps de la prueba: de un ajeno y uno de la corrida, queda este" \
  "102 bash $TMP/claude -p --model modelo-x" "$PS_FILTRADO"
printf 'nota ps de la prueba (watch-test): de un claude -p ajeno y uno de la corrida queda: %s\n' \
  "${PS_FILTRADO:-ninguno}"
check_igual "ps de la prueba: el ajeno fijo estaba en el listado y quedó escondido" 1 \
  "$([ -e "$TMP/fijo-escondido" ] && echo 1 || echo 0)"
printf 'nota ps de la prueba (watch-test): cada listado -e lleva el ajeno fijo "99990 claude -p --model fable"\n'

# Caso normal: muere por cuota, espera a la hora del aviso y vuelve a correr.
corre_doble 1
check_log "línea de pausa por cuota" 'cuota agotada: pr-review-9-abc1234 en pausa hasta [0-9T:+-]+'
check_log "línea de reanudación" 'cuota reanudada: relanzando pr-review-9-abc1234'
check_log "la skill relanzada terminó bien" 'pr-review-9-abc1234 terminado'
check_igual "la skill se lanzó dos veces" 2 "$LLAMADAS"
# Durante la pausa la entrada de `launched` se reescribe como `cuota:<clave>` y
# al relanzar vuelve a su forma: así el bucle no lanza una segunda copia y la
# entrada tampoco impide el relanzamiento.
check_igual "launched restituido tras el relanzamiento" "revisar:9:abc1234" \
  "$(tr '\n' ' ' <"$LAUNCHED_FILE" 2>/dev/null | sed 's/ *$//')"

# Aviso sin hora legible: espera fija documentada y relanza igual.
corre_doble 1 "You have hit your usage limit. Try again later."
check_log "espera fija sin hora de reinicio" 'sin hora de reinicio legible en el aviso; espera fija de 2s'
check_igual "relanzada tras la espera fija" 2 "$LLAMADAS"

# Un solo relanzamiento en curso por skill y PR: si la entrada ya está en
# pausa, la segunda caída por cuota no programa otra espera.
PRESEED="cuota:revisar:9:abc1234" corre_doble 1
check_log "no se duplica el relanzamiento" 'ya tiene un relanzamiento programado; no se duplica'
check_igual "la skill se lanzó una sola vez" 1 "$LLAMADAS"

# Tope de intentos: con dos permitidos, el tercero no se programa.
RETRIES=2 corre_doble 9
check_log "tope de intentos alcanzado" 'cuota agotada: pr-review-9-abc1234 sin más intentos \(tope de 2\)'
check_igual "no pasa del tope" 2 "$LLAMADAS"

# --- Error transitorio de la API antes del primer turno (DEVKIT-124) --------
# Mismo doble que la cuota, pero con un 529 y turnos=1/costo=0 (los valores
# por defecto de DEVKIT_TEST_FAIL_TURNS/DEVKIT_TEST_FAIL_COST): un fallo antes
# de que el agente trabajara. `TRANSIENT_WAITS_OVERRIDE=1,1,1` deja las tres
# esperas en un segundo cada una, así la prueba no tarda 22 minutos de verdad.

# 529 en el turno 1: reintenta y, a diferencia de la cuota, la clave no
# queda con su forma normal mientras el reintento espera -launched() la ve
# ocupada como "transitorio:<clave>", no como "<clave>"- y termina marcada
# como cualquier lanzamiento normal una vez que el reintento tiene éxito
# (DEVKIT-124, criterio de aceptación 1). La primera espera se estira a 2s
# (las otras quedan en 1s) para poder leer el estado intermedio antes de que
# el reintento se dispare; se lanza en segundo plano porque `corre_doble` es
# síncrona y no deja mirar nada hasta que termina todo el intento.
dir529=$(mktemp -d -p "$TMP")
mkdir -p "$dir529/run"
echo "revisar:9:abc1234" > "$dir529/run/launched"
OUT="$dir529/watch.log"
DEVKIT_TEST_COUNT="$dir529/llamadas" DEVKIT_TEST_FAILS=1 DEVKIT_TEST_MSG="API Error: 529 Overloaded" \
DEVKIT_TEST_SLEEP=0 DEVKIT_TEST_RESULT=listo DEVKIT_TEST_FAIL_TURNS=1 DEVKIT_TEST_FAIL_COST=0 \
DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$dir529/run" DEVKIT_WS="$dir529" \
DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
DEVKIT_ROLES_FILE="" DEVKIT_NOTION_BIN="" DEVKIT_TASK_BLOCK_BIN="" \
DEVKIT_WATCH_QUOTA_MIN_WAIT=1 DEVKIT_WATCH_QUOTA_WAIT=2 DEVKIT_WATCH_QUOTA_RETRIES=3 \
DEVKIT_WATCH_TRANSIENT_WAITS=2,1,1 \
DEVKIT_WATCH_SKILL_TIMEOUT=1200 DEVKIT_WATCH_SKILL_POLL=5 \
  bash "$WATCH" --run-skill pr-review-9-abc1234 "/pr-review 9" "revisar:9:abc1234" "" >"$OUT" 2>&1 &
pid529=$!
for ((i = 0; i < 200; i++)); do
  grep -qE 'reintento 1/3 por error transitorio' "$OUT" 2>/dev/null && break
  sleep 0.05
done
check_log "línea de reintento 1/3 por error transitorio" \
  'pr-review-9-abc1234 reintento 1/3 por error transitorio de la API, en 2s'
check_igual "durante la espera, la clave exacta no está lanzada" "" \
  "$(grep -xF 'revisar:9:abc1234' "$dir529/run/launched" 2>/dev/null)"
check_igual "durante la espera, launched() la ve ocupada como transitoria" "transitorio:revisar:9:abc1234" \
  "$(tr '\n' ' ' <"$dir529/run/launched" 2>/dev/null | sed 's/ *$//')"
wait "$pid529"
# Éxito en el segundo intento: flujo normal, run_skill termina bien.
check_log "la skill relanzada tras el 529 terminó bien" 'pr-review-9-abc1234 terminado'
check_igual "la skill se lanzó dos veces (con el reintento)" 2 "$(cat "$dir529/llamadas" 2>/dev/null || echo 0)"
check_igual "tras el éxito, la clave queda marcada como un lanzamiento normal" "revisar:9:abc1234" \
  "$(tr '\n' ' ' <"$dir529/run/launched" 2>/dev/null | sed 's/ *$//')"

# Cuatro fallos seguidos: tres reintentos (2, 5 y 15 min por defecto, acá
# 1s) y al cuarto fallo deja de reintentar (criterio de aceptación 2). Cada
# nivel del reintento se agenda desde el subshell del nivel anterior, así que
# el `wait` del hook solo alcanza al primero: se sondea el resto.
TRANSIENT_WAITS_OVERRIDE=1,1,1 corre_doble 9 "API Error: 529 Overloaded"
# 30 s de tope: tres esperas de 1 s más cuatro ejecuciones no caben en los 5 s
# por defecto con la máquina cargada; sale en cuanto llega la cuarta llamada.
if ! esperar_llamadas 4 300; then
  printf 'FAIL %-58s no llegó a las 4 llamadas\n' "cuatro intentos en total (uno más tres reintentos)"
  fail=1
fi
# Espera la línea del tope en vez de un `sleep` fijo: run_skill sigue
# trabajando (ALARMA, work_state) después de la 4a llamada.
for ((i = 0; i < 300; i++)); do
  grep -qE 'sin más reintentos por error transitorio de la API' "$OUT" 2>/dev/null && break
  sleep 0.1
done
check_log "tope de reintentos por error transitorio" \
  'pr-review-9-abc1234 sin más reintentos por error transitorio de la API \(tope de 3\)'
check_igual "cuatro intentos en total (uno más tres reintentos)" 4 "$LLAMADAS"

# Un fallo con turnos = 5 no es transitorio -el agente sí llegó a trabajar-,
# así que no reintenta aunque el texto hable de un 529 (criterio de
# aceptación 1, segunda mitad).
TRANSIENT_WAITS_OVERRIDE=1,1,1 DEVKIT_TEST_FAIL_TURNS=5 corre_doble 1 "API Error: 529 Overloaded"
check_igual "turnos = 5 no reintenta" 1 "$LLAMADAS"
check_igual "sin línea de reintento con turnos = 5" 0 "$(grep -c 'reintento' "$OUT")"

# El timeout de Claude Code dice "Request timed out", no "timeout": también
# debe reintentar (DEVKIT-124, H2).
TRANSIENT_WAITS_OVERRIDE=1,1,1 corre_doble 1 "API Error: Request timed out."
check_log "reintento por 'timed out' (no solo 'timeout')" \
  'pr-review-9-abc1234 reintento 1/3 por error transitorio de la API, en 1s'
check_igual "la skill se lanzó dos veces con 'timed out'" 2 "$LLAMADAS"

# --- devkit-run como único punto de lanzamiento (DEVKIT-45/DEVKIT-54) ------
# run_skill delega en devkit-run.sh, que resuelve modelo y esfuerzo por rol
# desde roles.toml; pr-review siempre cae en el rol "revision" (el segundo
# modelo de la lista `frontera`, DEVKIT-72), sin importar el Tipo de la card.
corre_doble 0
check_log "la línea de resumen trae el modelo del rol de revisión" \
  'modelo=opus esfuerzo=high'
# DEVKIT-57: la línea "lanzando" con origen, prompt y log, que lee
# `devkit-run --estado`.
check_log "run_skill deja la línea lanzando con origen, modelo y esfuerzo" \
  'pr-review-9-abc1234 lanzando \(origen=bucle\) modelo=opus esfuerzo=high ronda=-: "/pr-review 9" log=[^ ]+/pr-review-9-abc1234\.log$'

# --- Transcripción del claude -p real, junto al log (DEVKIT-102) -----------
# `guardar_transcripcion` (dentro de `run_skill`) copia el primer turno de
# usuario y el resultado del `.jsonl` de sesión real -el mismo que hubo que
# rastrear a mano para diagnosticar el PR 68- a
# `$RUN_DIR/<nombre>-transcript.jsonl`. `DEVKIT_CLAUDE_PROJECTS_DIR` apunta a
# un directorio de prueba en vez de `~/.claude/projects`.
trans_dir=$(mktemp -d -p "$TMP")
trans_slug=$(printf '%s' "$trans_dir" | tr '/' '-')
mkdir -p "$trans_dir/proyectos/$trans_slug" "$trans_dir/run"
cat >"$trans_dir/proyectos/$trans_slug/11111111-1111-1111-1111-111111111111.jsonl" <<'FIN'
{"type":"user","message":{"role":"user","content":"<command-message>task-fix</command-message>\n<command-args>DEVKIT-94\n67\thttps://github.com/o/r/pull/67\tDEVKIT-93 otro PR</command-args>"}}
{"type":"assistant","message":{"role":"assistant","content":"trabajando"}}
FIN
TRANS_DOBLE="$TMP/claude-transcripcion"
cat >"$TRANS_DOBLE" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":4,"session_id":"11111111-1111-1111-1111-111111111111"}\n'
FIN
chmod +x "$TRANS_DOBLE"
DEVKIT_CLAUDE_BIN="$TRANS_DOBLE" DEVKIT_RUN_DIR="$trans_dir/run" DEVKIT_WS="$trans_dir" \
  DEVKIT_CLAUDE_PROJECTS_DIR="$trans_dir/proyectos" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
  bash "$WATCH" --run-skill "task-fix-68-abc1234" "/task-fix DEVKIT-94" "fix:68:abc1234" >/dev/null 2>&1
check_igual "transcripción: el archivo aparece junto al log" 1 \
  "$([ -f "$trans_dir/run/task-fix-68-abc1234-transcript.jsonl" ] && echo 1 || echo 0)"
check_igual "transcripción: trae el primer mensaje de usuario, argumento incluido" 1 \
  "$(grep -c 'DEVKIT-94.*67.*pull/67.*DEVKIT-93' "$trans_dir/run/task-fix-68-abc1234-transcript.jsonl" 2>/dev/null)"
check_igual "transcripción: trae el resultado (num_turns)" 1 \
  "$(grep -c '"num_turns":4' "$trans_dir/run/task-fix-68-abc1234-transcript.jsonl" 2>/dev/null)"
check_igual "transcripción: dos líneas, no la sesión entera" 2 \
  "$(wc -l <"$trans_dir/run/task-fix-68-abc1234-transcript.jsonl" 2>/dev/null | tr -d ' ')"

# Sin session_id en el resultado -un `claude -p` viejo, o uno que murió antes
# de terminar la respuesta-: no hay nada que copiar, y no debe fallar por eso.
TRANS_DOBLE_SIN_SESION="$TMP/claude-sin-sesion"
cat >"$TRANS_DOBLE_SIN_SESION" <<'FIN'
#!/usr/bin/env bash
printf '{"result":"listo","total_cost_usd":0.02,"num_turns":4}\n'
FIN
chmod +x "$TRANS_DOBLE_SIN_SESION"
DEVKIT_CLAUDE_BIN="$TRANS_DOBLE_SIN_SESION" DEVKIT_RUN_DIR="$trans_dir/run" DEVKIT_WS="$trans_dir" \
  DEVKIT_CLAUDE_PROJECTS_DIR="$trans_dir/proyectos" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
  bash "$WATCH" --run-skill "task-fix-70-sinsesion" "/task-fix DEVKIT-70" "fix:70:sinsesion" >/dev/null 2>&1
check_igual "transcripción: sin session_id no revienta ni deja archivo" 0 \
  "$([ -e "$trans_dir/run/task-fix-70-sinsesion-transcript.jsonl" ] && echo 1 || echo 0)"

# --- review-prep.sh sin nada que revisar (DEVKIT-93) -------------------------
# `run_claude` corta con rc=3 antes de llamar a `claude -p`; `run_skill` debe
# leerlo como un cierre normal (sin ALARMA, sin reintento de cuota) y no como
# un error. Un PR de seis líneas de documentación pagó 33 turnos en Opus solo
# en "ya revisado" (DEVKIT-74); este es el caso que ya no debe costar nada.
REVIEW_PREP_NADA="$TMP/review-prep-nada"
cat >"$REVIEW_PREP_NADA" <<'FIN'
#!/usr/bin/env bash
echo "ya revisado en abc123"
exit 3
FIN
chmod +x "$REVIEW_PREP_NADA"
REVIEW_PREP_OVERRIDE="$REVIEW_PREP_NADA" corre_doble 0
check_log "nada que revisar: el motivo queda en watch.log sin ALARMA" \
  'pr-review-9-abc1234 no lanzó: nada que revisar \(ya revisado en abc123\)'
check_igual "nada que revisar: sin ALARMA en el log" 0 "$(grep -c ALARMA "$OUT")"
check_igual "nada que revisar: no llamó a claude -p (cero turnos de Opus)" 0 "$LLAMADAS"

# Un comentario humano con acentos de más de 120 bytes: el corte es por
# caracteres, así que la línea sigue siendo UTF-8 válido y --estado la muestra.
NOMBRE=fix-humano-9 PROMPT="/task-fix DEVKIT-9 $(printf 'á%.0s' $(seq 1 80))" corre_doble 0
check_igual "prompt acentuado largo: la línea lanzando es UTF-8 válido" 0 \
  "$(iconv -f UTF-8 -t UTF-8 "$OUT" >/dev/null 2>&1; echo $?)"
check_igual "prompt acentuado largo: devkit-run --estado lo muestra" 1 \
  "$(DEVKIT_WATCH_LOG="$OUT" DEVKIT_RUN_DIR="$(dirname "$OUT")/run" bash "$HERE/devkit-run.sh" --estado 2>&1 \
    | grep -c 'DEVKIT-9')"

# --- Presupuesto de turnos, meta que avisa sin bloquear (DEVKIT-94, DEVKIT-105)
# `run_skill` lanza pr-review con `devkit-run.sh --sync`, no con `--worker`:
# `presupuesto.<skill>` de roles.toml solo cortaba en `--worker` (task-start
# manual, task-close, epic-plan) y aquí se quedaba solo como aviso en la
# línea de resumen (H1 del informe sobre el PR #68). DEVKIT-105 quitó el
# corte por completo -exceder el presupuesto nunca bloquea la card, es una
# meta de optimización- así que ahora las dos rutas terminan igual: ALARMA en
# watch.log y un comentario en la card, sin llamar a task-block.sh. roles.toml
# real del template, con `presupuesto.pr-review` bajado a 1: el doble de
# `claude` de arriba siempre responde `num_turns=3`, así que lo excede.
# `/pr-review 9` no trae la Clave en el prompt (a diferencia de
# task-fix/task-document): CLAVE_OVERRIDE reproduce lo que `watch.sh` le
# pasaría desde el título del PR.
ROLES_PRESUPUESTO="$TMP/roles-presupuesto-pr-review.toml"
sed -E 's/^presupuesto\.pr-review = [0-9]+/presupuesto.pr-review = 1/' \
  "$HERE/../agents/roles.toml" > "$ROLES_PRESUPUESTO"
COMENTARIOS_PRESUPUESTO="$TMP/comentarios-presupuesto"
NOTION_PRESUPUESTO="$TMP/notion-presupuesto"
cat >"$NOTION_PRESUPUESTO" <<FIN
#!/usr/bin/env bash
case "\$1" in
  card) printf '{"id":"card-9","clave":"%s","estado":"Revisión automática"}\n' "\$2" ;;
  comentar) printf '%s\t%s\n' "\$2" "\$3" >>"$COMENTARIOS_PRESUPUESTO" ;;
esac
FIN
chmod +x "$NOTION_PRESUPUESTO"
BLOQUEO_PRESUPUESTO="$TMP/task-block-presupuesto"
cat >"$BLOQUEO_PRESUPUESTO" <<'FIN'
#!/usr/bin/env bash
printf '%s|' "$@" >"$DEVKIT_TEST_BLOQUEO"
FIN
chmod +x "$BLOQUEO_PRESUPUESTO"
BLOQUEO_PRESUPUESTO_LOG="$TMP/bloqueo-presupuesto.args"
rm -f "$BLOQUEO_PRESUPUESTO_LOG" "$COMENTARIOS_PRESUPUESTO"
ROLES_OVERRIDE="$ROLES_PRESUPUESTO" NOTION_OVERRIDE="$NOTION_PRESUPUESTO" \
  BLOCK_OVERRIDE="$BLOQUEO_PRESUPUESTO" CLAVE_OVERRIDE="DEVKIT-9" \
  DEVKIT_TEST_BLOQUEO="$BLOQUEO_PRESUPUESTO_LOG" corre_doble 0
check_igual "presupuesto: la ALARMA de exceso queda en el watch.log real" 1 \
  "$(grep -coE 'ALARMA: presupuesto excedido \(3 turnos, presupuesto 1\)' "$RUN_WATCH_LOG" 2>/dev/null)"
check_igual "presupuesto: no llama a task-block.sh" "" \
  "$(cat "$BLOQUEO_PRESUPUESTO_LOG" 2>/dev/null)"
check_igual "presupuesto: comenta en la Clave que pasó watch.sh, no la del prompt" "card-9" \
  "$(cut -f1 "$COMENTARIOS_PRESUPUESTO" 2>/dev/null)"
check_igual "presupuesto: el comentario cita el presupuesto y los turnos usados" 1 \
  "$(grep -coE 'Presupuesto excedido: 3 turnos contra 1 en pr-review; el ciclo sigue' "$COMENTARIOS_PRESUPUESTO" 2>/dev/null)"
ROLES_OVERRIDE="" NOTION_OVERRIDE="" BLOCK_OVERRIDE="" CLAVE_OVERRIDE=""

# --- Costo total del ciclo de un PR (DEVKIT-45) ------------------------------
# cycle_cost suma "costo=" de todas las líneas de un PR en watch.log, no solo
# la del último task-close: una card puede pasar por varias rondas.
CYCLE_LOG=$(mktemp -p "$TMP")
cat >"$CYCLE_LOG" <<'FIN'
2026-09-15T10:00:00Z pr-review-31-a1b2c3d terminado: modelo=claude-opus-5 esfuerzo=high costo=0.10 turnos=5 :: revisado
2026-09-15T10:05:00Z task-fix-31-a1b2c3d terminado: modelo=claude-sonnet-5 esfuerzo=medium costo=0.20 turnos=8 :: corregido
2026-09-15T10:10:00Z pr-review-31-e4f5g6h terminado: modelo=claude-opus-5 esfuerzo=high costo=0.15 turnos=4 :: revisado otra vez
2026-09-15T10:20:00Z task-close-31 terminado: modelo=claude-haiku-4-5-20251001 esfuerzo=low costo=0.01 turnos=2 :: cerrada
2026-09-15T09:00:00Z pr-review-310-zzzzzzz terminado: modelo=claude-opus-5 esfuerzo=high costo=9.00 turnos=1 :: otro PR, no debe sumar
2026-09-15T10:25:00Z task-fix-31-humano-20260915T102500Z terminado: modelo=claude-sonnet-5 esfuerzo=medium costo=0.05 turnos=3 :: comentario humano
FIN
CYCLE_TOTAL=$(bash "$WATCH" --cycle-cost 31 "$CYCLE_LOG")
check_igual "costo total del ciclo suma todas las rondas del PR" "0.5100" "$CYCLE_TOTAL"

CYCLE_EMPTY=$(bash "$WATCH" --cycle-cost 999 "$CYCLE_LOG")
check_igual "costo del ciclo de un PR sin líneas es 0" "0.0000" "$CYCLE_EMPTY"

# --- Monitoreo mínimo sin modelo: las cuatro alarmas (DEVKIT-46) ------------
# Un caso por alarma, sin gastar cuota ni tocar GitHub: las tres primeras
# contra el doble de `claude` de más arriba; la cuarta, contra la decisión
# pura `orphan_branch_alarm` vía el hook `--orphan-branch`.

# 1. Skill que termina con error, sin relación con la cuota: no dispara el
# relanzamiento (queda para ver en el log), solo la alarma.
corre_doble 1 "Error: algo se rompió, sin relación con la cuota"
check_log "alarma por skill con error" 'ALARMA: pr-review-9-abc1234 terminó con error \(rc=1\)'
check_igual "un error que no es de cuota no reintenta" 1 "$LLAMADAS"

# 1b. DEVKIT-247: ese mismo corte -ni cuota, ni transitorio, ni tope de
# tiempo- no puede dejar la card flotando en Revisión automática esperando un
# veredicto que pr-review nunca publicó. `run_skill` debe bloquearla con
# `--skill-crash`, con el motivo nombrando la skill y la última línea real
# del log.
BLOCK_CRASH="$TMP/task-block-crash"
CRASH_ARGS="$TMP/crash-args"
cat >"$BLOCK_CRASH" <<FIN
#!/usr/bin/env bash
printf '%s|' "\$@" >"$CRASH_ARGS"
FIN
chmod +x "$BLOCK_CRASH"
rm -f "$CRASH_ARGS"
BLOCK_OVERRIDE="$BLOCK_CRASH" CLAVE_OVERRIDE=DEVKIT-247 \
  corre_doble 1 "Error: algo se rompió, sin relación con la cuota"
check_igual "un error real (no cuota/transitorio/tope) bloquea la card (DEVKIT-247)" \
  "DEVKIT-247" "$(cut -d'|' -f1 "$CRASH_ARGS" 2>/dev/null)"
check_igual "el motivo del bloqueo nombra la skill que falló" 1 \
  "$(cut -d'|' -f2 "$CRASH_ARGS" 2>/dev/null | grep -c 'devkit-run: pr-review')"
check_igual "el motivo del bloqueo trae la última línea real del log" 1 \
  "$(cut -d'|' -f2 "$CRASH_ARGS" 2>/dev/null | grep -c 'algo se rompió, sin relación con la cuota')"

# 2. Skill que supera el límite de tiempo mientras sigue corriendo: el doble
# duerme más que DEVKIT_WATCH_SKILL_TIMEOUT, sondeado cada DEVKIT_WATCH_SKILL_POLL.
DEVKIT_TEST_SLEEP=2 DEVKIT_WATCH_SKILL_TIMEOUT=1 DEVKIT_WATCH_SKILL_POLL=1 corre_doble 0
check_log "alarma por skill que excede el tiempo límite" \
  'ALARMA: pr-review-9-abc1234 lleva [0-9]+ min corriendo \(límite 1s\)'

# --- Tope duro de tiempo (DEVKIT-185) ---------------------------------------
# A diferencia de SKILL_TIMEOUT, que solo avisa, DEVKIT_WATCH_SKILL_KILL sí
# mata el árbol con `detener_arbol` (mismo mecanismo del modo alto,
# DEVKIT-137). Se reintenta una vez y el segundo corte bloquea la card
# (DEVKIT-380). El doble duerme mucho más que el tope (2s aquí, muy por
# debajo del real de 3600s) para que la prueba no tarde; SKILL_TIMEOUT queda
# muy por encima para no mezclar su propia alarma de "lento" con la de la
# matada.
COMENTARIOS_MATADA="$TMP/comentarios-matada"
NOTION_MATADA="$TMP/notion-matada"
cat >"$NOTION_MATADA" <<FIN
#!/usr/bin/env bash
case "\$1" in
  card) printf '{"id":"card-185","clave":"%s","estado":"Revisión automática"}\n' "\$2" ;;
  comentar) printf '%s\t%s\n' "\$2" "\$3" >>"$COMENTARIOS_MATADA" ;;
esac
FIN
chmod +x "$NOTION_MATADA"
rm -f "$COMENTARIOS_MATADA"
# PRESEED: en el bucle real, quien llama a `run_skill` (`caso_fix`/
# `caso_revisar`/`caso_fix_humano`) ya marcó la clave en `launched` antes de
# invocarlo -acá se reproduce eso a mano, ya que `--run-skill` la salta-, para
# comprobar que el corte por tope de tiempo no la desmarca (a diferencia del
# corte por modo alto, que sí la libera).
BLOQUEO_MATADA="$TMP/task-block-matada"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$TMP/bloqueos-matada" >"$BLOQUEO_MATADA"
chmod +x "$BLOQUEO_MATADA"
rm -f "$TMP/bloqueos-matada"
# Anota si los hijos de cada intento heredan TOPE_INTENTO.
PREP_MATADA="$TMP/review-prep-matada"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${TOPE_INTENTO:-sin}" >>"%s"\nexec "%s" "$@"\n' \
  "$TMP/tope-heredado" "$REVIEW_PREP_DOBLE" >"$PREP_MATADA"
chmod +x "$PREP_MATADA"
rm -f "$TMP/tope-heredado"
PRESEED="revisar:9:abc1234" \
DEVKIT_TEST_SLEEP=20 DEVKIT_WATCH_SKILL_TIMEOUT=100 DEVKIT_WATCH_SKILL_POLL=1 DEVKIT_WATCH_SKILL_KILL=2 \
  REVIEW_PREP_OVERRIDE="$PREP_MATADA" \
  NOTION_OVERRIDE="$NOTION_MATADA" CLAVE_OVERRIDE="DEVKIT-185" BLOCK_OVERRIDE="$BLOQUEO_MATADA" corre_doble 0
check_igual "tope de tiempo: el reintento no exporta TOPE_INTENTO a sus hijos" "sin sin" \
  "$(tr '\n' ' ' <"$TMP/tope-heredado" 2>/dev/null | sed 's/ *$//')"
REVIEW_PREP_OVERRIDE=""
check_log "tope de tiempo: watch_long_running deja su propia ALARMA al matar" \
  'ALARMA: pr-review-9-abc1234 matada a los [0-9]+ min \(tope de tiempo, límite 2s\)'
check_log "tope de tiempo: la línea de cierre queda como error con la cuña para el monitor" \
  'ALARMA: pr-review-9-abc1234 terminó con error \(rc=[0-9]+\): tope de tiempo, matada a los [0-9]+ min'
check_igual "tope de tiempo: reintenta una sola vez" 2 "$LLAMADAS"
check_log "tope de tiempo: el reintento tiene su propio log" \
  'pr-review-9-abc1234-tope lanzando \(origen=bucle\)'
check_igual "tope de tiempo: el segundo corte bloquea la card, una vez" 1 \
  "$(grep -cE '^DEVKIT-185 .*murió dos veces por tope de tiempo.*dk pr-review 9' "$TMP/bloqueos-matada" 2>/dev/null)"
check_igual "tope de tiempo: el sha queda marcado, sin relanzo desde el sondeo" \
  "revisar:9:abc1234" "$(tr '\n' ' ' <"$LAUNCHED_FILE" 2>/dev/null | sed 's/ *$//')"
check_igual "tope de tiempo: comenta en la Clave pasada por watch.sh" "card-185" \
  "$(cut -f1 "$COMENTARIOS_MATADA" 2>/dev/null)"
check_igual "tope de tiempo: el primer corte comenta la causa, la duración y que reintenta" 1 \
  "$(grep -coE 'Skill matada por tope de tiempo: pr-review llevaba [0-9]+ min corriendo \(límite 2s, DEVKIT_WATCH_SKILL_KILL\)\. Se reintenta una vez' "$COMENTARIOS_MATADA" 2>/dev/null)"
NOTION_OVERRIDE="" CLAVE_OVERRIDE="" BLOCK_OVERRIDE=""

# 3. `result` que termina en pregunta en vez de resolver en un estado
# observable (el defecto de DEVKIT-17/26/40 que AGENTS.md prohíbe).
DEVKIT_TEST_RESULT='¿Sigo con esto?' corre_doble 0
check_log "alarma por result que termina en pregunta" \
  'ALARMA: pr-review-9-abc1234 terminó con una pregunta abierta'

# 3b. DEVKIT-77: el mismo camino (`--sync` -> `pregunta_abierta` vía
# `devkit-run --pregunta-abierta`) también alarma un cierre que no termina en
# "?", como el incidente real de DEVKIT-63.
DEVKIT_TEST_RESULT='Terminé de revisar el conflicto. ¿Cómo quieres que siga? Antes de tocar nada, prefiero confirmarlo contigo.' corre_doble 0
check_log "alarma por result con pregunta que no termina en ?" \
  'ALARMA: pr-review-9-abc1234 terminó con una pregunta abierta'

# 4. Rama de una card sin PR y sin skill viva hace más de
# DEVKIT_WATCH_ORPHAN_AGE segundos (1800 por defecto, sin sobreescribir aquí).
# check_orphan <nombre> <esperado si|no> <edad> <tiene PR> <skill viva>
check_orphan() {
  local name=$1 want=$2 got
  got=$(bash "$WATCH" --orphan-branch "$3" "$4" "$5")
  if [ "$got" = "$want" ]; then
    printf 'ok   %-58s %s\n' "$name" "$got"
  else
    printf 'FAIL %-58s esperado %s, obtenido %s\n' "$name" "$want" "${got:-<vacío>}"
    fail=1
  fi
}
check_orphan "rama vieja, sin PR, sin skill viva: huérfana" si 1900 no no
check_orphan "rama vieja, sin PR, pero con skill viva: no es huérfana" no 1900 no si
check_orphan "rama vieja, ya con PR: no es huérfana" no 1900 si no
check_orphan "rama reciente, sin PR, sin skill viva: todavía no" no 1000 no no
check_orphan "rama vieja, PR en borrador, sin skill viva: huérfana" si 1900 borrador no
check_orphan "rama vieja, PR en borrador, con skill viva: no es huérfana" no 1900 borrador si

# 4b. La comprobación entera (DEVKIT-510), vía `--rama-huerfana`: rama con un
# commit viejo, `gh` que aplica el `--jq` real a un PR sintético y `notion.sh`
# que responde el estado de la card.
HUE="$TMP/huerfana"
mkdir -p "$HUE/bin" "$HUE/run"
(
  cd "$HUE" && git init -q ws && cd ws && git symbolic-ref HEAD refs/heads/main
  git config user.email t@t && git config user.name t
  GIT_COMMITTER_DATE="2020-01-01T00:00:00Z" git commit -q --allow-empty -m base
  git checkout -q -b fix/DEVKIT-510-alarma
  GIT_COMMITTER_DATE="2020-01-02T00:00:00Z" git commit -q --allow-empty -m trabajo
)
cat >"$HUE/bin/gh" <<'FIN'
#!/usr/bin/env bash
[ "${3:-}" != --head ] || sleep "${HUE_PAUSA:-0}"
while [ $# -gt 0 ]; do [ "$1" != --jq ] || { jq -r "$2" "$HUE_PRS"; exit; }; shift; done
exit 1
FIN
cat >"$HUE/bin/notion" <<'FIN'
#!/usr/bin/env bash
[ "$1 $2" = "card DEVKIT-510" ] && printf '{"estado":"%s"}\n' "$HUE_ESTADO"
FIN
chmod +x "$HUE/bin/gh" "$HUE/bin/notion"

# huerfana <isDraft: true|false|ninguno> <estado de la card> [viva]
huerfana() {
  case "$1" in
    ninguno) echo '[]' >"$HUE/prs.json" ;;
    *) printf '[{"state":"OPEN","isDraft":%s}]\n' "$1" >"$HUE/prs.json" ;;
  esac
  rm -f "$HUE/run/skill.lock" "$HUE/run/launched"
  (
    # El candado se toma antes de envejecerlo: abrirlo le cambia la fecha.
    if [ "${3:-}" = viva ]; then
      exec 7>"$HUE/run/skill.lock"
      flock 7
      touch -d 2020-01-02T00:00:00Z "$HUE/run/skill.lock"
    fi
    PATH="$HUE/bin:$PATH" DEVKIT_WS="$HUE/ws" DEVKIT_RUN_DIR="$HUE/run" \
      DEVKIT_NOTION_BIN="$HUE/bin/notion" HUE_PRS="$HUE/prs.json" HUE_ESTADO="$2" \
      bash "$WATCH" --rama-huerfana
  )
}
huerfana_alarmas() { huerfana "$@" | grep -c ALARMA; }

check_igual "PR en borrador, card En progreso: la ALARMA nombra rama, Clave y borrador" 1 \
  "$(huerfana true "En progreso" | grep -cE 'ALARMA: rama fix/DEVKIT-510-alarma \(DEVKIT-510\) con el PR en borrador y sin skill viva hace [0-9]+ min')"
check_igual "PR listo: sin alarma" 0 "$(huerfana_alarmas false "En progreso")"
check_igual "PR en borrador con una skill viva: sin alarma" 0 "$(huerfana_alarmas true "En progreso" viva)"
check_igual "PR en borrador, card que no está En progreso: sin alarma" 0 "$(huerfana_alarmas true "Bloqueada")"
check_igual "sin PR: la alarma sigue igual" 1 "$(huerfana ninguno "En progreso" | grep -c '(DEVKIT-510) sin PR y sin skill viva')"

# 4c. El reloj de la alarma (DEVKIT-555): sondear `skill.lock` no lo toca, así
# que la edad sigue creciendo entre pasadas, y cada episodio avisa una vez.
# `hue_pasadas <n>` corre <n> pasadas en un proceso, como el bucle, sin PR y sin
# borrar ni el candado ni `launched`; imprime cuántas veces sonó.
hue_pasadas() {
  echo '[]' >"$HUE/prs.json"
  PATH="$HUE/bin:$PATH" GH_TOKEN=x DEVKIT_WS="$HUE/ws" DEVKIT_RUN_DIR="$HUE/run" \
    HUE_PRS="$HUE/prs.json" bash "$WATCH" --pasada-n "$1" 2>&1 | grep -c 'ALARMA: rama'
}
hue_fecha() { stat -c %Y "$HUE/run/skill.lock"; }

rm -f "$HUE/run/skill.lock" "$HUE/run/launched"
hue_pasadas 1 >/dev/null
check_igual "huérfana: sin candado, la comprobación no lo crea" no \
  "$([ -e "$HUE/run/skill.lock" ] && echo si || echo no)"

rm -f "$HUE/run/launched"; touch -d "2 hours ago" "$HUE/run/skill.lock"
hue_antes=$(hue_fecha)
check_igual "huérfana: candado viejo, tres pasadas, una sola alarma" 1 "$(hue_pasadas 3)"
check_igual "huérfana: la comprobación no cambia la fecha del candado" "$hue_antes" "$(hue_fecha)"
check_igual "huérfana: otro proceso no repite el mismo episodio" 0 "$(hue_pasadas 2)"
touch -d "1 hour ago" "$HUE/run/skill.lock"
check_igual "huérfana: una skill que tomó el candado abre otro episodio" 1 "$(hue_pasadas 2)"
git -C "$HUE/ws" commit -q --allow-empty -m "más trabajo"
touch -d "1 hour ago" "$HUE/run/skill.lock"
check_igual "huérfana: commit reciente, todavía no suena" 0 "$(hue_pasadas 2)"
git -C "$HUE/ws" reset -q --hard HEAD~1

# Bucle ya corriendo: la actividad es de ahora y el umbral se cumple varias
# pasadas después. Cada pasada tarda al menos 1 s por la pausa del doble de
# `gh`, así que en la cuarta la edad ya es de 3 s; la carga solo la alarga.
rm -f "$HUE/run/launched"; touch "$HUE/run/skill.lock"
check_igual "huérfana: suena tras varias pasadas del mismo proceso" 1 \
  "$(HUE_PAUSA=1 DEVKIT_WATCH_ORPHAN_AGE=3 hue_pasadas 5)"

# Un borrador sobre una card que no está En progreso no gasta el episodio.
huerfana true "Bloqueada" >/dev/null
check_igual "huérfana: el borrador suena cuando la card vuelve a En progreso" 1 \
  "$(PATH="$HUE/bin:$PATH" DEVKIT_WS="$HUE/ws" DEVKIT_RUN_DIR="$HUE/run" \
    DEVKIT_NOTION_BIN="$HUE/bin/notion" HUE_PRS="$HUE/prs.json" HUE_ESTADO="En progreso" \
    bash "$WATCH" --rama-huerfana | grep -c ALARMA)"

# 5. Comando que lista los agentes vivos, con PID, Clave y paso (contenido de
# DEVKIT-19). El doble no es `claude`: es el mismo patrón de línea de proceso
# que arma `devkit-run.sh --worker` ("--worker /<skill> <Clave> ..."), así que
# no hace falta lanzar un `claude -p` de verdad para probar el comando.
FAKE_WORKER="$TMP/fake-worker.sh"
# Vive hasta que la prueba lo suelta con `kill`, con 300 s de tope. Espera en un
# `read` del propio bash: matarlo no deja un `sleep` huérfano.
mkfifo "$TMP/fake-suelta"
cat >"$FAKE_WORKER" <<FIN
#!/usr/bin/env bash
exec 3<>"$TMP/fake-suelta"
read -r -t 300 -u 3 _
FIN
chmod +x "$FAKE_WORKER"
# Recién lanzado, el proceso todavía muestra los argumentos de esta prueba.
fake_visible() { ps -o args= -ww -p "$1" 2>/dev/null | grep -qF -- "$FAKE_WORKER --"; }
"$FAKE_WORKER" --worker /task-fix DEVKIT-46 extra "$TMP/fake.log" modelo-x esfuerzo-x 10 &
FAKE_PID=$!
esperar fake_visible "$FAKE_PID"
AGENTES=$(bash "$WATCH" --agentes-vivos)
kill "$FAKE_PID" 2>/dev/null
wait "$FAKE_PID" 2>/dev/null
if printf '%s\n' "$AGENTES" | grep -qE "^${FAKE_PID}[[:space:]]+DEVKIT-46[[:space:]]+task-fix$"; then
  printf 'ok   %-58s %s\n' "agentes-vivos lista PID, Clave y paso" "$FAKE_PID DEVKIT-46 task-fix"
else
  printf 'FAIL %-58s no encontró la línea esperada en: %s\n' "agentes-vivos lista PID, Clave y paso" "$AGENTES"
  fail=1
fi

# Lo que lanza el bucle corre con `--sync`, no con `--worker`: antes de
# DEVKIT-57, --agentes-vivos no lo veía.
"$FAKE_WORKER" --sync /pr-review 41 &
FAKE_PID=$!
esperar fake_visible "$FAKE_PID"
AGENTES=$(bash "$WATCH" --agentes-vivos)
kill "$FAKE_PID" 2>/dev/null
wait "$FAKE_PID" 2>/dev/null
if printf '%s\n' "$AGENTES" | grep -qE "^${FAKE_PID}[[:space:]]+\?[[:space:]]+pr-review$"; then
  printf 'ok   %-58s %s\n' "agentes-vivos ve lo que lanza el bucle (--sync)" "$FAKE_PID pr-review"
else
  printf 'FAIL %-58s no encontró la línea esperada en: %s\n' "agentes-vivos ve lo que lanza el bucle (--sync)" "$AGENTES"
  fail=1
fi

# Sin agentes vivos: mensaje claro y código 0 (DEVKIT-50; antes salía sin
# texto). Se fuerza con un `ps` de mentira, primero en PATH, porque el propio
# proceso de esta prueba puede correr dentro de un `devkit-run --worker` de
# verdad.
FAKE_PS_DIR="$TMP/fake-ps"
mkdir -p "$FAKE_PS_DIR"
cat >"$FAKE_PS_DIR/ps" <<'FIN'
#!/usr/bin/env bash
echo "  PID COMMAND"
FIN
chmod +x "$FAKE_PS_DIR/ps"
AGENTES_VACIO=$(PATH="$FAKE_PS_DIR:$PATH" bash "$WATCH" --agentes-vivos)
RC_VACIO=$?
if [ "$RC_VACIO" -eq 0 ] && [ "$AGENTES_VACIO" = "sin agentes vivos" ]; then
  printf 'ok   %-58s %s\n' "agentes-vivos sin agentes: mensaje claro y rc 0" "$AGENTES_VACIO"
else
  printf 'FAIL %-58s rc=%s salida=%s\n' "agentes-vivos sin agentes: mensaje claro y rc 0" "$RC_VACIO" "$AGENTES_VACIO"
  fail=1
fi

# --- Cierre y bloqueo en bash, documentación al aprobar (DEVKIT-55) --------
# Ciclo completo OK -> documentar -> merge -> cerrar, sin GitHub ni Notion:
# un `gh` de mentira en PATH, un doble de notion.sh que responde desde
# archivos y anota cada llamada, y un doble de devkit-run.sh que anota los
# lanzamientos. task-close.sh y task-block.sh son los reales.
CICLO="$TMP/ciclo"
mkdir -p "$CICLO/bin" "$CICLO/notion" "$CICLO/gh" "$CICLO/ws/.devkit" "$CICLO/run"
printf '[devkit]\nproject = "DEVKIT"\n' >"$CICLO/ws/.devkit/devkit.toml"

cat >"$CICLO/notion.sh" <<'FIN'
#!/usr/bin/env bash
d=$FAKE_NOTION
printf '%s\n' "$*" >>"$d/llamadas"
case "$1" in
  card) cat "$d/card-$2.json" 2>/dev/null || exit 1 ;;
  pagina) cat "$d/pagina-$2.json" 2>/dev/null || exit 1 ;;
  hijas) cat "$d/hijas-$2.json" 2>/dev/null || exit 1 ;;
  documentacion) cat "$d/doc-$2.json" 2>/dev/null || exit 1 ;;
  criterios) cat "$d/criterios-$2.txt" 2>/dev/null ;;
  set|comentar) ;;
  crear-tarea) cat >"$d/crear-tarea-cuerpo"; echo '{"id":"hallazgo-1","url":"https://notion.so/hallazgo-1","clave":"DEVKIT-999"}' ;;
  buscar-titulo) cat "$d/buscar-titulo-resultado.json" 2>/dev/null ;;
  *) exit 64 ;;
esac
FIN
cat >"$CICLO/devkit-run.sh" <<'FIN'
#!/usr/bin/env bash
[ "$1" = --otros-agentes ] && exit 0
# `agentes` simula los lanzamientos vivos; `lanzar-falla`, un devkit-run que
# no consigue lanzar (DEVKIT-486).
[ "$1" = --agentes-vivos ] && { cat "$FAKE_NOTION/agentes" 2>/dev/null; exit 0; }
[ ! -f "$FAKE_NOTION/lanzar-falla" ] || { echo "devkit-run: no arrancó"; exit 70; }
printf '%s\n' "$*" >>"$FAKE_NOTION/lanzamientos"
FIN
# Doble de cola.sh (DEVKIT-120): task-close.sh ya no elige la siguiente hija
# por su cuenta, se la pregunta a cola.sh. `$FAKE_NOTION/cola-siguiente`
# controla la respuesta; vacío o ausente, como cola.sh real sin nada que
# sugerir.
cat >"$CICLO/cola.sh" <<'FIN'
#!/usr/bin/env bash
cat "$FAKE_NOTION/cola-siguiente" 2>/dev/null
exit 0
FIN
# Doble de task-document.sh (DEVKIT-92): task-close.sh ya no lanza el agente
# para una card de Nivel Tarea, así que aquí no hace falta un `claude` de
# mentira; basta con anotar la llamada y responder como si hubiera escrito la
# entrada. `$FAKE_NOTION/task-document-falla` simula que no pudo.
cat >"$CICLO/task-document.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE_NOTION/task-document-llamadas"
if [ -f "$FAKE_NOTION/task-document-falla" ]; then
  echo "task-document: fake fallo" >&2
  exit 1
fi
echo "task-document: $1 documentado: https://notion.so/doc-3"
FIN
# gh de mentira: `pr list` devuelve la línea ya formateada que produciría el
# --jq de watch.sh; `pr view` distingue la consulta de watch.sh (solo
# comentarios) de la de task-close.sh (estado y merge commit).
cat >"$CICLO/bin/gh" <<'FIN'
#!/usr/bin/env bash
d=$FAKE_GH
case "$1 $2" in
  "pr list") cat "$d/mergeados" 2>/dev/null ;;
  "pr view") case "$*" in *state*) cat "$d/pr.json" ;; *) jq '{comments}' "$d/pr.json" ;; esac ;;
  "pr comment") printf '%s\n' "$*" >>"$d/comentarios" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$CICLO/notion.sh" "$CICLO/devkit-run.sh" "$CICLO/cola.sh" "$CICLO/task-document.sh" "$CICLO/bin/gh"

# tarea <id> <numero> <estado> <orden> <depende (ids separados por coma)>
tarea() {
  jq -nc --arg id "$1" --argjson n "$2" --arg e "$3" --argjson o "$4" --arg dep "$5" \
    '{id: $id, url: "https://notion.so/\($id)", numero: $n, clave: "DEVKIT-\($n)", estado: $e,
      nivel: "Tarea", prioridad: "alta", orden: $o, pr: null,
      rama: "https://github.com/o/r/tree/feat/DEVKIT-\($n)-algo",
      padre: ["epica-1"], depende: ($dep | split(",") | map(select(. != ""))), documentacion: []}'
}
N="$CICLO/notion"
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
jq -nc '{id: "epica-1", numero: 1, clave: "DEVKIT-1", estado: "En progreso", nivel: "Épica", padre: []}' >"$N/pagina-epica-1.json"
# Tras el cierre, DEVKIT-3 ya figura Hecha entre las hijas. DEVKIT-5 tiene
# menor Orden pero depende de DEVKIT-6, que espera su merge en Lista para
# merge: la siguiente libre es DEVKIT-4.
printf '[%s,%s,%s,%s]' "$(tarea card-3 3 Hecha 1 "")" "$(tarea card-4 4 Lista 3 card-3)" \
  "$(tarea card-5 5 Lista 2 card-6)" "$(tarea card-6 6 "Lista para merge" 2 "")" >"$N/hijas-epica-1.json"
printf '{"id":"doc-3","url":"https://notion.so/doc-3"}' >"$N/doc-card-3.json"

# `ps` sin procesos: la prueba puede correr dentro de un `devkit-run --worker
# /task-start` de verdad, que cola.sh tomaría por una card ya lanzada.
cat >"$CICLO/ps-vacio" <<'FIN'
#!/usr/bin/env bash
exit 0
FIN
chmod +x "$CICLO/ps-vacio"
ciclo_env=(FAKE_NOTION="$N" FAKE_GH="$CICLO/gh" PATH="$CICLO/bin:$PATH"
           DEVKIT_NOTION_BIN="$CICLO/notion.sh" DEVKIT_RUN_BIN="$CICLO/devkit-run.sh"
           DEVKIT_COLA_BIN="$CICLO/cola.sh"
           DEVKIT_TASK_DOCUMENT_BIN="$CICLO/task-document.sh"
           DEVKIT_PS_BIN="$CICLO/ps-vacio"
           DEVKIT_WS="$CICLO/ws" DEVKIT_RUN_DIR="$CICLO/run" DEVKIT_HOY=2026-09-16)

# 1. OK del revisor: el bucle decide documentar.
check "ciclo: OK sin documentar" documentar a1 "$(rev T01 a1 OK)" --

# task-document.sh en bash para la entrada "cambio"; el agente solo si el
# cuerpo del PR trae "Tipo: decisión" (DEVKIT-92, absorbe DEVKIT-83 y
# DEVKIT-84: ya no hay ronda, modelo ni segundo lanzamiento que evitar).
DOC_FAKE="$TMP/task-document-fake"
mkdir -p "$DOC_FAKE"
cat >"$DOC_FAKE/task-document.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DOC_FAKE_LOG"
echo "task-document: $1 documentado: https://notion.so/doc-x"
FIN
chmod +x "$DOC_FAKE/task-document.sh"

corre_documentar() {  # corre_documentar <cuerpo del PR>
  local dir
  dir=$(mktemp -d -p "$TMP")
  OUT="$dir/watch.log"
  DOC_LOG="$dir/doc-llamadas"
  DOC_FAKE_LOG="$DOC_LOG" DEVKIT_TASK_DOCUMENT_BIN="$DOC_FAKE/task-document.sh" \
  DEVKIT_TEST_COUNT="$dir/claude-llamadas" DEVKIT_TEST_FAILS=0 \
  DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
    bash "$WATCH" --documentar 40 DEVKIT-3 a1 "$1" >"$OUT" 2>&1
  CLAUDE_LLAMADAS=$(cat "$dir/claude-llamadas" 2>/dev/null || echo 0)
}

corre_documentar "## Qué cambia
algo"
check_log "ciclo: sin marca, task-document.sh corre en bash" 'task-document-40-a1 terminado: bash ::'
check_igual "ciclo: task-document.sh recibe la Clave y el número de PR" "DEVKIT-3 40" \
  "$(cat "$DOC_LOG" 2>/dev/null)"
check_igual "ciclo: sin marca, no lanza el agente" 0 "$CLAUDE_LLAMADAS"

corre_documentar "Tipo: decisión

## Qué cambia
algo"
check_log "ciclo: con \"Tipo: decisión\", lanza el agente task-document" \
  'task-document-40-a1 lanzando \(origen=bucle\).*"/task-document DEVKIT-3 40"'
check_igual "ciclo: con \"Tipo: decisión\", no llama al script" 0 \
  "$([ -s "$DOC_LOG" ] && echo 1 || echo 0)"
check_igual "ciclo: con \"Tipo: decisión\", el agente corre" 1 "$CLAUDE_LLAMADAS"

# 2. task-document deja su marcador: ya no hay nada que hacer hasta el merge.
check "ciclo: documentado, espera el merge" nada a1 "$(rev T01 a1 OK)" -- "$(doc T02 a1)"

# 3. Merge: el bucle de mergeados cierra con task-close.sh.
MERGED_AT=$(date -u -d '-5 seconds' +%FT%TZ)
# La siguiente card de la cola, para la última comprobación de este bloque
# (DEVKIT-120): el doble de cola.sh responde DEVKIT-4, como antes elegía
# task-next.sh. Se limpia después de usarla para no interferir con el resto
# del ciclo (candados de doc, comentarios sin entrada, marcas de modelo...).
printf 'DEVKIT-4\n' >"$N/cola-siguiente"
printf '40\thttps://github.com/o/r/pull/40\t%s\tDEVKIT-3 algo\n' "$MERGED_AT" >"$CICLO/gh/mergeados"
jq -nc '{state: "MERGED", number: 40, url: "https://github.com/o/r/pull/40", headRefOid: "a1",
         mergeCommit: {oid: "f1"}, comments: [{body: "<!-- devkit-doc sha=a1 -->"}],
         body: "## Card\nhttps://notion.so/card-3\n\nImplementado con opus, esfuerzo high\r\n",
         reviews: [{submittedAt: "T02", body: "<!-- devkit-review sha=a1 verdict=OK -->\nRevisado con fable, esfuerzo high\n## Revisión"},
                   {submittedAt: "T01", body: "<!-- devkit-review sha=a0 verdict=CAMBIOS -->\nRevisado con sonnet, esfuerzo low\n## Revisión"}]}' >"$CICLO/gh/pr.json"
env "${ciclo_env[@]}" bash "$WATCH" --merged-once >"$CICLO/watch.log" 2>&1
OUT="$CICLO/watch.log"
check_log "ciclo: cerrado en bash con la medida desde el merge" 'task-close-40 terminado: bash, cerrado [0-9]+s después del merge'
SEG=$(grep -oE 'cerrado [0-9]+s después' "$OUT" | grep -oE '[0-9]+')
check_igual "ciclo: cerrado en menos de un minuto desde el merge" si "$([ "${SEG:-99}" -lt 60 ] && echo si || echo no)"
check_igual "ciclo: card a Hecha con Cierre y PR" "set card-3 Estado=Hecha Cierre=2026-09-16 PR=https://github.com/o/r/pull/40" \
  "$(grep '^set card-3' "$N/llamadas" | head -1)"
# Las marcas de modelo (DEVKIT-58) salen del cuerpo del PR y del último
# informe por submittedAt, no del primero de la lista.
check_igual "ciclo: comentario con Documentación y marcas de modelo" "comentar card-3 Cerrada. Documentación: https://notion.so/doc-3. Implementado con opus, esfuerzo high. Revisado con fable, esfuerzo high. Cierre sin modelo (task-close.sh)." \
  "$(grep '^comentar card-3' "$N/llamadas" | head -1)"
check_igual "ciclo: marcador devkit-closed con sha y enlace" 1 \
  "$(grep -c 'pr comment 40 --body <!-- devkit-closed sha=f1 -->' "$CICLO/gh/comentarios" 2>/dev/null)"
check_igual "ciclo: lanza la siguiente card de la cola" "task-start DEVKIT-4" \
  "$(tail -1 "$N/lanzamientos" 2>/dev/null)"
: >"$N/cola-siguiente"
# 4. Una segunda pasada no repite el cierre: `launched` lo recuerda.
env "${ciclo_env[@]}" bash "$WATCH" --merged-once >>"$CICLO/watch.log" 2>&1
check_igual "ciclo: una segunda pasada no vuelve a cerrar" 1 "$(grep -c 'task-close-40 terminado' "$OUT")"

# --- Guarda de modo en lanzar_cola (DEVKIT-137, H1 de la revisión sobre el
# PR #103) --------------------------------------------------------------
# En pausa (o en alto), un merge sigue cerrando la card -Hecha, Documentación,
# marcador, limpieza-, pero no debe arrancar la siguiente: la guarda vive
# dentro de `lanzar_cola`, no en el script entero. Antes, `check_merged_prs`
# -> `close_pr` -> task-close.sh -> `lanzar_cola` llamaba a cola.sh igual.
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
printf '{"id":"doc-3","url":"https://notion.so/doc-3"}' >"$N/doc-card-3.json"
jq '.state = "MERGED" | .comments = []' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$N/llamadas"; : >"$N/lanzamientos"
printf 'DEVKIT-4\n' >"$N/cola-siguiente"
printf pausa >"$CICLO/run/modo"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close en pausa: la card cierra igual (Hecha)" "set card-3 Estado=Hecha Cierre=2026-09-16 PR=https://github.com/o/r/pull/40" \
  "$(grep '^set card-3' "$N/llamadas" | head -1)"
check_igual "task-close en pausa: no lanza la siguiente card" 0 \
  "$(grep -c '^task-start' "$N/lanzamientos" 2>/dev/null)"
OUT="$CICLO/run/watch.log"
check_log "task-close en pausa: lanzar_cola avisa el motivo en watch.log" \
  'cola-40 no se llama: modo pausa'
: >"$CICLO/run/modo"

# --- Cierre de PR y pasada del bucle en la misma ventana (DEVKIT-472) -------
# El caso del PR #171: task-close.sh y el bucle eligen la siguiente card antes
# de que exista el worker del otro. El doble de cola.sh deja al primero
# detenido eligiendo y, mientras tanto, corre el segundo. El doble de
# devkit-run deja un "worker" vivo después de volver, como el real.
COIN="$TMP/coincidencia"
mkdir -p "$COIN/ws"
cat >"$COIN/cola" <<'FIN'
#!/usr/bin/env bash
[ -f "$COIN/lanzada" ] && exit 0
if mkdir "$COIN/primero" 2>/dev/null; then
  t=0
  while [ ! -f "$COIN/seguir" ] && [ "$t" -lt 100 ]; do sleep 0.1; t=$((t + 1)); done
fi
echo DEVKIT-4
FIN
cat >"$COIN/devkit-run" <<'FIN'
#!/usr/bin/env bash
[ "$1" = task-start ] || exit 0
printf '%s %s\n' "${DEVKIT_ORIGEN:-}" "$*" >>"$COIN/lanzamientos"
touch "$COIN/lanzada"
sleep 300 >/dev/null 2>&1 &
echo $! >"$COIN/worker"
FIN
chmod +x "$COIN/cola" "$COIN/devkit-run"
# El "worker" vive hasta que la prueba lo suelta, con 300 s de tope.
coin_soltar() { kill "$(cat "$COIN/worker" 2>/dev/null)" 2>/dev/null; }
coin_env=("${ciclo_env[@]}" COIN="$COIN" DEVKIT_COLA_BIN="$COIN/cola" DEVKIT_RUN_BIN="$COIN/devkit-run"
          DEVKIT_RUN_DIR="$COIN/run" DEVKIT_WS="$COIN/ws")
coin_bucle() { env "${coin_env[@]}" bash "$WATCH" --lanzar-cola 40 >>"$COIN/run/watch.log" 2>&1; }
coin_cierre() {
  tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
  env "${coin_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
}
coincidencia() {  # coincidencia <primero> <segundo>
  rm -rf "$COIN/run" "$COIN/primero" "$COIN/seguir" "$COIN/lanzada" "$COIN/lanzamientos" "$COIN/worker"
  mkdir -p "$COIN/run"
  "$1" &
  local primero=$! t=0
  while [ ! -d "$COIN/primero" ] && [ "$t" -lt 100 ]; do sleep 0.1; t=$((t + 1)); done
  "$2"
  touch "$COIN/seguir"
  wait "$primero"
}

coincidencia coin_bucle coin_cierre
check_igual "coincidencia, bucle primero: un solo worker, con origen bucle" \
  "bucle task-start DEVKIT-4" "$(cat "$COIN/lanzamientos" 2>/dev/null)"
check_igual "coincidencia, bucle primero: task-close cede y lo dice" 1 \
  "$(grep -c 'cola-40 cede:' "$COIN/run/watch.log")"
check_igual "coincidencia: el worker vivo no retiene el candado de la cola" "si libre" \
  "$(kill -0 "$(cat "$COIN/worker" 2>/dev/null)" 2>/dev/null && echo si || echo no) $(flock -n "$COIN/run/cola.lock" true && echo libre || echo ocupado)"
coin_soltar

coincidencia coin_cierre coin_bucle
check_igual "coincidencia, task-close primero: un solo worker, con origen task-close" \
  "task-close task-start DEVKIT-4" "$(cat "$COIN/lanzamientos" 2>/dev/null)"
check_igual "coincidencia, task-close primero: el bucle cede y lo dice" 1 \
  "$(grep -c 'cola-40 cede:' "$COIN/run/watch.log")"
coin_soltar
# La tarea de la prueba anterior queda como la dejó el bloque de pausa.
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"

# --- check_merged_prs no hace nada en alto (H4 de la revisión sobre el
# PR #103) ---------------------------------------------------------------
# Cerrar un PR mergeado puede lanzar el agente task-document de una Épica o
# la siguiente card de la cola (dentro de task-close.sh, vía cerrar_epica y
# lanzar_cola); en alto no debe nacer ninguna skill nueva, así que la pasada
# entera se salta, sin marcar `cerrar:<n>` -para que se retome sola, sin
# intervención, en cuanto el bucle vuelva a trabajo.
: >"$N/llamadas"; : >"$N/lanzamientos"
printf '41\thttps://github.com/o/r/pull/41\t%s\tDEVKIT-3 algo\n' "$MERGED_AT" >"$CICLO/gh/mergeados"
printf alto >"$CICLO/run/modo"
env "${ciclo_env[@]}" bash "$WATCH" --merged-once >"$CICLO/merged-alto.log" 2>&1
check_igual "alto: check_merged_prs no cierra nada" "" "$(cat "$N/llamadas" 2>/dev/null)"
check_igual "alto: no marca cerrar:<n>, se reintenta al volver a trabajo" 0 \
  "$(grep -cx 'cerrar:41' "$CICLO/run/launched" 2>/dev/null)"
: >"$CICLO/run/modo"

# Con la sesión de Claude caducada (DEVKIT-388) tampoco: cerrar puede lanzar
# el task-document de una Épica, que moriría sin que nadie lo reintente.
: >"$N/llamadas"; : >"$N/lanzamientos"
printf '1\tOAuth\n' >"$CICLO/run/sesion-caducada"
env "${ciclo_env[@]}" bash "$WATCH" --merged-once >"$CICLO/merged-sesion.log" 2>&1
check_igual "sesión: check_merged_prs no cierra ni lanza nada" "" \
  "$(cat "$N/llamadas" "$N/lanzamientos" 2>/dev/null)"
check_igual "sesión: no marca cerrar:<n>, se cierra al volver la sesión" 0 \
  "$(grep -cx 'cerrar:41' "$CICLO/run/launched" 2>/dev/null)"
rm "$CICLO/run/sesion-caducada"
# La marca que deja un cierre corta antes del PR siguiente.
printf '#!/usr/bin/env bash\necho "$1" >>"%s"\ntouch "%s"\n' \
  "$CICLO/cierres" "$CICLO/run/sesion-caducada" >"$CICLO/close-caduca"
chmod +x "$CICLO/close-caduca"
printf '%s\thttps://github.com/o/r/pull/%s\t%s\tDEVKIT-%s algo\n' \
  42 42 "$MERGED_AT" 3 43 43 "$MERGED_AT" 4 >"$CICLO/gh/mergeados"
env "${ciclo_env[@]}" DEVKIT_TASK_CLOSE_BIN="$CICLO/close-caduca" \
  bash "$WATCH" --merged-once >"$CICLO/merged-sesion.log" 2>&1
check_igual "sesión: la marca puesta a mitad de la pasada corta el resto" "DEVKIT-3" \
  "$(cat "$CICLO/cierres" 2>/dev/null)"
rm "$CICLO/run/sesion-caducada"
: >"$CICLO/gh/mergeados"

# task-close.sh idempotente: card ya Hecha y marcador publicado -> no toca nada.
: >"$N/llamadas"; : >"$N/lanzamientos"; : >"$CICLO/gh/comentarios"
tarea card-3 3 Hecha 1 "" >"$N/card-DEVKIT-3.json"
jq '.comments += [{body: "<!-- devkit-closed sha=f1 -->"}]' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: card ya Hecha no cambia ni lanza nada" "0 0 0" \
  "$(grep -cE '^(set|comentar)' "$N/llamadas") $(wc -l <"$N/lanzamientos" | tr -d ' ') $(wc -l <"$CICLO/gh/comentarios" | tr -d ' ')"

# PR sin merge: no cierra.
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
jq '.state = "OPEN"' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$N/llamadas"
check_igual "task-close: PR no mergeado no cierra" "task-close: PR no mergeado: 40" \
  "$(env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 2>&1 | tail -1)"
jq '.state = "MERGED" | .comments = []' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"

# Sin entrada de Documentación (merge antes de que el bucle documentara, o
# task-document.sh no pudo escribirla): se cierra igual, llamando siempre al
# script -ya no al agente, ni con la guarda por proceso vivo que pedía
# DEVKIT-55 H3, innecesaria con un script bash idempotente (DEVKIT-92)- y el
# comentario dice que sigue faltando.
rm -f "$N/doc-card-3.json"; : >"$N/llamadas"; : >"$N/task-document-llamadas"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: llama a task-document.sh con la Clave y el PR" "DEVKIT-3 https://github.com/o/r/pull/40" \
  "$(cat "$N/task-document-llamadas" 2>/dev/null)"
check_igual "task-close: sin entrada, el comentario dice que falta" 1 \
  "$(grep -c '^comentar card-3 Cerrada. Falta la entrada de Documentación: task-document.sh no pudo escribirla.' "$N/llamadas")"
check_igual "task-close: sin entrada, ALARMA con la Clave en watch.log" 1 \
  "$(grep -c 'ALARMA: DEVKIT-3 llegó a Hecha sin entrada de Documentación' "$CICLO/run/watch.log")"

# PR "Tipo: decisión" aprobado a mano sobre un CAMBIOS (DEVKIT-486): el bucle
# nunca lanzó el agente, así que lo lanza el cierre.
cp "$CICLO/gh/pr.json" "$CICLO/gh/pr-sin-decision.json"
jq '.body = "## Qué cambia\nAlgo.\r\n\r\nTipo: decisión\r\n"' "$CICLO/gh/pr-sin-decision.json" >"$CICLO/gh/pr.json"
cierra_decision() {  # cierra_decision <estado de la card>
  tarea card-3 3 "$1" 1 "" >"$N/card-DEVKIT-3.json"
  : >"$N/llamadas"; : >"$N/lanzamientos"; : >"$CICLO/run/watch.log"
  env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
}
cierra_decision "Lista para merge"
check_igual "task-close: decisión sin entrada, lanza el agente con Clave y PR" "task-document DEVKIT-3 40" \
  "$(grep '^task-document' "$N/lanzamientos")"
check_igual "task-close: decisión sin entrada, queda en watch.log y en el comentario" "1 1" \
  "$(grep -c 'DEVKIT-3 llegó a Hecha sin entrada de Documentación: lanzado el agente' "$CICLO/run/watch.log") $(grep -c '^comentar card-3 Cerrada. Falta la entrada de Documentación: es de decisión' "$N/llamadas")"
# Movida a Hecha a mano antes del cierre: mismo resultado.
cierra_decision Hecha
check_igual "task-close: decisión en card ya Hecha, lanza el agente sin tocar el Estado" "task-document DEVKIT-3 40 0" \
  "$(grep '^task-document' "$N/lanzamientos") $(grep -c '^set ' "$N/llamadas")"
# El agente que el bucle lanzó al OK sigue vivo: no se duplica.
printf -- '-\tDEVKIT-3\ttask-document\n' >"$N/agentes"
cierra_decision "Lista para merge"
check_igual "task-close: con task-document en curso no lanza otro, y lo anota" "0 1" \
  "$(grep -c '^task-document' "$N/lanzamientos") $(grep -c 'DEVKIT-3 llegó a Hecha sin entrada de Documentación: el agente task-document ya está en curso' "$CICLO/run/watch.log")"
rm -f "$N/agentes"
: >"$N/lanzar-falla"
cierra_decision "Lista para merge"
check_igual "task-close: si no puede lanzar el agente, ALARMA y comentario con el comando" "1 1" \
  "$(grep -c 'ALARMA: DEVKIT-3 llegó a Hecha sin entrada de Documentación y no pude lanzar task-document' "$CICLO/run/watch.log") $(grep -c '^comentar card-3 No pude lanzar task-document.*devkit-run task-document DEVKIT-3 40' "$N/llamadas")"
rm -f "$N/lanzar-falla"
mv "$CICLO/gh/pr-sin-decision.json" "$CICLO/gh/pr.json"
# Card ya Hecha sin entrada de un PR ordinario: la escribe el script.
: >"$N/task-document-llamadas"
cierra_decision Hecha
check_igual "task-close: card ya Hecha sin entrada, llama a task-document.sh y deja ALARMA" \
  "DEVKIT-3 https://github.com/o/r/pull/40 1" \
  "$(cat "$N/task-document-llamadas") $(grep -c 'ALARMA: DEVKIT-3 llegó a Hecha sin entrada' "$CICLO/run/watch.log")"

# task-document.sh es idempotente (DEVKIT-92): con la entrada ya escrita para
# el head vigente, task-close.sh lo llama igual -es bash, no cuesta nada- y
# el comentario trae la URL de siempre, sin relanzar ni un agente ni nada más.
printf '{"id":"doc-3","url":"https://notion.so/doc-3"}' >"$N/doc-card-3.json"
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
: >"$N/llamadas"; : >"$N/task-document-llamadas"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: entrada ya escrita, llama igual al script y comenta con su URL" \
  "DEVKIT-3 https://github.com/o/r/pull/40 1" \
  "$(cat "$N/task-document-llamadas" 2>/dev/null) $(grep -c '^comentar card-3 Cerrada. Documentación: https://notion.so/doc-3.' "$N/llamadas")"

# PR sin marcas (anterior a DEVKIT-58, o una sesión interactiva que no las
# escribió): el comentario lo dice, no inventa un modelo.
cp "$CICLO/gh/pr.json" "$CICLO/gh/pr-con-marcas.json"
jq '.body = "sin marca" | .reviews = []' "$CICLO/gh/pr-con-marcas.json" >"$CICLO/gh/pr.json"
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
printf '{"id":"doc-3","url":"https://notion.so/doc-3"}' >"$N/doc-card-3.json"
: >"$N/llamadas"; : >"$N/lanzamientos"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: sin marcas lo dice en el comentario" "comentar card-3 Cerrada. Documentación: https://notion.so/doc-3. Implementado: sin marca en el PR. Revisado: sin marca en el último informe. Cierre sin modelo (task-close.sh)." \
  "$(grep '^comentar card-3' "$N/llamadas" | head -1)"
mv "$CICLO/gh/pr-con-marcas.json" "$CICLO/gh/pr.json"

# Última hija: la Épica se cierra si está En progreso y tiene criterios, y
# task-document escribe la entrada consolidada.
printf '[%s,%s]' "$(tarea card-3 3 Hecha 1 "")" "$(tarea card-4 4 Hecha 2 "")" >"$N/hijas-epica-1.json"
printf 'uno\ndos\n' >"$N/criterios-epica-1.txt"
tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
: >"$N/llamadas"; : >"$N/lanzamientos"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: última hija cierra la Épica" "set epica-1 Estado=Hecha Cierre=2026-09-16" \
  "$(grep '^set epica-1' "$N/llamadas")"
check_igual "task-close: la Épica recibe su task-document" "task-document DEVKIT-1" \
  "$(grep 'DEVKIT-1$' "$N/lanzamientos")"
check_igual "task-close: la Épica Hecha sin entrada queda en watch.log" 1 \
  "$(grep -c 'DEVKIT-1 llegó a Hecha sin entrada de Documentación' "$CICLO/run/watch.log")"
# Épica movida a Hecha a mano antes de cerrar su última hija (DEVKIT-486).
cp "$N/pagina-epica-1.json" "$N/pagina-epica-1.previa.json"
jq '.estado = "Hecha"' "$N/pagina-epica-1.previa.json" >"$N/pagina-epica-1.json"
cierra_epica_hecha() {
  tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
  : >"$N/llamadas"; : >"$N/lanzamientos"; : >"$CICLO/run/watch.log"
  env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
}
cierra_epica_hecha
check_igual "task-close: Épica ya Hecha sin entrada, lanza el agente y lo anota" \
  "task-document DEVKIT-1 1 0" \
  "$(grep 'DEVKIT-1$' "$N/lanzamientos") $(grep -c 'DEVKIT-1 llegó a Hecha sin entrada de Documentación: lanzado el agente' "$CICLO/run/watch.log") $(grep -c '^set epica-1' "$N/llamadas")"
printf '{"id":"doc-1","url":"https://notion.so/doc-1"}' >"$N/doc-epica-1.json"
cierra_epica_hecha
check_igual "task-close: Épica ya Hecha con entrada, no lanza ni anota" "0 0" \
  "$(grep -c 'DEVKIT-1$' "$N/lanzamientos") $(grep -c 'DEVKIT-1 llegó a Hecha' "$CICLO/run/watch.log")"
rm -f "$N/doc-epica-1.json"
mv "$N/pagina-epica-1.previa.json" "$N/pagina-epica-1.json"
# Regla de DEVKIT-44: sin criterios no se cierra, se comenta.
printf 'Pendientes de definir\n' >"$N/criterios-epica-1.txt"
: >"$N/llamadas"; : >"$N/lanzamientos"
env "${ciclo_env[@]}" bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
check_igual "task-close: Épica sin criterios no se cierra" "0 1" \
  "$(grep -c '^set epica-1' "$N/llamadas") $(grep -c '^comentar epica-1 Sus hijas terminaron' "$N/llamadas")"

# --- Respaldo de las credenciales de Claude al cerrar (DEVKIT-479) ----------
# El doble anota con qué se llamó y cuántos comentarios llevaba ya el PR: el
# respaldo es lo último del cierre, después del marcador devkit-closed.
# `$FAKE_NOTION/respaldo-falla` simula que GCS no responde.
cat >"$CICLO/respaldo.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s %s\n' "$*" "$(grep -c devkit-closed "$FAKE_GH/comentarios")" >>"$FAKE_NOTION/respaldo-llamadas"
[ ! -f "$FAKE_NOTION/respaldo-falla" ] || { echo "respaldo-claude: no se pudo subir" >&2; exit 1; }
echo "respaldo-claude: subido"
FIN
chmod +x "$CICLO/respaldo.sh"
respaldo_cierre() {  # cierra DEVKIT-3 de nuevo; deja la salida en $CICLO/respaldo.log
  tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
  : >"$N/llamadas"; : >"$N/lanzamientos"; : >"$N/respaldo-llamadas"
  : >"$CICLO/gh/comentarios"; : >"$CICLO/run/watch.log"
  env "${ciclo_env[@]}" DEVKIT_RESPALDO_BIN="$CICLO/respaldo.sh" \
    bash "$HERE/task-close.sh" DEVKIT-3 40 >"$CICLO/respaldo.log" 2>&1
}
OUT="$CICLO/run/watch.log"
printf 'DEVKIT-4\n' >"$N/cola-siguiente"
respaldo_cierre
check_igual "respaldo: task-close sube tras cerrar, una sola vez" "subir 1" \
  "$(cat "$N/respaldo-llamadas")"
check_log "respaldo: queda en watch.log" 'task-close.sh DEVKIT-3 respaldo-claude: subido'
: >"$N/respaldo-falla"
respaldo_cierre
check_igual "respaldo: si falla, el cierre sale con 0" 0 $?
check_log "respaldo: el fallo queda registrado" 'falló el respaldo de Claude :: respaldo-claude: no se pudo subir'
check_igual "respaldo: si falla, la siguiente card se lanza igual" 1 \
  "$(grep -c '^task-start DEVKIT-4' "$N/lanzamientos")"
rm -f "$N/respaldo-falla"; : >"$N/cola-siguiente"

# --- Árbol sucio al cerrar (DEVKIT-380, H6 del informe sobre el PR #190) ----
# Misma excepción que watch.sh: los cambios sin commit en la rama de la card
# elegida no detienen el lanzamiento; en la rama de otra card, sí.
TCSUCIO="$CICLO/ws-sucio"
mkdir -p "$TCSUCIO/.devkit"
cp "$CICLO/ws/.devkit/devkit.toml" "$TCSUCIO/.devkit/"
git init -q "$TCSUCIO"
touch "$TCSUCIO/sin-commit.txt"
cierre_sucio() {  # cierre_sucio <rama>
  git -C "$TCSUCIO" symbolic-ref HEAD "refs/heads/$1"
  tarea card-3 3 "Lista para merge" 1 "" >"$N/card-DEVKIT-3.json"
  : >"$N/llamadas"; : >"$N/lanzamientos"; : >"$CICLO/run/watch.log"
  env "${ciclo_env[@]}" DEVKIT_WS="$TCSUCIO" \
    bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
}
printf 'DEVKIT-4\n' >"$N/cola-siguiente"
cierre_sucio feat/DEVKIT-4-a-medias
check_igual "task-close: sucio en la rama de la card elegida, la lanza" "task-start DEVKIT-4" \
  "$(grep '^task-start' "$N/lanzamientos")"
cierre_sucio feat/DEVKIT-40-otra
check_igual "task-close: sucio en la rama de otra card, no lanza" 0 \
  "$(grep -c '^task-start' "$N/lanzamientos")"
OUT="$CICLO/run/watch.log"
check_log "task-close: sucio en otra rama, avisa el motivo" 'cola-40 espera: workspace sucio'
: >"$N/cola-siguiente"

# --- La siguiente card de la cola (DEVKIT-120) ------------------------------
# lanzar_cola generaliza chain_next/task-next.sh (DEVKIT-56): en vez de mirar
# solo las hermanas de la Épica de una card, pregunta a cola.sh por la
# siguiente de todo el proyecto. watch.sh la llama con el hook --lanzar-cola
# tanto al OK del revisor (dentro de procesar_pr) como en cada pasada del
# sondeo sin nada en curso; task-close.sh la llama al cerrar (ver el bloque
# "ciclo" de arriba). Acá se prueba el hook directo, con el doble de cola.sh
# del mismo ciclo.
: >"$N/llamadas"; : >"$N/lanzamientos"
printf 'DEVKIT-12\n' >"$N/cola-siguiente"
env "${ciclo_env[@]}" bash "$WATCH" --lanzar-cola 50 >"$CICLO/cola-hook.log" 2>&1
OUT="$CICLO/cola-hook.log"
check_igual "cola: con una Clave, lanza task-start" "task-start DEVKIT-12" \
  "$(cat "$N/lanzamientos")"
check_log "cola: la línea cola-<n> queda en watch.log" \
  'cola-50 terminado: bash, lanzada la siguiente card: task-start DEVKIT-12'

# Sin nada que sugerir: cola.sh (que ya trae su propia guarda de "algo en
# curso") devuelve vacío, y no se lanza ni se registra nada.
: >"$N/lanzamientos"
: >"$N/cola-siguiente"
env "${ciclo_env[@]}" bash "$WATCH" --lanzar-cola 51 >"$CICLO/cola-hook.log" 2>&1
OUT="$CICLO/cola-hook.log"
check_igual "cola: sin Clave, no lanza nada" "" "$(cat "$N/lanzamientos")"
check_igual "cola: sin Clave, sin línea en watch.log" 0 "$(grep -c 'cola-51' "$OUT")"

# cola.sh falla (Notion caído, por ejemplo): ALARMA en vez de lanzar algo a
# ciegas.
COLA_ROTO="$CICLO/cola-roto.sh"
cat >"$COLA_ROTO" <<'FIN'
#!/usr/bin/env bash
[ "${1:-}" != --planificar ] || exit 0
echo "no pude leer Notion" >&2
exit 1
FIN
chmod +x "$COLA_ROTO"
: >"$N/lanzamientos"
env "${ciclo_env[@]}" DEVKIT_COLA_BIN="$COLA_ROTO" bash "$WATCH" --lanzar-cola 52 >"$CICLO/cola-hook.log" 2>&1
OUT="$CICLO/cola-hook.log"
check_log "cola: cola.sh falla, ALARMA sin lanzar nada" \
  'ALARMA: cola-52 no pudo leer la cola \(rc=1\): no pude leer Notion'
check_igual "cola: cola.sh falla, no lanza nada" "" "$(cat "$N/lanzamientos")"

# Idempotente (criterio de aceptación): dos llamadas seguidas no lanzan dos
# veces. Un doble con estado propio lo reproduce sin tocar Notion: la
# primera llamada lanza y marca un archivo; la segunda ya no ve la card
# libre, igual que cola.sh real deja de sugerirla en cuanto queda En
# progreso o con un `task-start` vivo (mismas guardas de cola.sh --test).
IDEMP_COLA="$TMP/idemp-cola"
mkdir -p "$IDEMP_COLA"
cat >"$IDEMP_COLA/cola" <<FIN
#!/usr/bin/env bash
[ -f "$IDEMP_COLA/lanzada" ] && exit 0
echo DEVKIT-90
FIN
chmod +x "$IDEMP_COLA/cola"
cat >"$IDEMP_COLA/devkit-run" <<FIN
#!/usr/bin/env bash
[ "\$1" = --otros-agentes ] && exit 0
printf '%s\n' "\$*" >>"$IDEMP_COLA/lanzamientos"
touch "$IDEMP_COLA/lanzada"
FIN
chmod +x "$IDEMP_COLA/devkit-run"
env DEVKIT_COLA_BIN="$IDEMP_COLA/cola" DEVKIT_RUN_BIN="$IDEMP_COLA/devkit-run" \
    DEVKIT_RUN_DIR="$IDEMP_COLA/run" DEVKIT_WS="$IDEMP_COLA" \
  bash "$WATCH" --lanzar-cola 1 >"$IDEMP_COLA/watch1.log" 2>&1
env DEVKIT_COLA_BIN="$IDEMP_COLA/cola" DEVKIT_RUN_BIN="$IDEMP_COLA/devkit-run" \
    DEVKIT_RUN_DIR="$IDEMP_COLA/run" DEVKIT_WS="$IDEMP_COLA" \
  bash "$WATCH" --lanzar-cola 2 >"$IDEMP_COLA/watch2.log" 2>&1
check_igual "cola: idempotente, dos llamadas seguidas no lanzan dos veces" "task-start DEVKIT-90" \
  "$(cat "$IDEMP_COLA/lanzamientos" 2>/dev/null)"

# --- Caso "card suelta en Lista arranca sola" (DEVKIT-120) ------------------
# Fin a fin con cola.sh real (no doblado): sin nada En progreso/Revisión
# automática en el proyecto, una card suelta (sin Épica) en Lista arranca
# con --lanzar-cola, la misma llamada que watch.sh hace en cada pasada del
# sondeo sin card activa. `notion.sh` es un doble mínimo que solo entiende
# `activas` y `sueltas`, lo que cola.sh necesita para el grupo de sueltas.
SUELTA=$(mktemp -d -p "$TMP")
mkdir -p "$SUELTA/run" "$SUELTA/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$SUELTA/ws/.devkit/devkit.toml"
printf '[{"clave":"DEVKIT-90","estado":"Lista","nivel":"Tarea"}]' >"$SUELTA/activas.json"
printf '[{"id":"card-90","clave":"DEVKIT-90","estado":"Lista","prioridad":"alta","orden":1,"agente":"claude","depende":[],"titulo":"suelta"}]' \
  >"$SUELTA/sueltas.json"
cat >"$SUELTA/notion.sh" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT") cat "$SUELTA/activas.json" ;;
  "epicas-abiertas DEVKIT") echo '[]' ;;
  "sueltas DEVKIT") cat "$SUELTA/sueltas.json" ;;
  "epicas-backlog DEVKIT") echo '[]' ;;
  "sueltas-backlog DEVKIT") echo '[]' ;;
esac
FIN
chmod +x "$SUELTA/notion.sh"
cat >"$SUELTA/ps-vacio" <<'FIN'
#!/usr/bin/env bash
exit 0
FIN
chmod +x "$SUELTA/ps-vacio"
cat >"$SUELTA/devkit-run" <<FIN
#!/usr/bin/env bash
[ "\$1" = --otros-agentes ] && exit 0
printf '%s\n' "\$*" >>"$SUELTA/lanzamientos"
FIN
chmod +x "$SUELTA/devkit-run"

env DEVKIT_NOTION_BIN="$SUELTA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUELTA/devkit-run" DEVKIT_RUN_DIR="$SUELTA/run" DEVKIT_WS="$SUELTA/ws" \
  bash "$WATCH" --lanzar-cola 90 >"$SUELTA/watch.log" 2>&1
OUT="$SUELTA/watch.log"
check_igual "card suelta en Lista arranca sola" "task-start DEVKIT-90" \
  "$(cat "$SUELTA/lanzamientos" 2>/dev/null)"
check_log "card suelta en Lista arranca sola: línea cola-<n> en watch.log" \
  'cola-90 terminado: bash, lanzada la siguiente card: task-start DEVKIT-90'

# Workspace sucio: no se lanza nada, solo queda "cola-<n> espera" en
# watch.log (DEVKIT-120, H1). Antes, un archivo sin commit hacía fallar
# `task-start` en cada pasada del sondeo y `task_begin_fallo` bloqueaba la
# card en Lista, y la siguiente pasada bloqueaba la que seguía: la cola
# entera se apagaba card por card en minutos.
SUCIO=$(mktemp -d -p "$TMP")
mkdir -p "$SUCIO/run" "$SUCIO/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$SUCIO/ws/.devkit/devkit.toml"
git init -q "$SUCIO/ws"
touch "$SUCIO/ws/sin-commit.txt"
cat >"$SUCIO/devkit-run" <<FIN
#!/usr/bin/env bash
[ "\$1" = --otros-agentes ] && exit 0
printf '%s\n' "\$*" >>"$SUCIO/lanzamientos"
FIN
chmod +x "$SUCIO/devkit-run"
env DEVKIT_NOTION_BIN="$SUELTA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUCIO/devkit-run" DEVKIT_RUN_DIR="$SUCIO/run" DEVKIT_WS="$SUCIO/ws" \
  bash "$WATCH" --lanzar-cola 92 >"$SUCIO/watch.log" 2>&1
OUT="$SUCIO/watch.log"
check_igual "workspace sucio: no lanza task-start" "" \
  "$(cat "$SUCIO/lanzamientos" 2>/dev/null)"
check_log "workspace sucio: cola-<n> espera queda en watch.log" \
  'cola-92 espera: workspace sucio'

# Salvo que los cambios estén en la rama de la propia card elegida
# (DEVKIT-380, H2 del informe sobre el PR #190): ahí se lanza, para que
# task-begin.sh los adopte.
git -C "$SUCIO/ws" symbolic-ref HEAD refs/heads/feat/DEVKIT-90-a-medias
env DEVKIT_NOTION_BIN="$SUELTA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUCIO/devkit-run" DEVKIT_RUN_DIR="$SUCIO/run" DEVKIT_WS="$SUCIO/ws" \
  bash "$WATCH" --lanzar-cola 93 >"$SUCIO/watch.log" 2>&1
check_igual "workspace sucio en la rama de la card elegida: lanza task-start" "task-start DEVKIT-90" \
  "$(cat "$SUCIO/lanzamientos" 2>/dev/null)"
rm -f "$SUCIO/lanzamientos"
git -C "$SUCIO/ws" symbolic-ref HEAD refs/heads/feat/DEVKIT-900-otra
env DEVKIT_NOTION_BIN="$SUELTA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUCIO/devkit-run" DEVKIT_RUN_DIR="$SUCIO/run" DEVKIT_WS="$SUCIO/ws" \
  bash "$WATCH" --lanzar-cola 94 >"$SUCIO/watch.log" 2>&1
check_igual "workspace sucio en la rama de otra card: no lanza" "" \
  "$(cat "$SUCIO/lanzamientos" 2>/dev/null)"

# Cola que se vacía tras esperar (DEVKIT-269, H3): `lanzar_cola` sale en
# silencio cuando cola.sh no devuelve nada, y el "cola-<n> espera: ..." de una
# llamada anterior quedaba pegado en `dk --estado`. Dos llamadas en el mismo
# proceso: la primera ve una card en Lista y el workspace sucio (deja el
# motivo); la segunda, con la card ya En progreso, no ve nada que lanzar y debe
# dejar "cola-<n> sin cards" una sola vez, aunque se repita.
VACIA=$(mktemp -d -p "$TMP")
mkdir -p "$VACIA/run" "$VACIA/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$VACIA/ws/.devkit/devkit.toml"
git init -q "$VACIA/ws"
touch "$VACIA/ws/sin-commit.txt"
cat >"$VACIA/notion.sh" <<FIN2
#!/usr/bin/env bash
case "\$1 \$2" in
  "activas DEVKIT")
    n=\$(cat "$VACIA/activas-n" 2>/dev/null || echo 0)
    echo \$((n + 1)) >"$VACIA/activas-n"
    if [ "\$n" -lt 2 ]; then echo '[]'
    else echo '[{"clave":"DEVKIT-90","estado":"En progreso","nivel":"Tarea"}]'; fi ;;
  "sueltas DEVKIT") cat "$SUELTA/sueltas.json" ;;
  "epicas-abiertas DEVKIT") echo '[]' ;;
  "epicas-backlog DEVKIT") echo '[]' ;;
  "sueltas-backlog DEVKIT") echo '[]' ;;
esac
FIN2
chmod +x "$VACIA/notion.sh"
env DEVKIT_NOTION_BIN="$VACIA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUCIO/devkit-run" DEVKIT_RUN_DIR="$VACIA/run" DEVKIT_WS="$VACIA/ws" \
  bash "$WATCH" --lanzar-cola-n 3 >"$VACIA/watch.log" 2>&1
OUT="$VACIA/watch.log"
check_log "cola vacía tras esperar: la primera llamada deja el motivo" \
  'cola-1 espera: workspace sucio'
check_log "cola vacía tras esperar: la segunda deja cola-<n> sin cards" \
  'cola-2 sin cards:'
check_igual "cola vacía tras esperar: sin cards se avisa una sola vez, no en cada llamada" 1 \
  "$(grep -c 'sin cards:' "$VACIA/watch.log")"

# Idempotente: con la card ya En progreso (lo que Notion reflejaría tras el
# lanzamiento real), cola.sh no vuelve a sugerirla y una segunda pasada no
# lanza otra vez.
printf '[{"clave":"DEVKIT-90","estado":"En progreso","nivel":"Tarea"}]' >"$SUELTA/activas.json"
: >"$SUELTA/lanzamientos"
env DEVKIT_NOTION_BIN="$SUELTA/notion.sh" DEVKIT_PS_BIN="$SUELTA/ps-vacio" \
    DEVKIT_RUN_BIN="$SUELTA/devkit-run" DEVKIT_RUN_DIR="$SUELTA/run" DEVKIT_WS="$SUELTA/ws" \
  bash "$WATCH" --lanzar-cola 91 >>"$SUELTA/watch.log" 2>&1
check_igual "card suelta en Lista arranca sola: idempotente, no la relanza" "" \
  "$(cat "$SUELTA/lanzamientos" 2>/dev/null)"

# --- Planificar la Épica que ofrece la cola (DEVKIT-517, DEVKIT-519) --------
# Doble de cola.sh: `plan` es la salida de --planificar y `tarea` la del modo
# por defecto; con `plan-falla`, --planificar sale con 1. El de devkit-run anota
# cada lanzamiento con su DEVKIT_ORIGEN y deja, como el real, la línea
# "lanzando" en watch.log y el log del intento: con `caducada`, el de una sesión
# vencida; con `rc`, sale con ese código. Con `ocupado`, hay otro agente vivo.
# El de task-block anota la Clave y el motivo y, como el real, deja su línea en
# watch.log; con `bloqueo-falla`, sale con 1.
PLAN=$(mktemp -d -p "$TMP")
git init -q "$PLAN/ws"
cat >"$PLAN/cola" <<FIN
#!/usr/bin/env bash
if [ "\${1:-}" = --planificar ]; then
  [ ! -f "$PLAN/plan-falla" ] || { echo "no pude leer Notion" >&2; exit 1; }
  cat "$PLAN/plan" 2>/dev/null
else
  echo tarea >>"$PLAN/consultas"
  cat "$PLAN/tarea" 2>/dev/null
fi
FIN
cat >"$PLAN/devkit-run" <<FIN
#!/usr/bin/env bash
if [ "\$1" = --otros-agentes ]; then
  [ ! -f "$PLAN/ocupado" ] || { echo "4242 claude -p /pr-review 9"; exit 1; }
  exit 0
fi
printf '%s %s\n' "\${DEVKIT_ORIGEN:-sin-origen}" "\$*" >>"$PLAN/lanzamientos"
if [ "\$1" = epic-plan ]; then
  k=1
  while [ -e "$PLAN/epic-plan-\$k.log" ]; do k=\$((k + 1)); done
  if [ -f "$PLAN/caducada" ]; then
    echo '{"is_error":true,"terminal_reason":"api_error","result":"Failed to authenticate: OAuth session expired"}'
  else
    echo '{"is_error":false,"terminal_reason":"completed","result":"listo"}'
  fi >"$PLAN/epic-plan-\$k.log"
  printf '2026-01-01T00:00:00+00:00 epic-plan-%s lanzando (origen=bucle) modelo=m esfuerzo=max ronda=-: "/epic-plan %s" log=%s\n' \
    "\$k" "\$2" "$PLAN/epic-plan-\$k.log" >>"$PLAN/watch.log"
fi
[ ! -f "$PLAN/rc" ] || exit "\$(cat "$PLAN/rc")"
FIN
cat >"$PLAN/task-block" <<FIN
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$2" >>"$PLAN/bloqueos"
[ ! -f "$PLAN/bloqueo-falla" ] || { echo "Notion no responde" >&2; exit 1; }
printf '2026-01-01T00:00:00+00:00 task-block.sh %s Bloqueada desde Lista: motivo\n' "\$1" >>"$PLAN/watch.log"
FIN
chmod +x "$PLAN/cola" "$PLAN/devkit-run" "$PLAN/task-block"
plan_limpiar() {
  rm -rf "${PLAN:?}/run"
  rm -f "$PLAN/lanzamientos" "$PLAN/consultas" "$PLAN/plan-falla" "$PLAN/ocupado" "$PLAN/watch.log" \
    "$PLAN/ws/sin-commit.txt" "$PLAN/rc" "$PLAN/caducada" "$PLAN/bloqueos" "$PLAN/bloqueo-falla" \
    "${PLAN:?}"/epic-plan-*.log
  git -C "$PLAN/ws" symbolic-ref HEAD refs/heads/main
  printf 'planificar\tDEVKIT-400\n' >"$PLAN/plan"
  printf 'DEVKIT-90\n' >"$PLAN/tarea"
  mkdir -p "$PLAN/run"
}
plan_pasada() {  # plan_pasada <n> [VAR=valor ...]
  local n=$1
  shift
  env DEVKIT_COLA_BIN="$PLAN/cola" DEVKIT_RUN_BIN="$PLAN/devkit-run" \
      DEVKIT_TASK_BLOCK_BIN="$PLAN/task-block" DEVKIT_WATCH_LOG="$PLAN/watch.log" \
      DEVKIT_COSTOS_LOG="$PLAN/costos.log" \
      DEVKIT_RUN_DIR="$PLAN/run" DEVKIT_WS="$PLAN/ws" "$@" \
    bash "$WATCH" --lanzar-cola "$n" >>"$PLAN/watch.log" 2>&1
}
plan_lanzado() { cat "$PLAN/lanzamientos" 2>/dev/null; }
plan_bloqueos() { cat "$PLAN/bloqueos" 2>/dev/null | wc -l | tr -d ' '; }
# La línea de un bloqueo ajeno al bucle: la skill epic-plan o el worker.
plan_bloqueo_ajeno() {  # plan_bloqueo_ajeno <Clave>
  printf '2026-01-01T00:00:00+00:00 task-block.sh %s Bloqueada desde Lista: motivo\n' "$1" >>"$PLAN/watch.log"
}
# Una pasada y lo que lanzó solo ella.
plan_solo() { rm -f "$PLAN/lanzamientos"; plan_pasada "$@"; plan_lanzado; }
OUT="$PLAN/watch.log"
EPICA="bucle epic-plan DEVKIT-400"
TAREA="bucle task-start DEVKIT-90"

plan_limpiar
check_igual "planificar: lanza epic-plan con origen bucle, antes que la Tarea" "$EPICA" "$(plan_solo 1)"
check_log "planificar: la línea cola-<n> terminado nombra epic-plan y la Clave" \
  'cola-1 terminado: .*epic-plan DEVKIT-400'
check_igual "planificar: ofrecida otra vez, la relanza" "$EPICA" "$(plan_solo 2)"
check_log "planificar: dice qué intento es" 'cola-2: intento 2 de 2 de planificar DEVKIT-400'
check_igual "planificar: con dos intentos todavía no bloquea" 0 "$(plan_bloqueos)"
check_igual "tope: no relanza y la pasada sigue con la Tarea" "$TAREA" "$(plan_solo 3)"
check_igual "tope: bloquea la Épica una vez" 1 "$(plan_bloqueos)"
check_igual "tope: el motivo dice los intentos, qué se necesita y el log del último" \
  "DEVKIT-400 Qué intenté: lanzar epic-plan 2 veces y la Épica sigue sin hijas; log del último intento: $PLAN/epic-plan-2.log. Qué necesito: revisa ese log, ajusta la Épica si hace falta y muévela a Lista para que el bucle la planifique otra vez." \
  "$(cat "$PLAN/bloqueos")"
check_log "tope: deja ALARMA en watch.log" \
  'ALARMA: cola-3: DEVKIT-400 sigue sin hijas tras 2 intentos de epic-plan; bloqueada'
check_igual "devuelta a Lista: la planifica otra vez" "$EPICA" "$(plan_solo 4)"
check_igual "devuelta a Lista: y otra, desde el primer intento" "$EPICA" "$(plan_solo 5)"
check_igual "devuelta a Lista: sin bloqueo nuevo hasta agotar el tope" 1 "$(plan_bloqueos)"

plan_limpiar
plan_pasada 1 DEVKIT_WATCH_PLAN_INTENTOS=1
check_igual "tope configurable: con 1, la segunda oferta no relanza" "$TAREA" \
  "$(plan_solo 2 DEVKIT_WATCH_PLAN_INTENTOS=1)"
check_igual "tope configurable: con 1, bloquea" 1 "$(plan_bloqueos)"

plan_limpiar
plan_pasada 1
plan_pasada 2
touch "$PLAN/bloqueo-falla"
check_igual "task-block falla: la pasada sigue con la Tarea" "$TAREA" "$(plan_solo 3)"
check_log "task-block falla: ALARMA con la causa" \
  'ALARMA: cola-3: .*task-block.sh falló \(rc=1\), reintento en la pasada siguiente: Notion no responde'
rm "$PLAN/bloqueo-falla"
check_igual "task-block falla: la pasada siguiente lo reintenta sin relanzar" "$TAREA" "$(plan_solo 4)"
check_igual "task-block falla: dos llamadas, la fallida y la buena" 2 "$(plan_bloqueos)"
check_igual "task-block falla: tras bloquear, olvida la cuenta" "$EPICA" "$(plan_solo 5)"

# Bloqueada por otro en el último intento: al volver a Lista, desde cero.
plan_limpiar
plan_pasada 1
plan_pasada 2
plan_bloqueo_ajeno DEVKIT-400
check_igual "bloqueo ajeno: devuelta a Lista, la planifica en vez de bloquear" "$EPICA" "$(plan_solo 3)"
check_log "bloqueo ajeno: deja dicho que la cuenta empieza de cero" \
  'cola-3: DEVKIT-400 estuvo bloqueada y volvió a Lista'
check_log "bloqueo ajeno: cuenta desde el primer intento" 'cola-3: intento 1 de 2 de planificar DEVKIT-400'
check_igual "bloqueo ajeno: queda el segundo intento" "$EPICA" "$(plan_solo 4)"
check_igual "bloqueo ajeno: y al agotarlo bloquea" "$TAREA" "$(plan_solo 5)"
check_igual "bloqueo ajeno: un solo bloqueo del bucle" 1 "$(plan_bloqueos)"

plan_limpiar
plan_pasada 1
plan_pasada 2
plan_bloqueo_ajeno DEVKIT-4000
check_igual "bloqueo ajeno: el de otra Clave no reinicia la cuenta" "$TAREA" "$(plan_solo 3)"

# Tras un lanzamiento que no contó (71) no queda intento que revisar, pero un
# bloqueo posterior reinicia la cuenta igual.
plan_limpiar
plan_pasada 1
echo 71 >"$PLAN/rc"
plan_pasada 2
rm "$PLAN/rc"
plan_bloqueo_ajeno DEVKIT-400
plan_pasada 3
plan_pasada 4
check_igual "bloqueo ajeno tras un 71: empieza de cero" 0 "$(plan_bloqueos)"

# Sesión caducada: el intento cortado no cuenta.
plan_limpiar
plan_pasada 1
touch "$PLAN/caducada"
plan_pasada 2
rm "$PLAN/caducada"
check_igual "sesión: tras el /login relanza en vez de bloquear" "$EPICA" "$(plan_solo 3)"
check_log "sesión: deja dicho que el corte no cuenta" \
  'DEVKIT-400 se cortó con la sesión de Claude caducada; no cuenta como intento'
check_igual "sesión: conserva el intento anterior al corte" "$TAREA" "$(plan_solo 4)"
check_igual "sesión: y ahí sí bloquea" 1 "$(plan_bloqueos)"

# Cortado al arrancar (71): su log también es de sesión caducada, pero no contó,
# así que no descuenta el intento anterior.
plan_limpiar
plan_pasada 1
touch "$PLAN/caducada"
echo 71 >"$PLAN/rc"
plan_pasada 2
rm "$PLAN/caducada" "$PLAN/rc"
plan_pasada 3
check_igual "sesión al arrancar: no resta el intento que sí contó" "$TAREA" "$(plan_solo 4)"

# Cortado por el tope de tiempo y reintentado por el worker: manda el log del
# reintento.
plan_limpiar
plan_pasada 1
plan_pasada 2
echo '{"is_error":true,"terminal_reason":"api_error","result":"API Error: 401"}' >"$PLAN/epic-plan-9.log"
printf '2026-01-01T00:00:00+00:00 epic-plan-9 lanzando (origen=reintento) modelo=m esfuerzo=max ronda=-: "/epic-plan DEVKIT-400" log=%s\n' \
  "$PLAN/epic-plan-9.log" >>"$PLAN/watch.log"
check_igual "sesión en el reintento del worker: tampoco cuenta" "$EPICA" "$(plan_solo 3)"

# Lo que devkit-run corta antes de correr epic-plan no cuenta; cualquier otro
# error sí, porque pudo haber gastado modelo.
for rc_plan in 65 69 71 70; do
  plan_limpiar
  echo "$rc_plan" >"$PLAN/rc"
  plan_pasada 1
  plan_pasada 2
  esperado=$EPICA
  [ "$rc_plan" != 70 ] || esperado=$TAREA
  rm "$PLAN/rc"
  check_igual "planificar: tras salir dos veces con $rc_plan, la tercera pasada" \
    "$esperado" "$(plan_solo 3)"
done

plan_limpiar
printf 'sin-criterios\tDEVKIT-402\notra-cosa\n' >"$PLAN/plan"
plan_pasada 1
plan_pasada 2
check_igual "sin-criterios: un solo aviso por Épica" 1 \
  "$(grep -c 'DEVKIT-402 sin Criterios de aceptación' "$OUT")"
check_igual "sin-criterios: no planifica, la Tarea sigue" 0 \
  "$(grep -c 'epic-plan' "$PLAN/lanzamientos")"

plan_limpiar
touch "$PLAN/ws/sin-commit.txt"
plan_pasada 1
check_igual "planificar con workspace sucio: no lanza nada" "" "$(plan_lanzado)"
check_log "planificar con workspace sucio: deja cola-<n> espera" 'cola-1 espera: workspace sucio'
check_igual "planificar con workspace sucio en main: no consulta la cola de Tareas" no \
  "$([ -f "$PLAN/consultas" ] && echo si || echo no)"
rm -f "$PLAN/ws/sin-commit.txt"
plan_pasada 2
check_igual "planificar: al limpiarse el workspace, lanza epic-plan" "$EPICA" "$(plan_lanzado)"

plan_limpiar
touch "$PLAN/ocupado"
plan_pasada 1
check_igual "planificar con otro agente vivo: no lanza nada" "" "$(plan_lanzado)"
check_log "planificar con otro agente vivo: deja cola-<n> espera" 'cola-1 espera: otro agente: 4242'
check_igual "planificar con otro agente vivo: no consulta la cola de Tareas" no \
  "$([ -f "$PLAN/consultas" ] && echo si || echo no)"

plan_limpiar
git -C "$PLAN/ws" symbolic-ref HEAD refs/heads/feat/DEVKIT-90-a-medias
touch "$PLAN/ws/sin-commit.txt"
plan_pasada 1
check_igual "sucio en la rama de la Tarea: la Tarea adopta, sin planificar" "$TAREA" "$(plan_lanzado)"
check_log "sucio en la rama de la Tarea: la Épica deja su espera" 'cola-1 espera: workspace sucio'

plan_limpiar
touch "$PLAN/plan-falla"
plan_pasada 1
check_log "planificar: si --planificar falla, ALARMA" \
  'ALARMA: cola-1 no pudo leer qué Épica planificar \(rc=1\): no pude leer Notion'
check_igual "planificar: si --planificar falla, no lanza nada" "" "$(plan_lanzado)"

# --- Arrastre de hijas de Backlog a Lista (DEVKIT-121) ----------------------
# Doble de notion.sh con dos Épicas: DEVKIT-50 (con una hija en Backlog con
# Criterios de verdad y otra ya en Lista, que no se toca) y DEVKIT-60 (con
# una hija en Backlog con Criterios "Pendientes de definir" -no se mueve, y
# se nombra en el comentario; misma regla de cierre de Épica que DEVKIT-44
# en task-close.sh). "hijas epica-50" deja de listar DEVKIT-51 en Backlog en
# cuanto "set" la mueve (el archivo "movida-51"), como la Notion real.
ARRASTRE=$(mktemp -d -p "$TMP")
mkdir -p "$ARRASTRE/run" "$ARRASTRE/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$ARRASTRE/ws/.devkit/devkit.toml"
cat >"$ARRASTRE/notion.sh" <<FIN
#!/usr/bin/env bash
case "\$1 \$2" in
  "epicas-abiertas DEVKIT")
    echo '[{"id":"epica-50","clave":"DEVKIT-50"},{"id":"epica-60","clave":"DEVKIT-60"}]' ;;
  "hijas epica-50")
    if [ -f "$ARRASTRE/movida-51" ]; then
      echo '[{"id":"card-51","clave":"DEVKIT-51","nivel":"Tarea","estado":"Lista"},{"id":"card-52","clave":"DEVKIT-52","nivel":"Tarea","estado":"Lista"}]'
    else
      echo '[{"id":"card-51","clave":"DEVKIT-51","nivel":"Tarea","estado":"Backlog"},{"id":"card-52","clave":"DEVKIT-52","nivel":"Tarea","estado":"Lista"}]'
    fi ;;
  "hijas epica-60")
    echo '[{"id":"card-61","clave":"DEVKIT-61","nivel":"Tarea","estado":"Backlog"}]' ;;
  "criterios card-51") echo "Un criterio de verdad." ;;
  "criterios card-61") echo "Pendientes de definir" ;;
  "set card-51") touch "$ARRASTRE/movida-51"; printf '%s %s\n' "\$2" "\$3" >>"$ARRASTRE/llamadas-set" ;;
  "set card-61") printf '%s %s\n' "\$2" "\$3" >>"$ARRASTRE/llamadas-set" ;;
  "comentar epica-50") printf '%s\n' "\$3" >>"$ARRASTRE/comentario-50" ;;
  "comentar epica-60") printf '%s\n' "\$3" >>"$ARRASTRE/comentario-60" ;;
esac
FIN
chmod +x "$ARRASTRE/notion.sh"

env DEVKIT_NOTION_BIN="$ARRASTRE/notion.sh" DEVKIT_RUN_DIR="$ARRASTRE/run" DEVKIT_WS="$ARRASTRE/ws" \
  bash "$WATCH" --arrastrar-hijas 1 >"$ARRASTRE/watch.log" 2>&1
check_igual "arrastre: hija en Backlog con Criterios pasa a Lista" "card-51 Estado=Lista" \
  "$(cat "$ARRASTRE/llamadas-set" 2>/dev/null)"
check_igual "arrastre: comenta en la Épica las Claves movidas" "Arrastradas de Backlog a Lista: DEVKIT-51." \
  "$(cat "$ARRASTRE/comentario-50" 2>/dev/null)"
check_igual "arrastre: hija con Criterios pendientes de definir no se mueve" 0 \
  "$(grep -c 'card-61' "$ARRASTRE/llamadas-set" 2>/dev/null)"
check_igual "arrastre: la hija pendiente se nombra en el comentario" \
  "Con Criterios de aceptación pendientes de definir, sin mover: DEVKIT-61." \
  "$(cat "$ARRASTRE/comentario-60" 2>/dev/null)"

# Segunda pasada: DEVKIT-51 ya no aparece en Backlog (la Notion real ya la
# movió) y DEVKIT-61 sigue pendiente -mismo comentario que la primera vez, la
# guarda de `launched` evita repetirlo.
env DEVKIT_NOTION_BIN="$ARRASTRE/notion.sh" DEVKIT_RUN_DIR="$ARRASTRE/run" DEVKIT_WS="$ARRASTRE/ws" \
  bash "$WATCH" --arrastrar-hijas 2 >"$ARRASTRE/watch.log" 2>&1
check_igual "arrastre: idempotente, no repite el comentario de la hija pendiente" 1 \
  "$(wc -l <"$ARRASTRE/comentario-60" 2>/dev/null | tr -d ' ')"
check_igual "arrastre: idempotente, no vuelve a mover una hija ya en Lista" 1 \
  "$(wc -l <"$ARRASTRE/llamadas-set" 2>/dev/null | tr -d ' ')"

# Bloqueo por tres ciclos sin OK: marcador en el PR y task-block.sh real.
# task-block.sh publica el marcador (DEVKIT-246): necesita la propiedad PR de
# la card y el PR real -number, headRefOid, comments- para armarlo y para la
# guarda de idempotencia contra el head vigente.
tarea card-3 3 "Revisión automática" 1 "" | jq '.pr = "https://github.com/o/r/pull/41"' >"$N/card-DEVKIT-3.json"
jq -nc '{number: 41, headRefOid: "d4", comments: [], state: "OPEN"}' >"$CICLO/gh/pr.json"
: >"$N/llamadas"; : >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$WATCH" --block-pr 41 DEVKIT-3 https://github.com/o/r/pull/41 d4 3 >"$CICLO/block.log" 2>&1
OUT="$CICLO/block.log"
check_log "bloqueo: línea de resumen en bash" 'task-block-41 terminado: bash :: task-block: DEVKIT-3 Bloqueada desde Revisión automática'
check_igual "bloqueo: marcador devkit-block en el PR" 1 "$(grep -c 'devkit-block sha=d4' "$CICLO/gh/comentarios")"
check_igual "bloqueo: PR listo, pide comentar en el PR" 1 "$(grep -c 'comenta aquí' "$CICLO/gh/comentarios")"
check_igual "bloqueo: card a Bloqueada" "set card-3 Estado=Bloqueada" "$(grep '^set' "$N/llamadas")"
check_igual "bloqueo: comenta el estado anterior y el motivo" "comentar card-3 Bloqueada desde Revisión automática." \
  "$(grep '^comentar' "$N/llamadas" | head -1)"
# Idempotente: con el marcador ya publicado para el head vigente (el PR real
# ya lo tendría entre sus comentarios tras la llamada de arriba; el doble de
# `gh` no lo refleja solo, así que se agrega a mano), task-block.sh vuelto a
# llamar sobre el mismo head no lo repite.
jq '.comments += [{"body": "<!-- devkit-block sha=d4 -->\nya bloqueado"}]' "$CICLO/gh/pr.json" \
  >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 "otro motivo, mismo head" >/dev/null 2>&1
check_igual "bloqueo: mismo head, no repite el marcador" 0 "$(wc -l <"$CICLO/gh/comentarios" | tr -d ' ')"

# DEVKIT-246, H2 de pr-review #133: el marcador ya publicado para el head
# vigente no cuenta si alguien ya lo retomó -un devkit-fix posterior al
# último devkit-block, aunque el head no cambie (el corrector respondió al
# comentario humano sin empujar commits)-. Un nuevo bloqueo sobre ese mismo
# head publica otro marcador, para que `decide` en watch.sh no vea el
# bloqueo viejo como vigente y siga tratando la card como Bloqueada.
jq '.comments = [
      {"body": ("<!-- devkit-block sha=" + .headRefOid + " -->\nbloqueo viejo"), "createdAt": "T01"},
      {"body": ("<!-- devkit-fix sha=" + .headRefOid + " review=abc1234 -->\nretomado"), "createdAt": "T02"}
    ]' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 "bloqueo nuevo, mismo head" >/dev/null 2>&1
check_igual "bloqueo H2: retomado con un devkit-fix posterior, publica un marcador nuevo" 1 \
  "$(grep -c 'devkit-block sha=d4' "$CICLO/gh/comentarios")"

# DEVKIT-288: lo mismo cuando lo retomó una entrega nueva (devkit-resume).
jq '.comments[1].body = ("<!-- devkit-resume sha=" + .headRefOid + " -->\nentrega nueva")' \
  "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 "bloqueo tras entrega nueva" >/dev/null 2>&1
check_igual "bloqueo DEVKIT-288: retomado con devkit-resume, publica un marcador nuevo" 1 \
  "$(grep -c 'devkit-block sha=d4' "$CICLO/gh/comentarios")"

# DEVKIT-246, H3 de pr-review #133: un PR ya cerrado sin merge no recibe
# marcador -nadie lo va a leer-.
jq '.state = "CLOSED"' "$CICLO/gh/pr.json" >"$CICLO/gh/pr2.json" && mv "$CICLO/gh/pr2.json" "$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 "pr cerrado" >/dev/null 2>&1
check_igual "bloqueo H3: PR cerrado, no publica el marcador" 0 \
  "$(wc -l <"$CICLO/gh/comentarios" | tr -d ' ')"

# DEVKIT-506: el bucle no lee los comentarios de un PR en borrador, así que el
# marcador remite a la card y a task-start.
jq -nc '{number: 41, headRefOid: "a7", comments: [], state: "OPEN", isDraft: true}' >"$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 "CI en rojo" >/dev/null 2>&1
check_igual "bloqueo DEVKIT-506: PR en borrador, remite a En progreso y dk task-start" "1 0" \
  "$(grep -c 'muévela a En progreso y relanza con dk task-start DEVKIT-3' "$CICLO/gh/comentarios") $(grep -c 'comenta aquí' "$CICLO/gh/comentarios")"

# DEVKIT-246, H1 de pr-review #133: sin la propiedad PR en la card todavía,
# el marcador sale igual porque block_pr se la pasa a task-block.sh con
# --pr, sin depender de Notion para resolverla.
tarea card-3 3 "Revisión automática" 1 "" >"$N/card-DEVKIT-3.json"
jq -nc '{number: 41, headRefOid: "e5", comments: [], state: "OPEN"}' >"$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
env "${ciclo_env[@]}" bash "$WATCH" --block-pr 41 DEVKIT-3 https://github.com/o/r/pull/41 e5 3 \
  >"$CICLO/block-sinpr.log" 2>&1
check_igual "bloqueo H1: sin propiedad PR en la card, el marcador sale con --pr" 1 \
  "$(grep -c 'devkit-block sha=e5' "$CICLO/gh/comentarios")"

# DEVKIT-246, H1: con --pr explícito, el marcador sale aunque notion.sh card
# falle del todo -antes, sin URL explícita, el script salía en la primera
# línea que toca Notion, sin publicar nada.
jq -nc '{number: 41, headRefOid: "f6", comments: [], state: "OPEN"}' >"$CICLO/gh/pr.json"
: >"$CICLO/gh/comentarios"
salida=$(env "${ciclo_env[@]}" bash "$HERE/task-block.sh" --pr https://github.com/o/r/pull/41 DEVKIT-404 "motivo" 2>&1); rc=$?
check_igual "bloqueo H1: notion.sh card falla, el marcador sale igual" "1 1" \
  "$rc $(grep -c 'devkit-block sha=f6' "$CICLO/gh/comentarios")"

tarea card-3 3 Bloqueada 1 "" >"$N/card-DEVKIT-3.json"
: >"$N/llamadas"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 otra vez >/dev/null 2>&1
check_igual "task-block: card ya Bloqueada no se toca" 0 "$(grep -cE '^(set|comentar)' "$N/llamadas")"
check_igual "task-block: sin motivo sale con 64" 64 \
  "$(env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 >/dev/null 2>&1; echo $?)"
# DEVKIT-57: el bloqueo deja su motivo en watch.log para `devkit-run --estado`.
check_igual "task-block: motivo en watch.log" \
  "task-block.sh DEVKIT-3 Bloqueada desde Revisión automática: Tres ciclos de revisión y corrección sin veredicto OK en el PR https://github.com/o/r/pull/41; el bucle no lo toca hasta que decidas." \
  "$(grep -oE 'task-block.sh DEVKIT-3 Bloqueada desde .*' "$CICLO/run/watch.log" | head -1)"

# DEVKIT-76: una card ya Hecha (cerrada, mergeada y documentada) no se mueve
# a Bloqueada por un `task-block.sh` invocado a mano; un bloqueo ahí no lo
# lee nadie.
tarea card-3 3 Hecha 1 "" >"$N/card-DEVKIT-3.json"
: >"$N/llamadas"
salida=$(env "${ciclo_env[@]}" bash "$HERE/task-block.sh" DEVKIT-3 otra vez 2>&1); rc=$?
check_igual "task-block: card Hecha no se toca" 0 "$(grep -cE '^(set|comentar)' "$N/llamadas")"
check_igual "task-block: card Hecha se niega con error" "1 task-block: DEVKIT-3 ya está Hecha; no se bloquea" \
  "$rc $salida"

# DEVKIT_HALLAZGO_TITULO (DEVKIT-184): una card de otro proyecto bloqueada
# con la variable puesta crea el hallazgo en DEVKIT, con "Detectado en
# ITSC-1" en el cuerpo; sin la variable no crea nada; y una Clave que ya es
# de DEVKIT la omite aunque la variable venga puesta (H1 de pr-review #128).
jq -nc '{id: "card-itsc-1", estado: "Revisión automática"}' >"$N/card-ITSC-1.json"
rm -f "$N/crear-tarea-cuerpo"; : >"$N/llamadas"
env "${ciclo_env[@]}" DEVKIT_HALLAZGO_TITULO="Dominio bloqueado" \
  bash "$HERE/task-block.sh" ITSC-1 "Qué intenté: X. Qué necesito: Y." >/dev/null 2>&1
check_igual "hallazgo: crea exactamente un crear-tarea DEVKIT con el título" 1 \
  "$(grep -c '^crear-tarea DEVKIT Dominio bloqueado bug media$' "$N/llamadas")"
check_igual "hallazgo: el cuerpo cita la card y el proyecto de origen" 1 \
  "$(grep -c 'Detectado en ITSC-1' "$N/crear-tarea-cuerpo" 2>/dev/null)"

jq -nc '{id: "card-itsc-2", estado: "Revisión automática"}' >"$N/card-ITSC-2.json"
rm -f "$N/crear-tarea-cuerpo"; : >"$N/llamadas"
env "${ciclo_env[@]}" bash "$HERE/task-block.sh" ITSC-2 "otro motivo" >/dev/null 2>&1
check_igual "hallazgo: sin DEVKIT_HALLAZGO_TITULO no crea nada en DEVKIT" 0 \
  "$(grep -c '^crear-tarea' "$N/llamadas")"

tarea card-3 3 "Revisión automática" 1 "" >"$N/card-DEVKIT-3.json"
: >"$N/llamadas"
env "${ciclo_env[@]}" DEVKIT_HALLAZGO_TITULO="Dominio bloqueado" \
  bash "$HERE/task-block.sh" DEVKIT-3 "motivo" >/dev/null 2>&1
check_igual "hallazgo: una Clave ya de DEVKIT no se duplica" 0 \
  "$(grep -c '^crear-tarea' "$N/llamadas")"

# Ya existe un hallazgo con ese título en DEVKIT (H2 de pr-review #128): en
# vez de crear otro, comenta en el que ya está.
jq -nc '{id: "card-itsc-3", estado: "Revisión automática"}' >"$N/card-ITSC-3.json"
jq -nc '{id: "hallazgo-viejo", url: "https://notion.so/hallazgo-viejo", clave: "DEVKIT-500"}' \
  >"$N/buscar-titulo-resultado.json"
: >"$N/llamadas"
env "${ciclo_env[@]}" DEVKIT_HALLAZGO_TITULO="Dominio bloqueado" \
  bash "$HERE/task-block.sh" ITSC-3 "otra vez el mismo dominio" >/dev/null 2>&1
check_igual "hallazgo duplicado: no crea una card nueva" 0 "$(grep -c '^crear-tarea' "$N/llamadas")"
check_igual "hallazgo duplicado: comenta en el hallazgo existente" 1 \
  "$(grep -c '^comentar hallazgo-viejo Detectado también en ITSC-3' "$N/llamadas")"
rm -f "$N/buscar-titulo-resultado.json"

# --- task-fix vacío con CAMBIOS vigente (DEVKIT-57) --------------------------
# El caso `fix` completo por el hook --fix: devkit-run.sh real, un doble de
# `claude` que anota el modelo con que lo llaman y responde lo que diga cada
# caso, un `gh` que devuelve el último informe CAMBIOS sobre FIX_HEAD y un
# doble de task-block.sh. Con roles.toml del template y un PR sin devkit-fix,
# task-fix va por la ronda 1, `sonnet` (DEVKIT-61), y el siguiente de la
# frontera tras `sonnet`, el último, es `fable`. La card en Notion (doble)
# trae la URL del PR; gh devuelve los comentarios de FIX_COMENTARIOS.
FIX="$TMP/fix"
mkdir -p "$FIX/bin"
cat >"$FIX/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view")
    printf '{"headRefOid":"%s","reviews":[{"author":{"login":"otro"},"state":"COMMENTED","submittedAt":"T01","body":"<!-- devkit-review sha=a1b2c3d verdict=CAMBIOS -->"}],"comments":[%s]}' "$FIX_HEAD" "${FIX_COMENTARIOS:-}" ;;
  "pr comment") printf '%s\n' "$*" >>"$FIX_DIR/comentarios" ;;
  *) exit 1 ;;
esac
FIN
cat >"$FIX/claude" <<'FIN'
#!/usr/bin/env bash
modelo=""
while [ $# -gt 0 ]; do case "$1" in --model) modelo=$2; shift 2 ;; *) shift ;; esac; done
n=$(( $(cat "$FIX_DIR/llamadas" 2>/dev/null || echo 0) + 1 ))
echo "$n" >"$FIX_DIR/llamadas"
echo "$modelo" >>"$FIX_DIR/modelos"
if [ "$n" -eq 1 ]; then r=$FIX_R1; else r=$FIX_R2; fi
printf '{"result":"%s","total_cost_usd":0.01,"num_turns":2}\n' "$r"
FIN
cat >"$FIX/task-block" <<'FIN'
#!/usr/bin/env bash
printf '%s|' "$@" >"$FIX_DIR/bloqueo"
# Simula el marcador que publica el task-block.sh real (DEVKIT-246): este
# doble existe para aislar atender_fix/block_pr de Notion, no de esto.
printf 'pr comment 45 --body <!-- devkit-block sha=%s -->\n' "$FIX_HEAD" >>"$FIX_DIR/comentarios"
FIN
cat >"$FIX/notion.sh" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) printf '{"id":"card-9","clave":"%s","pr":"https://github.com/o/r/pull/45"}\n' "$2" ;;
  comentar) printf '%s\t%s\n' "$2" "$3" >>"$FIX_DIR/notion-comentarios" ;;
esac
FIN
chmod +x "$FIX/bin/gh" "$FIX/claude" "$FIX/task-block" "$FIX/notion.sh"

corre_fix() {  # corre_fix <resultado 1> <resultado 2> [head que ve gh]
  local dir
  dir=$(mktemp -d -p "$TMP")
  FIX_DIR_ACTUAL=$dir
  OUT="$dir/watch.log"
  # ROLES_OVERRIDE (vacía por defecto, sin efecto): la usa el caso de
  # presupuesto de turnos (DEVKIT-94) para forzar un roles.toml con un tope
  # bajo, sin tocar los casos de fix vacío de arriba.
  FIX_DIR="$dir" FIX_R1="$1" FIX_R2="$2" FIX_HEAD="${3:-a1b2c3d}" PATH="$FIX/bin:$PATH" \
  DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" DEVKIT_ROLES_FILE="${ROLES_OVERRIDE:-}" \
    bash "$WATCH" --fix 45 DEVKIT-9 https://github.com/o/r/pull/45 a1b2c3d a1b2c3d >"$OUT" 2>&1
}

# Dos veces "nada que corregir": alarma, relanzamiento con fable y bloqueo.
corre_fix "nada que corregir" "nada que corregir"
check_log "fix vacío: ALARMA con la frase y el modelo siguiente" \
  'ALARMA: task-fix-45-a1b2c3d terminó con "nada que corregir" con CAMBIOS vigente sobre a1b2c3d; relanzo task-fix con fable \(antes sonnet\)'
check_igual "fix vacío: relanza una vez, con el siguiente modelo" "sonnet fable" \
  "$(tr '\n' ' ' <"$FIX_DIR_ACTUAL/modelos" | sed 's/ $//')"
check_log "fix vacío: el reintento repite y se registra" 'ALARMA: task-fix-45-a1b2c3d-reintento también terminó con "nada que corregir"'
check_igual "fix vacío: bloquea la card con task-block.sh, con --pr explícito (H1, DEVKIT-246)" \
  "--pr|https://github.com/o/r/pull/45|DEVKIT-9" \
  "$(cut -d'|' -f1-3 "$FIX_DIR_ACTUAL/bloqueo" 2>/dev/null)"
check_igual "fix vacío: marcador devkit-block en el PR" 1 \
  "$(grep -c 'devkit-block sha=a1b2c3d' "$FIX_DIR_ACTUAL/comentarios" 2>/dev/null)"

# El segundo modelo sí corrige: una alarma, sin bloqueo.
corre_fix "informe desactualizado, esperando a pr-review" "H1 | atendido | 1234abc"
check_log "fix vacío: informe desactualizado también dispara la alarma" \
  'ALARMA: task-fix-45-a1b2c3d terminó con "informe desactualizado"'
check_igual "fix vacío: si el reintento corrige, no bloquea" "2 no" \
  "$(cat "$FIX_DIR_ACTUAL/llamadas") $([ -e "$FIX_DIR_ACTUAL/bloqueo" ] && echo si || echo no)"

# "informe desactualizado" legítimo: el head ya cambió, no hay CAMBIOS vigente
# sobre el head atendido. Ni alarma ni relanzamiento.
corre_fix "informe desactualizado, esperando a pr-review" "no debe correr" b2c3d4e
check_igual "fix vacío: con el head ya cambiado no hay alarma" "0 1" \
  "$(grep -c 'ALARMA' "$OUT") $(cat "$FIX_DIR_ACTUAL/llamadas")"

# --- Guarda de `launched` con el informe incluido (DEVKIT-101) --------------
# `caso_fix`/`caso_revisar` son las mismas funciones que usa el bucle
# principal: con el mismo informe ya lanzado, avisan una sola vez y no
# relanzan nada; con un informe nuevo, marcan y lanzan de verdad. Reutilizan
# los dobles de `--fix` (task-fix) y de `corre_doble` (pr-review), en un
# directorio propio por escenario para que `launched` persista entre las dos
# llamadas de cada prueba.
corre_caso_fix_dos_veces() {  # corre_caso_fix_dos_veces <dir> <informe 1> <informe 2>
  local dir=$1 informe1=$2 informe2=$3
  OUT="$dir/watch.log"
  FIX_DIR="$dir" FIX_R1="H1 | atendido | 1234abc" FIX_R2="no debe correr" FIX_HEAD="a1b2c3d" \
  PATH="$FIX/bin:$PATH" DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-fix 45 DEVKIT-9 https://github.com/o/r/pull/45 a1b2c3d a1b2c3d "$informe1" >"$OUT" 2>&1
  FIX_DIR="$dir" FIX_R1="H1 | atendido | 1234abc" FIX_R2="no debe correr" FIX_HEAD="a1b2c3d" \
  PATH="$FIX/bin:$PATH" DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-fix 45 DEVKIT-9 https://github.com/o/r/pull/45 a1b2c3d a1b2c3d "$informe2" >>"$OUT" 2>&1
}

DIR_MISMO_INFORME=$(mktemp -d -p "$TMP")
corre_caso_fix_dos_veces "$DIR_MISMO_INFORME" T01 T01
check_igual "DEVKIT-101 (fix): mismo informe, no relanza task-fix" 1 \
  "$(cat "$DIR_MISMO_INFORME/llamadas" 2>/dev/null || echo 0)"
check_log "DEVKIT-101 (fix): avisa una vez que ya está lanzada para este informe" \
  'PR #45 \(DEVKIT-9\) fix ya lanzada para este informe; esperando'
check_igual "DEVKIT-101 (fix): el aviso no se repite" 1 \
  "$(grep -c 'ya lanzada para este informe; esperando' "$OUT")"

DIR_INFORME_NUEVO=$(mktemp -d -p "$TMP")
corre_caso_fix_dos_veces "$DIR_INFORME_NUEVO" T01 T03
check_igual "DEVKIT-101 (fix): informe nuevo relanza task-fix" 2 \
  "$(cat "$DIR_INFORME_NUEVO/llamadas" 2>/dev/null || echo 0)"
check_igual "DEVKIT-101 (fix): informe nuevo, sin aviso de 'ya lanzada'" 0 \
  "$(grep -c 'ya lanzada para este informe' "$OUT")"

corre_caso_revisar_dos_veces() {  # corre_caso_revisar_dos_veces <dir> <ref 1> <informe 1> <ref 2> <informe 2>
  local dir=$1 ref1=$2 informe1=$3 ref2=$4 informe2=$5
  OUT="$dir/watch.log"
  DEVKIT_TEST_COUNT="$dir/llamadas" DEVKIT_TEST_FAILS=0 DEVKIT_TEST_RESULT=listo \
  DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
    bash "$WATCH" --caso-revisar 9 DEVKIT-9 abc1234 "$ref1" "$informe1" >"$OUT" 2>&1
  DEVKIT_TEST_COUNT="$dir/llamadas" DEVKIT_TEST_FAILS=0 DEVKIT_TEST_RESULT=listo \
  DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
    bash "$WATCH" --caso-revisar 9 DEVKIT-9 abc1234 "$ref2" "$informe2" >>"$OUT" 2>&1
}

DIR_REVISAR_MISMO=$(mktemp -d -p "$TMP")
corre_caso_revisar_dos_veces "$DIR_REVISAR_MISMO" abc1234 T01 abc1234 T01
check_igual "DEVKIT-101 (revisar): mismo informe, no relanza pr-review" 1 \
  "$(cat "$DIR_REVISAR_MISMO/llamadas" 2>/dev/null || echo 0)"
check_log "DEVKIT-101 (revisar): avisa una vez que ya está lanzada para este informe" \
  'PR #9 \(DEVKIT-9\) revisar ya lanzada para este informe; esperando'

DIR_REVISAR_NUEVO=$(mktemp -d -p "$TMP")
corre_caso_revisar_dos_veces "$DIR_REVISAR_NUEVO" abc1234 T01 abc1234 T03
check_igual "DEVKIT-101 (revisar): informe nuevo relanza pr-review" 2 \
  "$(cat "$DIR_REVISAR_NUEVO/llamadas" 2>/dev/null || echo 0)"

# `caso_fix_humano` pasa por la misma guarda (DEVKIT-101 H1): antes, un
# comentario humano ya lanzado se descartaba en silencio si el task-fix
# correspondiente no llegaba a publicar nada (cuota, error, corte de
# presupuesto), y como la clave solo lleva $ref, nada lo destrababa. Ahora
# avisa una vez, igual que `fix` y `revisar`.
corre_caso_fix_humano_dos_veces() {  # corre_caso_fix_humano_dos_veces <dir> <ref>
  local dir=$1 ref=$2 extra
  extra=$(printf 'comentario humano' | base64)
  OUT="$dir/watch.log"
  FIX_DIR="$dir" FIX_R1="H1 | atendido | 1234abc" FIX_R2="no debe correr" FIX_HEAD="a1b2c3d" \
  PATH="$FIX/bin:$PATH" DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-fix-humano 45 DEVKIT-9 "$ref" "$extra" >"$OUT" 2>&1
  FIX_DIR="$dir" FIX_R1="H1 | atendido | 1234abc" FIX_R2="no debe correr" FIX_HEAD="a1b2c3d" \
  PATH="$FIX/bin:$PATH" DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-fix-humano 45 DEVKIT-9 "$ref" "$extra" >>"$OUT" 2>&1
}

DIR_FIX_HUMANO_MISMO=$(mktemp -d -p "$TMP")
corre_caso_fix_humano_dos_veces "$DIR_FIX_HUMANO_MISMO" a1b2c3d
check_igual "DEVKIT-101 H1 (fix-humano): mismo comentario, no relanza dos veces" 1 \
  "$(cat "$DIR_FIX_HUMANO_MISMO/llamadas" 2>/dev/null || echo 0)"
check_log "DEVKIT-101 H1 (fix-humano): avisa una vez que ya está lanzada" \
  'PR #45 \(DEVKIT-9\) fix-humano ya lanzada para este informe; esperando'
check_igual "DEVKIT-101 H1 (fix-humano): el aviso no se repite" 1 \
  "$(grep -c 'ya lanzada para este informe; esperando' "$OUT")"

DIR_FIX_HUMANO_NUEVO=$(mktemp -d -p "$TMP")
corre_caso_fix_humano_dos_veces "$DIR_FIX_HUMANO_NUEVO" a1b2c3d
corre_caso_fix_humano_dos_veces "$DIR_FIX_HUMANO_NUEVO" e5f6a7b
check_igual "DEVKIT-101 H1 (fix-humano): comentario nuevo (otro \$ref) relanza" 2 \
  "$(cat "$DIR_FIX_HUMANO_NUEVO/llamadas" 2>/dev/null || echo 0)"

# --- Caso `mezclar` (DEVKIT-262) ---------------------------------------------
# `caso_mezclar` pasa por la misma guarda que `fix`/`revisar`/`fix-humano`:
# clave `mezclar:<num>:<head>`, sin `$ref` ni informe -depende solo del head
# en conflicto-. Reutiliza los dobles de `$FIX` (devkit-run.sh real, `claude`
# de doble): `caso_mezclar` no consulta `gh`, así que ni siquiera hace falta
# su doble para esta prueba.
corre_caso_mezclar_dos_veces() {  # corre_caso_mezclar_dos_veces <dir> <head 1> <head 2>
  local dir=$1 head1=$2 head2=$3
  OUT="$dir/watch.log"
  FIX_DIR="$dir" FIX_R1="listo" FIX_R2="listo" FIX_HEAD="$head1" PATH="$FIX/bin:$PATH" \
  DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-mezclar 45 DEVKIT-9 "$head1" >"$OUT" 2>&1
  FIX_DIR="$dir" FIX_R1="listo" FIX_R2="listo" FIX_HEAD="$head2" PATH="$FIX/bin:$PATH" \
  DEVKIT_CLAUDE_BIN="$FIX/claude" DEVKIT_RUN_DIR="$dir/run" DEVKIT_WS="$dir" \
  DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" DEVKIT_TASK_BLOCK_BIN="$FIX/task-block" \
  DEVKIT_NOTION_BIN="$FIX/notion.sh" \
    bash "$WATCH" --caso-mezclar 45 DEVKIT-9 "$head2" >>"$OUT" 2>&1
}

DIR_MEZCLAR_MISMO=$(mktemp -d -p "$TMP")
corre_caso_mezclar_dos_veces "$DIR_MEZCLAR_MISMO" a1b2c3d a1b2c3d
check_igual "DEVKIT-262 (mezclar): mismo head, no relanza task-fix dos veces" 1 \
  "$(cat "$DIR_MEZCLAR_MISMO/llamadas" 2>/dev/null || echo 0)"
check_log "DEVKIT-262 (mezclar): avisa una vez que ya está lanzada para ese head" \
  'PR #45 \(DEVKIT-9\) mezclar ya lanzada para este informe; esperando'

DIR_MEZCLAR_NUEVO=$(mktemp -d -p "$TMP")
corre_caso_mezclar_dos_veces "$DIR_MEZCLAR_NUEVO" a1b2c3d e5f6a7b
check_igual "DEVKIT-262 (mezclar): head nuevo (tras el merge) relanza task-fix" 2 \
  "$(cat "$DIR_MEZCLAR_NUEVO/llamadas" 2>/dev/null || echo 0)"

# --- Presupuesto de turnos, meta que avisa sin bloquear, vía task-fix
# (DEVKIT-94, DEVKIT-105) ---------------------------------------------------
# atender_fix también lanza con `run_skill`/`--sync`: mismo aviso que el caso
# de pr-review de arriba, con `/task-fix DEVKIT-9` (la Clave sí viaja en el
# prompt, a diferencia de `/pr-review <N>`). roles.toml del template con
# `presupuesto.task-fix` bajado a 1: el doble de `claude` de `corre_fix`
# siempre responde `num_turns=2`, así que lo excede desde el primer llamado y
# no llega a la lógica de "fix vacío" (H1 del informe sobre el PR #68).
# Exceder el presupuesto no bloquea (DEVKIT-105): task-block.sh no se llama.
ROLES_PRESUPUESTO_FIX="$TMP/roles-presupuesto-task-fix.toml"
sed -E 's/^presupuesto\.task-fix = [0-9]+/presupuesto.task-fix = 1/' \
  "$HERE/../agents/roles.toml" > "$ROLES_PRESUPUESTO_FIX"
ROLES_OVERRIDE="$ROLES_PRESUPUESTO_FIX" \
  corre_fix "H1 | atendido | 1234abc" "no debe correr"
check_igual "presupuesto (task-fix): la ALARMA de exceso queda en el watch.log real" 1 \
  "$(grep -coE 'ALARMA: presupuesto excedido \(2 turnos, presupuesto 1\)' "$FIX_DIR_ACTUAL/run/watch.log" 2>/dev/null)"
check_igual "presupuesto (task-fix): un solo llamado, no llega al reintento de fix vacío" 1 \
  "$(cat "$FIX_DIR_ACTUAL/llamadas")"
check_igual "presupuesto (task-fix): no bloquea con task-block.sh" "" \
  "$(cat "$FIX_DIR_ACTUAL/bloqueo" 2>/dev/null)"
check_igual "presupuesto (task-fix): el comentario cita el presupuesto y los turnos usados" 1 \
  "$(grep -coE 'Presupuesto excedido: 2 turnos contra 1 en task-fix; el ciclo sigue' "$FIX_DIR_ACTUAL/notion-comentarios" 2>/dev/null)"
ROLES_OVERRIDE=""

# --- Escalera de modelos por ronda (DEVKIT-61) -------------------------------
# El PR ya tiene dos devkit-fix: el task-fix que lanza el bucle es la ronda 3,
# que en el roles.toml del template es `opus:high`.
FIX_COMENTARIOS='{"author":{"login":"bot"},"createdAt":"T02","body":"<!-- devkit-fix sha=b2 review=a1 -->"},{"author":{"login":"bot"},"createdAt":"T04","body":"<!-- devkit-fix sha=c3 review=b2 -->"}' \
  corre_fix "H1 | atendido | 1234abc" "no debe correr"
check_igual "rondas: el task-fix de la tercera ronda corre con opus" "opus" \
  "$(tr '\n' ' ' <"$FIX_DIR_ACTUAL/modelos" | sed 's/ $//')"
check_log "rondas: watch.log dice ronda=3 con modelo y esfuerzo" \
  'task-fix-45-a1b2c3d terminado: modelo=opus esfuerzo=high ronda=3 '
# La línea con ronda= sigue sumando en el costo del ciclo.
check_igual "rondas: cycle_cost suma la línea con ronda=" "0.0100" \
  "$(bash "$WATCH" --cycle-cost 45 "$OUT")"

# --- Limpieza local de task-close.sh: los tres silencios pasan a una línea de
# watch.log (DEVKIT-63). Repositorio real (origin bare + clon), porque el
# bug -el candado ocupado por el `task-start` de la siguiente hija, que la
# "Limpieza local" toma sin que el bucle de merges lo sepa, ver el comentario
# junto a `no_limpia` en task-close.sh- solo se ve con `git` de verdad.
LIMP="$TMP/limpieza"
mkdir -p "$LIMP"
git init -q --bare "$LIMP/origin.git"
git init -q "$LIMP/seed"
git -C "$LIMP/seed" config user.email t@t.com
git -C "$LIMP/seed" config user.name t
git -C "$LIMP/seed" commit -q --allow-empty -m base
git -C "$LIMP/seed" branch -M main
git -C "$LIMP/seed" remote add origin "$LIMP/origin.git"
git -C "$LIMP/seed" push -q origin main
git clone -q "$LIMP/origin.git" "$LIMP/ws"
git -C "$LIMP/ws" config user.email t@t.com
git -C "$LIMP/ws" config user.name t
git -C "$LIMP/ws" switch -q -c feat/DEVKIT-3-algo
git -C "$LIMP/ws" commit -q --allow-empty -m rama
git -C "$LIMP/ws" push -q origin feat/DEVKIT-3-algo
LIMP_SHA=$(git -C "$LIMP/ws" rev-parse HEAD)

# Card ya Hecha y marcador `devkit-closed` ya publicado: task-close.sh entra
# directo a la sección de Limpieza local sin tocar Notion ni GitHub de nuevo.
tarea card-3 3 Hecha 1 "" >"$N/card-DEVKIT-3.json"
jq -nc --arg sha "$LIMP_SHA" '{state:"MERGED", number:40, url:"https://github.com/o/r/pull/40",
    headRefOid:$sha, mergeCommit:{oid:"f9"}, comments:[{body:"<!-- devkit-closed sha=f9 -->"}],
    body:"", reviews:[]}' >"$CICLO/gh/pr.json"

limp_run() {  # limp_run <run-dir>
  env FAKE_NOTION="$N" FAKE_GH="$CICLO/gh" PATH="$CICLO/bin:$PATH" \
      DEVKIT_NOTION_BIN="$CICLO/notion.sh" DEVKIT_RUN_BIN="$CICLO/devkit-run.sh" \
      DEVKIT_PS_BIN="$CICLO/ps-vacio" DEVKIT_WS="$LIMP/ws" DEVKIT_RUN_DIR="$1" DEVKIT_HOY=2026-09-16 \
      bash "$HERE/task-close.sh" DEVKIT-3 40 >/dev/null 2>&1
}
limp_sin_linea() {  # limp_sin_linea <watch.log>
  [ -f "$1" ] && grep -c 'no limpia el workspace' "$1" || echo 0
}

# 1. Árbol sucio: no toca nada, la rama sigue viva y el motivo queda en
#    watch.log.
echo cambio >"$LIMP/ws/sucio.txt"
R1="$TMP/limp-sucio"; mkdir -p "$R1"
limp_run "$R1"
OUT="$R1/watch.log"
check_log "limpieza: árbol sucio queda en watch.log" \
  'task-close\.sh DEVKIT-3 no limpia el workspace: árbol sucio'
check_igual "limpieza: árbol sucio no cambia de rama" feat/DEVKIT-3-algo \
  "$(git -C "$LIMP/ws" rev-parse --abbrev-ref HEAD)"
rm -f "$LIMP/ws/sucio.txt"

# 2. Candado ocupado por otra skill (el caso real del 2026-09-16): tampoco
#    toca nada, y también queda dicho.
R2="$TMP/limp-candado"; mkdir -p "$R2"
mkfifo "$R2/suelta"
(
  exec 9>"$R2/skill.lock"
  flock 9
  touch "$R2/tomado"
  exec 3<>"$R2/suelta"
  read -r -t 300 -u 3 _
) &
holder=$!
esperar test -e "$R2/tomado"
limp_run "$R2"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
OUT="$R2/watch.log"
check_log "limpieza: candado ocupado queda en watch.log" \
  'task-close\.sh DEVKIT-3 no limpia el workspace: candado ocupado'
check_igual "limpieza: candado ocupado no cambia de rama" feat/DEVKIT-3-algo \
  "$(git -C "$LIMP/ws" rev-parse --abbrev-ref HEAD)"

# 3. Árbol limpio y candado libre: el caso feliz, sin ninguna línea de aviso.
R3="$TMP/limp-limpio"; mkdir -p "$R3"
limp_run "$R3"
check_igual "limpieza: árbol limpio vuelve a main" main \
  "$(git -C "$LIMP/ws" rev-parse --abbrev-ref HEAD)"
check_igual "limpieza: árbol limpio borra la rama local" "" \
  "$(git -C "$LIMP/ws" branch --list feat/DEVKIT-3-algo)"
check_igual "limpieza: árbol limpio no deja línea de no-limpia" 0 \
  "$(limp_sin_linea "$R3/watch.log")"

# --- Reacción inmediata (DEVKIT-108) ----------------------------------------
# `sleep_or_poke` corta la espera apenas aparece /run/devkit/poke, sin
# esperar el resto de los segundos pedidos: es lo que hace que tocar el
# archivo desde review-publish.sh/task-submit.sh/devkit-run.sh --worker
# despierte al bucle en vez de esperar el resto del intervalo.
POKE_DIR=$(mktemp -d -p "$TMP")
( sleep 0.3; touch "$POKE_DIR/poke" ) &
POKE_MS=$(DEVKIT_RUN_DIR="$POKE_DIR" bash "$WATCH" --sleep-or-poke 20)
if [ "$POKE_MS" -lt 15000 ]; then
  printf 'ok   %-58s %sms\n' "poke: sleep_or_poke corta la espera antes de los 20s" "$POKE_MS"
else
  printf 'FAIL %-58s tardó %sms, no cortó\n' "poke: sleep_or_poke corta la espera antes de los 20s" "$POKE_MS"
  fail=1
fi
check_igual "poke: sleep_or_poke borra el archivo al despertar" 0 \
  "$([ -e "$POKE_DIR/poke" ] && echo 1 || echo 0)"

# `procesar_pr` encadena decide+actúa sin dormir hasta un estado terminal: un
# PR nuevo pasa por pr-review (CAMBIOS) -> task-fix -> pr-review (OK) ->
# task-document.sh + lanzar_cola -> nada, todo en una sola llamada. `gh` y
# `devkit-run.sh` son dobles con estado propio en $PP_STATE: el segundo
# simula lo que review-publish.sh/fix-publish.sh publicarían de verdad
# (nuevo devkit-review o devkit-fix) para que la siguiente vuelta de `decide`
# dentro de la misma llamada vea el cambio, igual que pasaría contra GitHub.
PP=$(mktemp -d -p "$TMP")
PP_STATE="$PP/state"
mkdir -p "$PP_STATE" "$PP/bin" "$PP/run"
echo a1b2c3d >"$PP_STATE/head"
: >"$PP_STATE/reviews"
: >"$PP_STATE/comments"
: >"$PP_STATE/gh-calls"

cat >"$PP/bin/gh" <<'FIN'
#!/usr/bin/env bash
d="$PP_STATE"
printf '%s %s\n' "$1" "$2" >>"$d/gh-calls"
case "$1 $2" in
  "pr view")
    head=$(cat "$d/head")
    revs=$(paste -sd',' "$d/reviews" 2>/dev/null)
    coms=$(paste -sd',' "$d/comments" 2>/dev/null)
    printf '{"headRefOid":"%s","reviews":[%s],"comments":[%s],"body":"## Qué cambia\\nalgo"}' \
      "$head" "$revs" "$coms"
    ;;
  "pr comment") cat >/dev/null ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$PP/bin/gh"

cat >"$PP/devkit-run" <<'FIN'
#!/usr/bin/env bash
d="$PP_STATE"
case "$1" in
  --rol)
    echo "sonnet medium - 1"
    ;;
  --sync)
    head=$(cat "$d/head")
    case "$2" in
      "/pr-review "*)
        n=$(( $(cat "$d/pr-calls" 2>/dev/null || echo 0) + 1 ))
        echo "$n" >"$d/pr-calls"
        if [ "$n" -eq 1 ]; then
          printf '{"author":{"login":"humano"},"state":"COMMENTED","submittedAt":"T01","body":"<!-- devkit-review sha=%s verdict=CAMBIOS -->"}\n' \
            "$head" >>"$d/reviews"
        else
          printf '{"author":{"login":"humano"},"state":"COMMENTED","submittedAt":"T03","body":"<!-- devkit-review sha=%s verdict=OK -->"}\n' \
            "$head" >>"$d/reviews"
        fi
        ;;
      "/task-fix "*)
        printf '{"author":{"login":"bot"},"createdAt":"T02","body":"<!-- devkit-fix sha=%s review=%s -->"}\n' \
          "$head" "$head" >>"$d/comments"
        ;;
    esac
    printf '{"result":"listo","total_cost_usd":0.01,"num_turns":3}\n'
    ;;
  --resumen) echo "resumen" ;;
  --guardar-transcripcion) exit 0 ;;
  --pregunta-abierta) exit 1 ;;
  --presupuesto-corte) exit 0 ;;
  --siguiente-modelo) echo fable ;;
  *) exit 0 ;;
esac
FIN
chmod +x "$PP/devkit-run"

cat >"$PP/task-document" <<'FIN'
#!/usr/bin/env bash
d="$PP_STATE"
head=$(cat "$d/head")
printf '%s %s\n' "$1" "$2" >>"$d/task-document-llamadas"
printf '{"author":{"login":"bot"},"createdAt":"T04","body":"<!-- devkit-doc sha=%s -->"}\n' \
  "$head" >>"$d/comments"
echo "task-document: $1 documentado: https://notion.so/doc-x"
FIN
chmod +x "$PP/task-document"

cat >"$PP/cola" <<'FIN'
#!/usr/bin/env bash
# Solo cuenta las consultas de la siguiente Tarea, no la de --planificar
# (DEVKIT-517).
[ "${1:-}" != --planificar ] || exit 0
printf '%s\n' "$*" >>"$PP_STATE/cola-llamadas"
FIN
chmod +x "$PP/cola"

PP_INICIO=$(date +%s%N)
PP_STATE="$PP_STATE" PATH="$PP/bin:$PATH" DEVKIT_RUN_BIN="$PP/devkit-run" \
DEVKIT_TASK_DOCUMENT_BIN="$PP/task-document" DEVKIT_COLA_BIN="$PP/cola" \
DEVKIT_RUN_DIR="$PP/run" DEVKIT_WS="$PP" \
  bash "$WATCH" --procesar-pr 77 https://github.com/o/r/pull/77 "DEVKIT-9 algo" "" \
  >"$PP/watch.log" 2>&1
PP_FIN=$(date +%s%N)
PP_MS=$(( (PP_FIN - PP_INICIO) / 1000000 ))

if [ "$PP_MS" -lt 10000 ]; then
  printf 'ok   %-58s %sms\n' "procesar_pr: cadena completa en menos de 10s" "$PP_MS"
else
  printf 'FAIL %-58s tardó %sms\n' "procesar_pr: cadena completa en menos de 10s" "$PP_MS"
  fail=1
fi
OUT="$PP/watch.log"
check_log "procesar_pr: sin informe, lanza pr-review" \
  'PR #77 \(DEVKIT-9\) head a1b2c3d sin informe: lanzando pr-review'
check_log "procesar_pr: CAMBIOS lanza task-fix en el mismo tick" \
  'PR #77 \(DEVKIT-9\) CAMBIOS en a1b2c3d: lanzando task-fix'
check_log "procesar_pr: respuesta sin push lanza pr-review otra vez, en el mismo tick" \
  'PR #77 \(DEVKIT-9\) head a1b2c3d con respuesta sin push: lanzando pr-review otra vez'
check_log "procesar_pr: OK lanza task-document.sh en el mismo tick" \
  'PR #77 \(DEVKIT-9\) OK en a1b2c3d: task-document\.sh'
check_igual "procesar_pr: pr-review corrió dos veces (CAMBIOS y OK)" 2 \
  "$(cat "$PP_STATE/pr-calls" 2>/dev/null || echo 0)"
check_igual "procesar_pr: task-fix corrió una sola vez" 1 \
  "$(grep -c 'devkit-fix' "$PP_STATE/comments" 2>/dev/null || echo 0)"
check_igual "procesar_pr: task-document.sh corrió una sola vez" 1 \
  "$(wc -l <"$PP_STATE/task-document-llamadas" 2>/dev/null | tr -d ' ')"
check_igual "procesar_pr: OK encadena vía cola.sh (lanzar_cola) una sola vez, en el mismo tick" 1 \
  "$(wc -l <"$PP_STATE/cola-llamadas" 2>/dev/null | tr -d ' ')"
# Cinco vueltas de la cadena (revisar, fix, revisar, documentar, nada), más
# la consulta que hace `atender_fix` para saber si task-fix respondió vacío
# (DEVKIT-57): seis en total, y ninguna más -la cadena para sola al llegar a
# `nada`, sin seguir consultando GitHub.
check_igual "procesar_pr: se detiene tras llegar a nada, sin de más" 6 \
  "$(grep -c '^pr view$' "$PP_STATE/gh-calls" 2>/dev/null || echo 0)"

# --- Desbloqueo en los dos órdenes (DEVKIT-288) ------------------------------
# PR bloqueado sin ningún informe. El humano mueve la card a Revisión
# automática y comenta, en un orden u otro; cada paso es una pasada sobre el
# PR. `decide` no lee Notion: lo que levanta el bloqueo es el comentario.
DES=$(mktemp -d -p "$TMP")
cat >"$DES/notion.sh" <<'FIN'
#!/usr/bin/env bash
[ "$1" = card ] || exit 1
printf '{"id":"card-9","clave":"%s","estado":"%s"}\n' "$2" "$(cat "$PP_STATE/estado-card")"
FIN
chmod +x "$DES/notion.sh"
des_preparar() {  # des_preparar <Estado de la card>
  rm -rf "$DES/state" "$DES/run"
  mkdir -p "$DES/state" "$DES/run"
  echo a1b2c3d >"$DES/state/head"
  : >"$DES/state/reviews"; : >"$DES/state/gh-calls"; : >"$DES/watch.log"
  comment "$BOT" T01 '<!-- devkit-block sha=a1b2c3d -->' >"$DES/state/comments"
  printf '\n' >>"$DES/state/comments"
  echo "$1" >"$DES/state/estado-card"
}
des_comentar() {
  comment humano T02 'corre la revisión tal cual' >>"$DES/state/comments"
  printf '\n' >>"$DES/state/comments"
}
des_pasada() {
  PP_STATE="$DES/state" PATH="$PP/bin:$PATH" DEVKIT_RUN_BIN="$PP/devkit-run" \
  DEVKIT_NOTION_BIN="$DES/notion.sh" DEVKIT_TASK_DOCUMENT_BIN="$PP/task-document" \
  DEVKIT_COLA_BIN="$PP/cola" DEVKIT_RUN_DIR="$DES/run" DEVKIT_WS="$PP" \
    bash "$WATCH" --procesar-pr 73 https://github.com/o/r/pull/73 "DEVKIT-9 algo" "" \
    >>"$DES/watch.log" 2>&1
}
des_fix() { grep -c 'comentario humano de T02: lanzando task-fix' "$DES/watch.log"; }
des_revisiones() { grep -c 'lanzando pr-review' "$DES/watch.log"; }
des_espera() { cat "$DES/run/esperando-comentario/DEVKIT-9" 2>/dev/null || echo no; }

# Orden 1: mover la card y luego comentar.
des_preparar "Bloqueada"; des_pasada
check_igual "desbloqueo, mover y comentar: bloqueada, no lanza ni espera comentario" "0 0 no" \
  "$(des_fix) $(des_revisiones) $(des_espera)"
echo "Revisión automática" >"$DES/state/estado-card"; des_pasada; des_pasada
check_igual "desbloqueo, mover sin comentar: el monitor sabe que falta el comentario" "0 0 73" \
  "$(des_fix) $(des_revisiones) $(des_espera)"
check_igual "desbloqueo, mover sin comentar: se anota una sola vez" 1 \
  "$(grep -c 'esperando comentario en el PR' "$DES/watch.log")"
des_comentar; des_pasada
check_igual "desbloqueo, mover y comentar: lanza task-fix en la primera pasada" "1 no" \
  "$(des_fix) $(des_espera)"
check_igual "desbloqueo, mover y comentar: tras la respuesta, sigue el ciclo (dos revisiones)" 2 "$(des_revisiones)"

# Orden 2: comentar y luego mover la card.
des_preparar "Bloqueada"; des_comentar; des_pasada
check_igual "desbloqueo, comentar y mover: lanza task-fix sin esperar a la card" "1 2 no" \
  "$(des_fix) $(des_revisiones) $(des_espera)"


# --- Draft: fuera del ciclo automático (DEVKIT-250) -------------------------
# Un PR draft no lanza pr-review/task-fix/task-document/bloqueo, ni toca la
# card. `procesar_pr` corta apenas ve `isDraft=true` -del mismo `gh pr list`
# que ya arma la lista de PRs en `pasada`, simulado acá con el sexto argumento
# de `--procesar-pr`- sin siquiera llamar a `gh pr view`: el doble de `gh` de
# abajo falla si alguien lo intenta.
DRAFT=$(mktemp -d -p "$TMP")
mkdir -p "$DRAFT/run" "$DRAFT/bin"
cat >"$DRAFT/bin/gh" <<'FIN'
#!/usr/bin/env bash
echo "gh no debería llamarse para un PR draft" >&2
exit 1
FIN
chmod +x "$DRAFT/bin/gh"

mkdir -p "$DRAFT/run/esperando-comentario"
echo 90 >"$DRAFT/run/esperando-comentario/DEVKIT-90"
DEVKIT_RUN_DIR="$DRAFT/run" PATH="$DRAFT/bin:$PATH" DEVKIT_WATCH_BOT=bot \
  bash "$WATCH" --procesar-pr 90 https://github.com/o/r/pull/90 "DEVKIT-90 algo" "" true \
  >"$DRAFT/watch.log" 2>&1
OUT="$DRAFT/watch.log"
check_log "draft: primera vez, avisa una línea y no toca gh" \
  'PR #90 \(DEVKIT-90\) en draft; el bucle no lo toca'
check_igual "draft: deja de anunciar que espera un comentario (DEVKIT-288)" no \
  "$([ -f "$DRAFT/run/esperando-comentario/DEVKIT-90" ] && echo si || echo no)"

# Segunda pasada sobre el mismo PR, todavía draft: no repite la línea.
DEVKIT_RUN_DIR="$DRAFT/run" PATH="$DRAFT/bin:$PATH" DEVKIT_WATCH_BOT=bot \
  bash "$WATCH" --procesar-pr 90 https://github.com/o/r/pull/90 "DEVKIT-90 algo" "" true \
  >>"$DRAFT/watch.log" 2>&1
check_igual "draft: solo avisa una vez mientras siga en draft" 1 \
  "$(grep -c 'en draft; el bucle no lo toca' "$OUT")"

# Al dejar de ser draft (`gh pr ready`), la siguiente pasada avisa y lo toma
# como un head cualquiera sin informe: lanza pr-review, sin nada especial.
DRAFT2=$(mktemp -d -p "$TMP")
mkdir -p "$DRAFT2/run" "$DRAFT2/bin"
cat >"$DRAFT2/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") printf '{"headRefOid":"d1d1d1d","reviews":[],"comments":[],"body":"","isDraft":false}' ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$DRAFT2/bin/gh"
cat >"$DRAFT2/devkit-run" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  --rol) echo "sonnet medium - 1" ;;
  --sync) printf '{"result":"listo","total_cost_usd":0.01,"num_turns":2}\n' ;;
  --resumen) echo resumen ;;
  --guardar-transcripcion) exit 0 ;;
  --pregunta-abierta) exit 1 ;;
  --presupuesto-corte) exit 0 ;;
  *) exit 0 ;;
esac
FIN
chmod +x "$DRAFT2/devkit-run"

# Primero, marcado como draft: ni pisa gh pr view.
DEVKIT_RUN_DIR="$DRAFT2/run" PATH="$DRAFT2/bin:$PATH" DEVKIT_WATCH_BOT=bot \
DEVKIT_RUN_BIN="$DRAFT2/devkit-run" \
  bash "$WATCH" --procesar-pr 91 https://github.com/o/r/pull/91 "DEVKIT-91 algo" "" true \
  >"$DRAFT2/watch.log" 2>&1
# Ahora `gh pr list` ya no lo trae como draft: la próxima pasada lo toma.
DEVKIT_RUN_DIR="$DRAFT2/run" PATH="$DRAFT2/bin:$PATH" DEVKIT_WATCH_BOT=bot \
DEVKIT_RUN_BIN="$DRAFT2/devkit-run" \
  bash "$WATCH" --procesar-pr 91 https://github.com/o/r/pull/91 "DEVKIT-91 algo" "" false \
  >>"$DRAFT2/watch.log" 2>&1
OUT="$DRAFT2/watch.log"
check_log "draft: al pasar a listo, avisa" \
  'PR #91 \(DEVKIT-91\) ya no está en draft: el bucle lo toma'
check_log "draft: listo, sin informe, lanza pr-review" \
  'PR #91 \(DEVKIT-91\) head d1d1d1d sin informe: lanzando pr-review'

# --- DEVKIT-137: watch.sh obedece el modo -----------------------------------
# modo_actual() (copia de la de devkit-run.sh): trabajo por defecto, pausa y
# alto desde MODO_FILE, cualquier otro valor cae a trabajo.
MODO_TMP=$(mktemp -d -p "$TMP")
check_igual "modo_actual sin archivo: trabajo" trabajo \
  "$(DEVKIT_RUN_DIR="$MODO_TMP" bash "$WATCH" --modo-actual)"
printf pausa >"$MODO_TMP/modo"
check_igual "modo_actual con pausa" pausa "$(DEVKIT_RUN_DIR="$MODO_TMP" bash "$WATCH" --modo-actual)"
printf alto >"$MODO_TMP/modo"
check_igual "modo_actual con alto" alto "$(DEVKIT_RUN_DIR="$MODO_TMP" bash "$WATCH" --modo-actual)"
printf basura >"$MODO_TMP/modo"
check_igual "modo_actual con un valor que no reconoce: trabajo" trabajo \
  "$(DEVKIT_RUN_DIR="$MODO_TMP" bash "$WATCH" --modo-actual)"

# --- Pausa: `intentar_lanzar_cola` es la única guarda (criterio 1) ----------
# La misma guarda que usan tanto el sondeo sin nada en curso como el
# encadenamiento tras documentar (dentro de `procesar_pr`): en pausa no
# llama a cola.sh, y sale con 75 (código propio, no el de `lanzar_cola`) para
# que quien llama sepa que no se intentó de verdad, no que cola.sh respondió
# vacío.
GATE=$(mktemp -d -p "$TMP")
mkdir -p "$GATE/run"
cat >"$GATE/cola" <<'FIN'
#!/usr/bin/env bash
echo DEVKIT-90
FIN
chmod +x "$GATE/cola"
cat >"$GATE/devkit-run" <<FIN
#!/usr/bin/env bash
[ "\$1" = --otros-agentes ] && exit 0
printf '%s\n' "\$*" >>"$GATE/lanzamientos"
FIN
chmod +x "$GATE/devkit-run"
printf pausa >"$GATE/run/modo"
rc_gate=0
env DEVKIT_COLA_BIN="$GATE/cola" DEVKIT_RUN_BIN="$GATE/devkit-run" \
    DEVKIT_RUN_DIR="$GATE/run" DEVKIT_WS="$GATE" \
  bash "$WATCH" --intentar-lanzar-cola 1 >/dev/null 2>&1 || rc_gate=$?
check_igual "pausa: intentar_lanzar_cola no llama a cola.sh" "" "$(cat "$GATE/lanzamientos" 2>/dev/null)"
check_igual "pausa: intentar_lanzar_cola sale con su propio código (75)" 75 "$rc_gate"

printf alto >"$GATE/run/modo"
rc_gate=0
env DEVKIT_COLA_BIN="$GATE/cola" DEVKIT_RUN_BIN="$GATE/devkit-run" \
    DEVKIT_RUN_DIR="$GATE/run" DEVKIT_WS="$GATE" \
  bash "$WATCH" --intentar-lanzar-cola 1 >/dev/null 2>&1 || rc_gate=$?
check_igual "alto: intentar_lanzar_cola tampoco llama a cola.sh" "" "$(cat "$GATE/lanzamientos" 2>/dev/null)"
check_igual "alto: intentar_lanzar_cola sale con su propio código (76)" 76 "$rc_gate"

printf trabajo >"$GATE/run/modo"
env DEVKIT_COLA_BIN="$GATE/cola" DEVKIT_RUN_BIN="$GATE/devkit-run" \
    DEVKIT_RUN_DIR="$GATE/run" DEVKIT_WS="$GATE" \
  bash "$WATCH" --intentar-lanzar-cola 2 >/dev/null 2>&1
check_igual "reanudar: la siguiente pasada toma de la cola" "task-start DEVKIT-90" \
  "$(cat "$GATE/lanzamientos" 2>/dev/null)"

# --- Pausa de punta a punta: la revisión corre, la cola no, un solo aviso --
# `--pasada-n 3` corre tres pasadas seguidas en el mismo proceso (como el
# bucle real): con un PR CAMBIOS pendiente, cada pasada sigue atendiendo el
# ciclo de pr-review/task-fix de la card en curso -"la revisión corre"-, pero
# ninguna llama a cola.sh, y el aviso "modo pausa: no se toma la siguiente"
# sale una sola vez, no en cada pasada.
PAUSA=$(mktemp -d -p "$TMP")
mkdir -p "$PAUSA/run" "$PAUSA/bin" "$PAUSA/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$PAUSA/ws/.devkit/devkit.toml"
git init -q "$PAUSA/ws"
printf pausa >"$PAUSA/run/modo"
cat >"$PAUSA/notion.sh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "epicas-abiertas DEVKIT") echo '[]' ;;
esac
FIN
chmod +x "$PAUSA/notion.sh"
cat >"$PAUSA/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list") printf '81\thttps://github.com/o/r/pull/81\tDEVKIT-81 algo\n' ;;
  "pr view") printf '{"headRefOid":"a1","reviews":[{"author":{"login":"humano"},"state":"COMMENTED","submittedAt":"T01","body":"<!-- devkit-review sha=a1 verdict=CAMBIOS -->"}],"comments":[],"body":""}' ;;
  "api user") echo bot ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$PAUSA/bin/gh"
cat >"$PAUSA/devkit-run" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  --rol) echo "sonnet medium - 1" ;;
  --sync) printf '{"result":"listo","total_cost_usd":0.01,"num_turns":2}\n' ;;
  --resumen) echo resumen ;;
  --guardar-transcripcion) exit 0 ;;
  --pregunta-abierta) exit 1 ;;
  --presupuesto-corte) exit 0 ;;
  --otros-agentes) exit 0 ;;
  *) exit 0 ;;
esac
FIN
chmod +x "$PAUSA/devkit-run"
cat >"$PAUSA/cola" <<'FIN'
#!/usr/bin/env bash
echo llamada >>"$PAUSA_COLA_LLAMADAS"
echo DEVKIT-99
FIN
chmod +x "$PAUSA/cola"

PAUSA_COLA_LLAMADAS="$PAUSA/cola-llamadas" DEVKIT_NOTION_BIN="$PAUSA/notion.sh" \
DEVKIT_RUN_BIN="$PAUSA/devkit-run" DEVKIT_COLA_BIN="$PAUSA/cola" DEVKIT_WATCH_BOT=bot \
GH_TOKEN=x PATH="$PAUSA/bin:$PATH" DEVKIT_RUN_DIR="$PAUSA/run" DEVKIT_WS="$PAUSA/ws" \
  bash "$WATCH" --pasada-n 3 >"$PAUSA/watch.log" 2>&1
OUT="$PAUSA/watch.log"
check_log "pausa: la revisión/corrección de la card en curso sigue corriendo" \
  'CAMBIOS en a1: lanzando task-fix'
check_igual "pausa: nunca llama a cola.sh, ni en tres pasadas" "" \
  "$(cat "$PAUSA/cola-llamadas" 2>/dev/null)"
check_igual "pausa: el aviso de modo sale una sola vez, no en cada pasada" 1 \
  "$(grep -c 'modo pausa: no se toma la siguiente' "$OUT")"

# --- Alto: mata la skill en curso, libera el candado y bloquea la card -----
# (criterio de aceptación 2). El doble de `claude` (`$DOBLE`, definido más
# arriba para las pruebas de cuota) duerme `DEVKIT_TEST_SLEEP` segundos antes
# de responder: tiempo de sobra para que la prueba mueva MODO_FILE a alto y
# dispare una pasada del vigilante mientras la skill sigue "en curso".
ALTO_DIR=$(mktemp -d -p "$TMP")
mkdir -p "$ALTO_DIR/run"
BLOQUEO_ALTO="$ALTO_DIR/task-block"
cat >"$BLOQUEO_ALTO" <<'FIN'
#!/usr/bin/env bash
printf '%s|' "$@" >>"$DEVKIT_TEST_BLOQUEO"
FIN
chmod +x "$BLOQUEO_ALTO"
BLOQUEO_ALTO_LOG="$ALTO_DIR/bloqueo.args"

DEVKIT_TEST_COUNT="$ALTO_DIR/llamadas" DEVKIT_TEST_SLEEP=300 DEVKIT_TEST_FAILS=0 \
DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$ALTO_DIR/run" DEVKIT_WS="$ALTO_DIR" \
DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
DEVKIT_TASK_BLOCK_BIN="$BLOQUEO_ALTO" DEVKIT_TEST_BLOQUEO="$BLOQUEO_ALTO_LOG" \
  bash "$WATCH" --run-skill "pr-review-81-abc1234" "/pr-review 81" "revisar:81:abc1234" "DEVKIT-81" \
  >"$ALTO_DIR/salida.log" 2>&1 &
alto_run_pid=$!

# Espera a que run_skill deje EN_CURSO escrito: el candado ya tomado y el
# `claude -p` doble durmiendo.
esperar test -s "$ALTO_DIR/run/en-curso"
en_curso_linea=$(cat "$ALTO_DIR/run/en-curso" 2>/dev/null)
en_curso_pid=$(printf '%s' "$en_curso_linea" | cut -f3)
check_igual "alto: EN_CURSO trae el nombre y la Clave de la skill en curso" "pr-review-81-abc1234	DEVKIT-81" \
  "$(printf '%s' "$en_curso_linea" | cut -f1,2)"
check_igual "alto: skill.lock ocupado mientras la skill corre" ocupado \
  "$( (exec 8>"$ALTO_DIR/run/skill.lock"; flock -n 8 && echo libre || echo ocupado) )"

printf alto >"$ALTO_DIR/run/modo"
DEVKIT_TASK_BLOCK_BIN="$BLOQUEO_ALTO" DEVKIT_TEST_BLOQUEO="$BLOQUEO_ALTO_LOG" \
  DEVKIT_RUN_DIR="$ALTO_DIR/run" DEVKIT_WS="$ALTO_DIR" \
  bash "$WATCH" --vigilar-alto-once >"$ALTO_DIR/vigilante.log" 2>&1

check_igual "alto: el claude -p en curso muere" no \
  "$(kill -0 "${en_curso_pid:-0}" 2>/dev/null && echo si || echo no)"
OUT="$ALTO_DIR/vigilante.log"
check_log "alto: registra modo alto: detenido <skill> <Clave>" \
  'modo alto: detenido pr-review-81-abc1234 DEVKIT-81'
check_igual "alto: task-block.sh recibe la Clave y \"alto del humano\"" "DEVKIT-81|alto del humano|" \
  "$(cat "$BLOQUEO_ALTO_LOG" 2>/dev/null)"

wait "$alto_run_pid" 2>/dev/null
check_igual "alto: skill.lock libre tras matar la skill" libre \
  "$( (exec 8>"$ALTO_DIR/run/skill.lock"; flock -n 8 && echo libre || echo ocupado) )"
check_igual "alto: EN_CURSO se borra" 0 \
  "$([ -e "$ALTO_DIR/run/en-curso" ] && echo 1 || echo 0)"

# Sin skill en curso, una pasada del vigilante no hace nada (ni ALARMA ni
# task-block.sh): EN_CURSO no existe.
VIGILANTE_VACIO=$(mktemp -d -p "$TMP")
mkdir -p "$VIGILANTE_VACIO/run"
printf alto >"$VIGILANTE_VACIO/run/modo"
: >"$VIGILANTE_VACIO/bloqueo"
DEVKIT_TASK_BLOCK_BIN="$BLOQUEO_ALTO" DEVKIT_TEST_BLOQUEO="$VIGILANTE_VACIO/bloqueo" \
  DEVKIT_RUN_DIR="$VIGILANTE_VACIO/run" DEVKIT_WS="$VIGILANTE_VACIO" \
  bash "$WATCH" --vigilar-alto-once
check_igual "alto: sin skill en curso, el vigilante no hace nada" "" \
  "$(cat "$VIGILANTE_VACIO/bloqueo" 2>/dev/null)"

# --- Alto también mata un --worker vivo, no solo lo que ve por --sync ------
# (H2 de la revisión sobre el PR #103): task-start, task-close, epic-plan o
# un lanzamiento manual corren con `devkit-run.sh --worker`, nacido con
# `setsid` en su propia sesión, fuera del camino de `run_skill`/EN_CURSO. Con
# el mismo EN_CURSO que ahora escribe `--worker` (devkit-run.sh), el
# vigilante ya probado arriba lo alcanza igual, sin lógica nueva de su lado.
WORKER_ALTO=$(mktemp -d -p "$TMP")
mkdir -p "$WORKER_ALTO/run"
BLOQUEO_WORKER="$WORKER_ALTO/task-block"
cat >"$BLOQUEO_WORKER" <<'FIN'
#!/usr/bin/env bash
printf '%s|' "$@" >>"$DEVKIT_TEST_BLOQUEO"
FIN
chmod +x "$BLOQUEO_WORKER"
BLOQUEO_WORKER_LOG="$WORKER_ALTO/bloqueo.args"

DEVKIT_TEST_COUNT="$WORKER_ALTO/llamadas" DEVKIT_TEST_SLEEP=300 DEVKIT_TEST_FAILS=0 \
DEVKIT_CLAUDE_BIN="$DOBLE" DEVKIT_RUN_DIR="$WORKER_ALTO/run" DEVKIT_WS="$WORKER_ALTO" \
DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" DEVKIT_FRONTERA_CACHE_DIR="$FRONTERA_CACHE" \
  bash "$HERE/devkit-run.sh" --worker '/task-fix DEVKIT-140' "$WORKER_ALTO/run/task-fix-1.log" \
  modelo-x esfuerzo-x 10 >"$WORKER_ALTO/salida.log" 2>&1 &
worker_run_pid=$!

esperar test -s "$WORKER_ALTO/run/en-curso"
en_curso_worker=$(cat "$WORKER_ALTO/run/en-curso" 2>/dev/null)
en_curso_worker_pid=$(printf '%s' "$en_curso_worker" | cut -f3)
check_igual "worker: EN_CURSO trae el nombre y la Clave del --worker en curso" "task-fix-1	DEVKIT-140" \
  "$(printf '%s' "$en_curso_worker" | cut -f1,2)"

printf alto >"$WORKER_ALTO/run/modo"
DEVKIT_TASK_BLOCK_BIN="$BLOQUEO_WORKER" DEVKIT_TEST_BLOQUEO="$BLOQUEO_WORKER_LOG" \
  DEVKIT_RUN_DIR="$WORKER_ALTO/run" DEVKIT_WS="$WORKER_ALTO" \
  bash "$WATCH" --vigilar-alto-once >"$WORKER_ALTO/vigilante.log" 2>&1

check_igual "worker: el claude -p del --worker muere en alto" no \
  "$(kill -0 "${en_curso_worker_pid:-0}" 2>/dev/null && echo si || echo no)"
check_igual "worker: task-block.sh recibe la Clave y \"alto del humano\"" "DEVKIT-140|alto del humano|" \
  "$(cat "$BLOQUEO_WORKER_LOG" 2>/dev/null)"

wait "$worker_run_pid" 2>/dev/null
check_igual "worker: EN_CURSO se borra tras matar el --worker" 0 \
  "$([ -e "$WORKER_ALTO/run/en-curso" ] && echo 1 || echo 0)"

# --- Alto corta antes de lanzar, no solo mata lo que ya corría (H3 de la
# revisión sobre el PR #103) -------------------------------------------
# Antes, un alto llegado a mitad de una pasada no impedía que `run_skill`
# lanzara una skill nueva, ni que `procesar_pr` siguiera su cadena sobre el
# mismo PR o el `while read` de `pasada` pasara al PR siguiente.
RUN_SKILL_ALTO=$(mktemp -d -p "$TMP")
mkdir -p "$RUN_SKILL_ALTO/run"
printf alto >"$RUN_SKILL_ALTO/run/modo"
cat >"$RUN_SKILL_ALTO/devkit-run" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$DEVKIT_TEST_LLAMADAS"
FIN
chmod +x "$RUN_SKILL_ALTO/devkit-run"
DEVKIT_TEST_LLAMADAS="$RUN_SKILL_ALTO/llamadas" DEVKIT_RUN_BIN="$RUN_SKILL_ALTO/devkit-run" \
  DEVKIT_RUN_DIR="$RUN_SKILL_ALTO/run" DEVKIT_WS="$RUN_SKILL_ALTO" \
  bash "$WATCH" --run-skill "prueba-alto" "/noop" - >"$RUN_SKILL_ALTO/watch.log" 2>&1
OUT="$RUN_SKILL_ALTO/watch.log"
check_log "alto: run_skill no lanza nada, lo registra" 'prueba-alto no se lanza: modo alto'
check_igual "alto: run_skill no llega a resolver rol ni a lanzar devkit-run" "" \
  "$(cat "$RUN_SKILL_ALTO/llamadas" 2>/dev/null)"

# `procesar_pr` corta en la primera vuelta de su cadena, antes de consultar
# `gh` siquiera: con un `gh` que falla si lo llaman, cualquier consulta
# quedaría como evidencia en watch.log.
PROC_ALTO=$(mktemp -d -p "$TMP")
mkdir -p "$PROC_ALTO/run" "$PROC_ALTO/bin"
printf alto >"$PROC_ALTO/run/modo"
cat >"$PROC_ALTO/bin/gh" <<'FIN'
#!/usr/bin/env bash
echo "gh no debería llamarse en alto" >&2
exit 1
FIN
chmod +x "$PROC_ALTO/bin/gh"
PATH="$PROC_ALTO/bin:$PATH" DEVKIT_WATCH_BOT=bot \
  DEVKIT_RUN_DIR="$PROC_ALTO/run" DEVKIT_WS="$PROC_ALTO" \
  bash "$WATCH" --procesar-pr 81 https://github.com/o/r/pull/81 "DEVKIT-81 algo" DEVKIT \
  >"$PROC_ALTO/watch.log" 2>&1
check_igual "alto: procesar_pr corta antes de consultar gh" 0 \
  "$(wc -l <"$PROC_ALTO/watch.log" | tr -d ' ')"

# Contrato de `dk --declarar` (DEVKIT-268, declarar.sh): su PR se titula
# `<CÓDIGO>-0 declarar <clave>: <valores>`, y `key_of` descarta la Clave
# `<CÓDIGO>-0`, así que `procesar_pr` no lo revisa ni lo corrige ni gasta una
# consulta a gh, y watch.log no registra ninguna línea de ese PR. Sin este
# caso, cambiar `key_of` para aceptar el -0 pondría al bucle a revisar (y a
# cerrar una card inexistente por) cada PR de `dk --declarar`. El control
# con una card de verdad, en el mismo entorno, prueba que el doble de gh sí
# registra sus llamadas.
PROC_CERO=$(mktemp -d -p "$TMP")
mkdir -p "$PROC_CERO/run" "$PROC_CERO/bin"
cat >"$PROC_CERO/bin/gh" <<'FIN'
#!/usr/bin/env bash
echo "$*" >>"$DEVKIT_TEST_GH_LLAMADAS"
exit 1
FIN
chmod +x "$PROC_CERO/bin/gh"
for titulo_cero in "DEVKIT-0 declarar domains: pypi.org" \
                   "DEVKIT-0 declarar domains: pypi.org files.pythonhosted.org" \
                   "DEVKIT-0 declarar apt: jq"; do
  PATH="$PROC_CERO/bin:$PATH" DEVKIT_WATCH_BOT=bot DEVKIT_TEST_GH_LLAMADAS="$PROC_CERO/llamadas" \
    DEVKIT_RUN_DIR="$PROC_CERO/run" DEVKIT_WS="$PROC_CERO" \
    bash "$WATCH" --procesar-pr 90 https://github.com/o/r/pull/90 "$titulo_cero" DEVKIT \
    >"$PROC_CERO/watch.log" 2>&1
  check_igual "-0: procesar_pr descarta \"${titulo_cero%%:*}\": watch.log vacío" 0 \
    "$(wc -l <"$PROC_CERO/watch.log" | tr -d ' ')"
  check_igual "-0: procesar_pr descarta \"${titulo_cero%%:*}\": ninguna llamada a gh" 0 \
    "$([ -s "$PROC_CERO/llamadas" ] && echo 1 || echo 0)"
done
PATH="$PROC_CERO/bin:$PATH" DEVKIT_WATCH_BOT=bot DEVKIT_TEST_GH_LLAMADAS="$PROC_CERO/llamadas" \
  DEVKIT_RUN_DIR="$PROC_CERO/run" DEVKIT_WS="$PROC_CERO" \
  bash "$WATCH" --procesar-pr 91 https://github.com/o/r/pull/91 "DEVKIT-91 algo" DEVKIT \
  >"$PROC_CERO/watch.log" 2>&1
check_igual "-0: control, una card con Clave real sí consulta gh" 1 \
  "$([ -s "$PROC_CERO/llamadas" ] && echo 1 || echo 0)"

# --- run_skill desmarca la clave que ya tenía puesta quien llama al cortar en
# alto (H6 de la revisión sobre el PR #103) ----------------------------------
# Antes, `caso_fix`/`caso_revisar`/`caso_fix_humano` (y el relanzamiento de
# `quota_pause`/`transient_retry`) marcaban la clave en `launched` antes de
# llamar a `run_skill`; si este cortaba en alto sin lanzar nada, la marca
# quedaba puesta y la próxima pasada en trabajo la veía "ya lanzada;
# esperando" para siempre, sin relanzar ni bloquear la card.
UNMARK_ALTO=$(mktemp -d -p "$TMP")
mkdir -p "$UNMARK_ALTO/run"
printf alto >"$UNMARK_ALTO/run/modo"
echo "fix:9:abc1234" > "$UNMARK_ALTO/run/launched"
DEVKIT_RUN_DIR="$UNMARK_ALTO/run" DEVKIT_WS="$UNMARK_ALTO" \
  bash "$WATCH" --run-skill "prueba-alto-unmark" "/noop" "fix:9:abc1234" >/dev/null 2>&1
check_igual "H6: run_skill desmarca la clave de launched al no lanzar en alto" "" \
  "$(grep -xF 'fix:9:abc1234' "$UNMARK_ALTO/run/launched" 2>/dev/null)"

# `atender_fix` no debe seguir con `decision_fresca` (consulta el PR) ni con
# el reintento de "fix vacío" cuando `run_skill` cortó por modo alto: sobre un
# log vacío, `fix_vacio` podría malinterpretar la ausencia de resultado como
# una respuesta vacía y relanzar task-fix con otro modelo, como si el primero
# hubiera corrido de verdad.
FIX_ALTO=$(mktemp -d -p "$TMP")
mkdir -p "$FIX_ALTO/run" "$FIX_ALTO/bin"
printf alto >"$FIX_ALTO/run/modo"
echo "fix:9:abc1234" > "$FIX_ALTO/run/launched"
cat >"$FIX_ALTO/bin/gh" <<'FIN'
#!/usr/bin/env bash
if [ "$1" = pr ] && [ "$2" = view ]; then
  echo "gh pr view no debería llamarse (H6)" >&2
  exit 1
fi
exit 0
FIN
chmod +x "$FIX_ALTO/bin/gh"
PATH="$FIX_ALTO/bin:$PATH" DEVKIT_WATCH_BOT=bot \
  DEVKIT_RUN_DIR="$FIX_ALTO/run" DEVKIT_WS="$FIX_ALTO" \
  bash "$WATCH" --fix 9 DEVKIT-9 https://github.com/o/r/pull/9 abc1234 abc1234 \
  >"$FIX_ALTO/watch.log" 2>&1
check_igual "H6: atender_fix corta en alto sin consultar el PR ni reintentar" 1 \
  "$(wc -l <"$FIX_ALTO/watch.log" | tr -d ' ')"
check_igual "H6: atender_fix también desmarca la clave que ya había puesto caso_fix" "" \
  "$(grep -xF 'fix:9:abc1234' "$FIX_ALTO/run/launched" 2>/dev/null)"

# --- Card esperando aprobación: aviso y alarma (DEVKIT-470) -----------------
# `pr.json` es el PR simulado; `pr comment` le agrega el comentario, así cada
# proceso nuevo ve lo que el anterior publicó, como en GitHub.
ESPERA=$(mktemp -d -p "$TMP")
mkdir -p "$ESPERA/run" "$ESPERA/bin" "$ESPERA/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$ESPERA/ws/.devkit/devkit.toml"
git init -q "$ESPERA/ws"
ESPERA_URL=https://github.com/o/r/pull/90
cat >"$ESPERA/notion.sh" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  activas) cat "$ESPERA_DIR/activas.json" ;;
  epicas-abiertas) echo '[]' ;;
esac
FIN
cat >"$ESPERA/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") cat "$ESPERA_DIR/pr.json" ;;
  "pr comment")
    [ -z "${ESPERA_GH_FALLA:-}" ] || exit 1
    printf '%s\n' "$5" >>"$ESPERA_DIR/comentarios"
    jq -c --arg b "$5" --arg t "$(date -u +%FT%TZ)" \
      '.comments += [{author: {login: "bot"}, createdAt: $t, body: $b}]' \
      "$ESPERA_DIR/pr.json" >"$ESPERA_DIR/pr.tmp" && mv "$ESPERA_DIR/pr.tmp" "$ESPERA_DIR/pr.json" ;;
  "pr list") ;;
  "api user") echo bot ;;
  "api repos/{owner}/{repo}")
    case "$4" in .owner.type) echo User ;; .owner.login) echo humano ;; esac ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$ESPERA/notion.sh" "$ESPERA/bin/gh"

espera_activas() {  # espera_activas <Estado de DEVKIT-90>
  jq -nc --arg e "$1" --arg u "$ESPERA_URL" \
    '[{clave: "DEVKIT-90", estado: $e, nivel: "Tarea", tipo: "bug", pr: $u}]' >"$ESPERA/activas.json"
}
# espera_pr <fecha del informe OK> [filtro jq sobre el PR]
espera_pr() {
  jq -nc --arg t "$1" '{state: "OPEN", isDraft: false, mergeable: "MERGEABLE",
    reviewDecision: "REVIEW_REQUIRED", comments: [],
    reviews: [{author: {login: "bot"}, state: "COMMENTED", submittedAt: $t,
               body: "<!-- devkit-review sha=a1 verdict=OK -->"}]}' |
    jq -c "${2:-.}" >"$ESPERA/pr.json"
}
espera_limpiar() { rm -f "$ESPERA/comentarios" "$ESPERA/run/launched" "$ESPERA/run/modo" "$ESPERA/watch.log"; }
# espera_pasada [--hook...]: acumula la salida en watch.log.
espera_pasada() {
  env ESPERA_DIR="$ESPERA" PATH="$ESPERA/bin:$PATH" GH_TOKEN=x DEVKIT_RUN_DIR="$ESPERA/run" \
    DEVKIT_WS="$ESPERA/ws" DEVKIT_NOTION_BIN="$ESPERA/notion.sh" DEVKIT_COLA_BIN=true \
    bash "$WATCH" "${@:---espera-aprobacion}" >>"$ESPERA/watch.log" 2>&1
}
avisos() { cat "$ESPERA/comentarios" 2>/dev/null | grep -c 'devkit-espera'; }
alarmas() { grep -cE 'ALARMA: DEVKIT-90 lleva [0-9]+ min esperando aprobación$' "$ESPERA/watch.log" 2>/dev/null || true; }
hace_horas() { date -u -d "$1 hours ago" +%FT%TZ; }

espera_limpiar; espera_activas "Lista para merge"; espera_pr "$(hace_horas 2)"
espera_pasada
check_igual "espera: la card sin aprobar avisa en el PR" 1 "$(avisos)"
check_igual "espera: el aviso menciona al revisor y nombra la card" \
  "@humano El devkit espera tu aprobación de **DEVKIT-90**." \
  "$(head -1 "$ESPERA/comentarios")"
check_igual "espera: el aviso trae el enlace del PR" 1 \
  "$(grep -cF "Aprueba el PR: $ESPERA_URL" "$ESPERA/comentarios")"
check_igual "espera: pasado el umbral, queda la alarma" 1 "$(alarmas)"
check_igual "espera: la alarma cuenta los minutos desde el informe" 1 \
  "$(grep -cE 'DEVKIT-90 lleva 12[0-9] min' "$ESPERA/watch.log")"
espera_pasada
check_igual "espera: la pasada siguiente no repite el aviso" 1 "$(avisos)"
check_igual "espera: la pasada siguiente no repite la alarma" 1 "$(alarmas)"
# Un `devkit recreate` borra `launched`: el aviso no se repite, está en el PR.
rm -f "$ESPERA/run/launched"; espera_pasada
check_igual "espera: tras un recreate no repite el aviso" 1 "$(avisos)"

# La aprobación llega: sin `launched` que la tape, ni aviso ni alarma.
rm -f "$ESPERA/run/launched" "$ESPERA/watch.log"
jq -c '.reviewDecision = "APPROVED" | .comments = []' "$ESPERA/pr.json" >"$ESPERA/pr.tmp" &&
  mv "$ESPERA/pr.tmp" "$ESPERA/pr.json"
espera_pasada
check_igual "espera: aprobado, no avisa" 1 "$(avisos)"
check_igual "espera: aprobado, deja de regir la alarma" 0 "$(alarmas)"

espera_limpiar
espera_pr "$(hace_horas 2)" '.reviewDecision = "" | .reviews += [{author: {login: "humano"}, state: "APPROVED", body: ""}]'
espera_pasada
check_igual "espera: sin regla de reviews, un approve humano también cuenta" "0 0" "$(avisos) $(alarmas)"

espera_limpiar; espera_pr "$(hace_horas 2)" '.state = "MERGED"'; espera_pasada
check_igual "espera: PR mergeado, ni aviso ni alarma" "0 0" "$(avisos) $(alarmas)"
espera_limpiar; espera_pr "$(hace_horas 2)" '.mergeable = "CONFLICTING"'; espera_pasada
check_igual "espera: PR en conflicto, aprobarlo no destraba: nada" "0 0" "$(avisos) $(alarmas)"
espera_limpiar; espera_pr "$(hace_horas 2)" '.isDraft = true'; espera_pasada
check_igual "espera: PR draft, nada" "0 0" "$(avisos) $(alarmas)"

espera_limpiar; espera_activas "Revisión automática"; espera_pr "$(hace_horas 2)"; espera_pasada
check_igual "espera: sin cards en Lista para merge, nada" "0 0" "$(avisos) $(alarmas)"

espera_limpiar; espera_activas "Lista para merge"; printf pausa >"$ESPERA/run/modo"; espera_pasada
check_igual "espera: en pausa no se pide ninguna aprobación" "0 0" "$(avisos) $(alarmas)"

espera_limpiar; espera_pr "$(hace_horas 0)"; espera_pasada
check_igual "espera: recién aprobado por el revisor, avisa sin alarma" "1 0" "$(avisos) $(alarmas)"
DEVKIT_WATCH_APPROVAL_AGE=0 espera_pasada
check_igual "espera: el umbral es configurable" 1 "$(alarmas)"

# Un informe posterior al aviso es otro episodio (la card volvió atrás y el
# revisor la aprobó de nuevo).
jq -c '.reviews[0].submittedAt = "2999-01-01T00:00:00Z"' "$ESPERA/pr.json" >"$ESPERA/pr.tmp" &&
  mv "$ESPERA/pr.tmp" "$ESPERA/pr.json"
espera_pasada
check_igual "espera: un informe nuevo abre otro episodio y vuelve a avisar" 2 "$(avisos)"

espera_limpiar; espera_pr "$(hace_horas 0)"
printf 'project = "DEVKIT"\nreviewer = "otra-persona"\n' >"$ESPERA/ws/.devkit/devkit.toml"
espera_pasada
check_igual "espera: reviewer de devkit.toml manda sobre el dueño del repo" 1 \
  "$(grep -c '^@otra-persona ' "$ESPERA/comentarios")"
printf 'project = "DEVKIT"\n' >"$ESPERA/ws/.devkit/devkit.toml"

espera_limpiar; espera_pr "$(hace_horas 0)"
ESPERA_GH_FALLA=1 espera_pasada; ESPERA_GH_FALLA=1 espera_pasada
check_igual "espera: si no puede comentar, una sola alarma" 1 \
  "$(grep -c 'ALARMA: no pude comentar' "$ESPERA/watch.log")"
espera_pasada
check_igual "espera: y reintenta en la pasada siguiente" 1 "$(avisos)"

espera_limpiar; espera_pr "$(hace_horas 2)"; espera_pasada --pasada-n 2
check_igual "espera: el bucle real avisa y alarma una vez en dos pasadas" "1 1" "$(avisos) $(alarmas)"

# --- Épica Hecha sin entrada de Documentación (DEVKIT-612, DEVKIT-613) -------
# Pasada completa: los agentes vivos salen de devkit-run.sh real con un `ps`
# doble (`$EPI/procesos`), como los ve el bucle; el doble `$EPI/devkit-run` solo
# intercepta el lanzamiento, que anota en `$EPI/lanzados` y sale con `$EPI/rc`.
EPI=$(mktemp -d -p "$TMP")
mkdir -p "$EPI/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$EPI/ws/.devkit/devkit.toml"
cat >"$EPI/notion.sh" <<'FIN_DOBLE'
#!/usr/bin/env bash
[ ! -e "$EPI_DIR/notion-falla" ] || exit 1
case "$1" in
  epicas-hechas) cat "$EPI_DIR/hechas.json" ;;
  *) echo '[]' ;;
esac
FIN_DOBLE
cat >"$EPI/devkit-run" <<'FIN_DOBLE'
#!/usr/bin/env bash
case "$1" in
  task-document)
    printf '%s %s\n' "$2" "${DEVKIT_ORIGEN:-}" >>"$EPI_DIR/lanzados"
    exit "$(cat "$EPI_DIR/rc" 2>/dev/null || echo 0)" ;;
  --sonda-sesion) exit 0 ;;
  *) exec bash "$EPI_RUN_REAL" "$@" ;;
esac
FIN_DOBLE
printf '#!/usr/bin/env bash\ncat "$EPI_DIR/procesos" 2>/dev/null\nexit 0\n' >"$EPI/ps"
chmod +x "$EPI/notion.sh" "$EPI/devkit-run" "$EPI/ps"

epi_card() {  # epi_card <Clave> <hace cuánto, formato de date -d> [entradas, JSON]
  jq -nc --arg c "$1" --arg e "$(date -u -d "$2" +%Y-%m-%dT%H:%M:00.000Z)" --argjson d "${3:-[]}" \
    '{clave: $c, editado: $e, documentacion: $d}'
}
epi_hechas() { printf '[%s]\n' "$(join "$@")" >"$EPI/hechas.json"; }
epi_reiniciar() { rm -rf "$EPI/run" "$EPI/watch.log"; }  # lo que borra un reinicio
epi_limpiar() {
  epi_reiniciar
  rm -f "$EPI/procesos" "$EPI/notion-falla" "$EPI/lanzados" "$EPI/rc" "$EPI/ws/.devkit/consolidar.local"
}
epi_pasada() {  # epi_pasada [--hook...]; acumula en watch.log y deja el rc en EPI_RC
  mkdir -p "$EPI/run"
  env -u GH_TOKEN EPI_DIR="$EPI" EPI_RUN_REAL="$HERE/devkit-run.sh" DEVKIT_RUN_DIR="$EPI/run" \
    DEVKIT_WATCH_LOG="$EPI/watch.log" DEVKIT_WS="$EPI/ws" DEVKIT_NOTION_BIN="$EPI/notion.sh" \
    DEVKIT_COLA_BIN=true DEVKIT_RUN_BIN="$EPI/devkit-run" DEVKIT_PS_BIN="$EPI/ps" \
    DEVKIT_COSTOS_LOG="$EPI/costos.log" \
    bash "$WATCH" "${@:---pasada}" >>"$EPI/watch.log" 2>&1
  EPI_RC=$?
}
epi_alarmas() { grep -c 'ALARMA: .* sin entrada de Documentación' "$EPI/watch.log" 2>/dev/null || true; }
epi_lanzados() { cut -d' ' -f1 "$EPI/lanzados" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
epi_cuenta() { tr '\t\n' '  ' <"$EPI/ws/.devkit/consolidar.local" 2>/dev/null | sed 's/ $//'; }
epi_agente() { printf '4242 bash devkit-run.sh --worker /%s %s /run/devkit/x.log opus high 40\n' "$1" "$2" >"$EPI/procesos"; }

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 '12 hours ago')"; epi_pasada
check_igual "épica sin doc: tras un reinicio, con RUN_DIR vacío, alarma" 1 "$(epi_alarmas)"
check_igual "épica sin doc: la alarma trae la Clave" 1 \
  "$(grep -c 'ALARMA: DEVKIT-595 es una Épica Hecha sin entrada de Documentación y nadie la está escribiendo; el bucle relanza task-document$' "$EPI/watch.log")"
check_igual "relanzar: lanza task-document con origen bucle" "DEVKIT-595 bucle" "$(cat "$EPI/lanzados")"
check_igual "relanzar: y lo registra en watch.log" 1 \
  "$(grep -c 'doc-epica DEVKIT-595: relanzado task-document (intento 1 de 2)$' "$EPI/watch.log")"
check_igual "relanzar: anota la cuenta fuera de RUN_DIR" "DEVKIT-595 1" "$(epi_cuenta)"

epi_agente task-document DEVKIT-595; epi_pasada --pasada-n 2
check_igual "relanzar: con el agente vivo no lanza otro ni alarma más" "DEVKIT-595 1" \
  "$(epi_lanzados) $(epi_alarmas)"
rm "$EPI/procesos"; epi_pasada --pasada-n 3
check_igual "tope: dos relanzamientos y ninguno más" "DEVKIT-595 DEVKIT-595" "$(epi_lanzados)"
check_igual "tope: la alarma lo dice una vez, con el comando" 1 \
  "$(grep -c 'ALARMA: DEVKIT-595 es una Épica Hecha sin entrada de Documentación y se agotó el tope de 2 relanzamientos de task-document; corre devkit-run task-document DEVKIT-595$' "$EPI/watch.log")"
epi_reiniciar; epi_pasada --pasada-n 2
check_igual "tope: sobrevive a un reinicio, sin lanzar y con su alarma" "DEVKIT-595 DEVKIT-595|1" \
  "$(epi_lanzados)|$(grep -c 'se agotó el tope' "$EPI/watch.log")"

: >"$EPI/notion-falla"; epi_pasada
check_igual "tope: sin Notion conserva la cuenta" "DEVKIT-595 2" "$(epi_cuenta)"
rm "$EPI/notion-falla"; epi_hechas "$(epi_card DEVKIT-595 'now' '["doc-1"]')"; epi_pasada
check_igual "tope: cuando la entrada aparece, olvida la cuenta" "" "$(epi_cuenta)"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 '12 hours ago')"
DEVKIT_WATCH_CONSOLIDAR_INTENTOS=1 epi_pasada --pasada-n 3
check_igual "tope: es configurable" "DEVKIT-595" "$(epi_lanzados)"
epi_limpiar; DEVKIT_WATCH_CONSOLIDAR_INTENTOS=dos epi_pasada --pasada-n 3
check_igual "tope: un valor no numérico rige como 2, y lo avisa una vez" "DEVKIT-595 DEVKIT-595|1" \
  "$(epi_lanzados)|$(grep -c "CONSOLIDAR_INTENTOS='dos' no es un número" "$EPI/watch.log")"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 '12 hours ago')" "$(epi_card DEVKIT-86 '30 days ago')"
epi_pasada
check_igual "relanzar: uno por pasada, con alarma de las dos" "DEVKIT-595 2" "$(epi_lanzados) $(epi_alarmas)"
epi_agente task-document DEVKIT-595; epi_pasada
check_igual "relanzar: con un task-document vivo no lanza el de otra" "DEVKIT-595" "$(epi_lanzados)"
rm "$EPI/procesos"; epi_pasada --pasada-n 3
check_igual "relanzar: la que agotó el tope no frena a la siguiente" \
  "DEVKIT-595 DEVKIT-595 DEVKIT-86 DEVKIT-86" "$(epi_lanzados)"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 '12 hours ago')"; epi_agente task-document DEVKIT-580
epi_pasada
check_igual "épica sin doc: el task-document de otra Épica no la tapa" "1|" "$(epi_alarmas)|$(epi_lanzados)"

epi_limpiar; mkdir -p "$EPI/run"; echo pausa >"$EPI/run/modo"; epi_pasada
check_igual "relanzar: en pausa sí lanza" "DEVKIT-595" "$(epi_lanzados)"
epi_limpiar; mkdir -p "$EPI/run"; echo alto >"$EPI/run/modo"; epi_pasada
check_igual "relanzar: en alto alarma y no lanza ni cuenta" "1||" "$(epi_alarmas)|$(epi_lanzados)|$(epi_cuenta)"
echo trabajo >"$EPI/run/modo"; epi_pasada
check_igual "relanzar: al salir de alto lanza" "DEVKIT-595" "$(epi_lanzados)"
epi_limpiar; mkdir -p "$EPI/run"; : >"$EPI/run/sesion-caducada"; epi_pasada
check_igual "relanzar: con la sesión caducada alarma y no lanza" "1|" "$(epi_alarmas)|$(epi_lanzados)"

epi_limpiar; echo 71 >"$EPI/rc"; epi_pasada --pasada-n 3
check_igual "relanzar: lo que devkit-run corta antes de correr no gasta intento" "" "$(epi_cuenta)"
check_igual "relanzar: y lo reintenta, con una sola alarma del fallo" "3 1" \
  "$(wc -l <"$EPI/lanzados") $(grep -c 'ALARMA: no pude relanzar task-document de DEVKIT-595 (rc=71)' "$EPI/watch.log")"
epi_limpiar; echo 70 >"$EPI/rc"; epi_pasada --pasada-n 3
check_igual "relanzar: otro fallo sí gasta intento y respeta el tope" "DEVKIT-595 DEVKIT-595|DEVKIT-595 2" \
  "$(epi_lanzados)|$(epi_cuenta)"

epi_limpiar; DEVKIT_WATCH_CONSOLIDAR_FILE="$EPI/notion.sh/consolidar.local" epi_pasada
check_igual "relanzar: si no puede anotar la cuenta, no lanza y lo dice" "|1" \
  "$(epi_lanzados)|$(grep -c 'no se pudo anotar el relanzamiento de DEVKIT-595' "$EPI/watch.log")"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-580 '12 hours ago' '["doc-1"]')"; epi_pasada
check_igual "épica sin doc: con entrada ligada, nada" "0|" "$(epi_alarmas)|$(epi_lanzados)"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 'now')"; epi_pasada
check_igual "épica sin doc: recién cerrada, ni alarma ni lanza" "0|" "$(epi_alarmas)|$(epi_lanzados)"
DEVKIT_WATCH_DOC_EPICA_GRACIA=0 epi_pasada
check_igual "épica sin doc: el margen es configurable" 1 "$(epi_alarmas)"

epi_limpiar; epi_hechas "$(epi_card DEVKIT-595 '12 hours ago')" "$(epi_card DEVKIT-86 '30 days ago')"
: >"$EPI/notion-falla"; epi_pasada --pasada-n 2
check_igual "épica sin doc: sin Notion la pasada termina, sin alarma ni agente" "0 0|" \
  "$EPI_RC $(epi_alarmas)|$(epi_lanzados)"
check_igual "épica sin doc: y lo dice una sola vez" 1 \
  "$(grep -c 'no pude leer las Épicas Hechas' "$EPI/watch.log")"
rm "$EPI/notion-falla"; epi_pasada
check_igual "épica sin doc: cuando Notion vuelve, una alarma por Épica" 2 "$(epi_alarmas)"

# --- Sesión de Claude caducada (DEVKIT-388) ----------------------------------
# De punta a punta con el JSON que dejó task-start-40.log: devkit-run.sh,
# task-begin.sh y watch.sh reales; dobles de `claude` y de Notion.
SES="$TMP/sesion"
mkdir -p "$SES/run/frontera" "$SES/proyectos"
: >"$SES/run/ready"
for m in fable opus sonnet; do printf si >"$SES/run/frontera/$m"; done
git init -q --bare "$SES/origin.git"
git init -q "$SES/ws"
git -C "$SES/ws" config user.email test@example.com
git -C "$SES/ws" config user.name test
git -C "$SES/ws" commit -q --allow-empty -m init --no-gpg-sign
git -C "$SES/ws" branch -q -m main
git -C "$SES/ws" remote add origin "$SES/origin.git"
git -C "$SES/ws" push -q -u origin main
cat >"$SES/claude" <<FIN
#!/usr/bin/env bash
case "\$*" in */usage*) exit 1 ;; esac
cat >/dev/null
echo x >>"$SES/llamadas"
if [ -e "$SES/sobrecarga" ]; then
  printf '{"is_error":true,"terminal_reason":"api_error","result":"API Error: 529 overloaded"}\n'
  exit 1
fi
if [ -e "$SES/caducada" ]; then
  printf '{"type":"result","subtype":"success","is_error":true,"terminal_reason":"api_error","num_turns":1,"duration_ms":96,"total_cost_usd":0,"result":"Failed to authenticate: OAuth session expired and could not be refreshed"}\n'
  exit 1
fi
printf '{"is_error":false,"terminal_reason":"completed","num_turns":3,"total_cost_usd":0.01,"result":"listo"}\n'
FIN
cat >"$SES/notion" <<FIN
#!/usr/bin/env bash
case "\$1" in
  card) printf '{"id":"c388","clave":"DEVKIT-9388","estado":"%s","titulo":"prueba","tipo":"bug"}\n' "\$(cat "$SES/estado")" ;;
  set) shift 2; for p in "\$@"; do case "\$p" in Estado=*) printf '%s' "\${p#Estado=}" >"$SES/estado" ;; esac; done ;;
  comentar) echo "\$3" >>"$SES/comentarios" ;;
  contenido) echo '## Objetivo' ;;
  comentarios) : ;;
  *) exit 1 ;;
esac
FIN
printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "$SES/bloqueos" >"$SES/task-block"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SES/libre"
chmod +x "$SES/claude" "$SES/notion" "$SES/task-block" "$SES/libre"
ses_env=(DEVKIT_WS="$SES/ws" DEVKIT_RUN_DIR="$SES/run" DEVKIT_CLAUDE_BIN="$SES/claude"
  DEVKIT_NOTION_BIN="$SES/notion" DEVKIT_TASK_BLOCK_BIN="$SES/task-block" DEVKIT_RUN_BIN="$SES/libre"
  DEVKIT_FRONTERA_CACHE_DIR="$SES/run/frontera" DEVKIT_COSTOS_LOG="$SES/costos.log"
  DEVKIT_CLAUDE_PROJECTS_DIR="$SES/proyectos" DEVKIT_ARRANQUE_ESPERA=20)
ses_run() { env "${ses_env[@]}" bash "$HERE/devkit-run.sh" "$@"; }
llamadas_ses() { wc -l <"$SES/llamadas" 2>/dev/null | tr -d ' '; }
marca_ses() { [ -f "$SES/run/sesion-caducada" ] && echo si || echo no; }

printf Lista >"$SES/estado"
: >"$SES/caducada"
ses_salida=$(ses_run task-start DEVKIT-9388 2>&1); ses_rc=$?
check_igual "sesión: la card vuelve a Lista, no a Bloqueada" Lista "$(cat "$SES/estado")"
check_igual "sesión: sin task-block ni comentario en Notion" "" \
  "$(cat "$SES/bloqueos" "$SES/comentarios" 2>/dev/null)"
check_igual "sesión: el motivo queda en watch.log" 1 \
  "$(grep -c 'ALARMA: sesión de Claude caducada.*OAuth session expired' "$SES/run/watch.log")"
check_igual "sesión: deja la marca" si "$(marca_ses)"
check_igual "sesión: quien lanza a mano ve la causa, no 'no arrancó'" "71 1 0" \
  "$ses_rc $(grep -c 'no lanzó: sesión de Claude caducada' <<<"$ses_salida") $(grep -c 'no arrancó' "$SES/run/watch.log")"

ses_estado=$(ses_run --estado --foto 2>&1)
check_igual "sesión: --estado muestra la fila de alerta" 1 \
  "$(grep -c '^ALERTA: sesión de Claude caducada: ejecuta claude y /login' <<<"$ses_estado")"
check_igual "sesión: la fila en espera dice la causa, no 'bucle parado'" "1 0" \
  "$(grep -c '(en espera).*sesión de Claude' <<<"$ses_estado") $(grep -c '(en espera).*bucle parado' <<<"$ses_estado")"

env "${ses_env[@]}" bash "$WATCH" --intentar-lanzar-cola 1 >/dev/null 2>&1
check_igual "sesión: el bucle no toma la cola" 77 "$?"
ses_antes=$(llamadas_ses)
env "${ses_env[@]}" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" \
  bash "$WATCH" --run-skill pr-review-9-abc1234 "/pr-review 9" revisar:9:abc1234 >"$SES/bucle.out" 2>&1
check_igual "sesión: el bucle no lanza skills con la marca puesta" "$ses_antes" "$(llamadas_ses)"

ses_run --sonda-sesion; ses_rc=$?
check_igual "sesión: la sonda que falla mantiene la marca" "1 si" "$ses_rc $(marca_ses)"
ses_desde=$(cut -f1 "$SES/run/sesion-caducada")
: >"$SES/sobrecarga"
ses_run --sonda-sesion; ses_run --sonda-sesion; ses_rc=$?
rm "$SES/sobrecarga"
check_igual "sesión: la sonda que falla por otra causa mantiene la marca y su hora" "1 $ses_desde" \
  "$ses_rc $(cut -f1 "$SES/run/sesion-caducada")"
check_igual "sesión: y deja el motivo real en watch.log, una sola vez" 1 \
  "$(grep -c 'sonda de sesión: falló por otra causa (API Error: 529 overloaded)' "$SES/run/watch.log")"
# Bucle vivo y bucle caído (H8), con un `ps` doble: el real depende del contenedor.
printf '#!/usr/bin/env bash\necho "1 bash /opt/devkit/scripts/watch.sh"\n' >"$SES/ps-vivo"
printf '#!/usr/bin/env bash\necho "1 bash otra-cosa"\n' >"$SES/ps-caido"
chmod +x "$SES/ps-vivo" "$SES/ps-caido"
printf '%s consultando GitHub\n' "$(date +%FT%T%:z)" >>"$SES/run/watch.log"
ses_estado=$(DEVKIT_PS_BIN="$SES/ps-vivo" ses_run --estado --foto 2>&1)
check_igual "sesión: con otra causa, --estado dice el motivo real y no pide /login" "1 1 0" \
  "$(grep -c '^ALERTA: Claude no responde: API Error: 529 overloaded; el bucle reintenta solo (hace' <<<"$ses_estado") $(grep -c '(en espera).*Claude no responde' <<<"$ses_estado") $(grep -c '^ALERTA.*/login' <<<"$ses_estado")"
ses_estado=$(DEVKIT_PS_BIN="$SES/ps-caido" ses_run --estado --foto 2>&1)
check_igual "sesión: con otra causa y el bucle caído, --estado no promete un reintento" "1 1 0" \
  "$(grep -c '^ALERTA: Claude no responde: API Error: 529 overloaded; bucle parado, nadie reintenta (hace' <<<"$ses_estado") $(grep -c '(en espera).*Claude no responde' <<<"$ses_estado") $(grep -c 'reintenta solo' <<<"$ses_estado")"
# Alto y sin GH_TOKEN con el bucle vivo (H9, DEVKIT-494): `pasada` corre la
# sonda, no consulta GitHub y deja el tick que lo dice, así que `--estado` no
# presenta el bucle como caído. Cada caso aísla su causa (H10): en alto hay
# token y un `gh` doble, así solo el modo puede suprimir la consulta.
mkdir -p "$SES/bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$SES/bin/gh"
chmod +x "$SES/bin/gh"
: >"$SES/sobrecarga"
for ses_caso in alto sin-token; do
  sed -i -E '/ (consultando GitHub$|sin consultar GitHub: )/d' "$SES/run/watch.log"
  ses_token=(-u GH_TOKEN)
  ses_tick='sin consultar GitHub: falta GH_TOKEN o .git'
  ses_bucle='bucle: vivo sin GitHub (falta GH_TOKEN o .git), último tick hace'
  if [ "$ses_caso" = alto ]; then
    echo alto >"$SES/run/modo"
    ses_token=(GH_TOKEN=x PATH="$SES/bin:$PATH")
    ses_tick='sin consultar GitHub: modo alto'
    ses_bucle='bucle: vivo, en modo alto no consulta GitHub'
  fi
  ses_antes=$(llamadas_ses)
  env "${ses_token[@]}" "${ses_env[@]}" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" \
    bash "$WATCH" --pasada >"$SES/pasada.out" 2>&1
  check_igual "sesión, $ses_caso: la pasada corre la sonda y deja el tick sin consulta" "1 0 1" \
    "$(($(llamadas_ses) - ses_antes)) $(grep -c 'consultando GitHub$' "$SES/run/watch.log") $(grep -c " $ses_tick\$" "$SES/pasada.out")"
  # `--pasada` solo escribe en su salida: el bucle real la redirige a watch.log.
  cat "$SES/pasada.out" >>"$SES/run/watch.log"
  ses_estado=$(DEVKIT_PS_BIN="$SES/ps-vivo" ses_run --estado --foto 2>&1)
  check_igual "sesión, $ses_caso: la cabecera nombra el caso, sin SIN SEÑAL ni parado" "1 0" \
    "$(grep -c "^$ses_bucle" <<<"$ses_estado") $(grep -cE 'SIN SEÑAL|parado' <<<"$ses_estado")"
  check_igual "sesión, $ses_caso: la alerta dice que el bucle reintenta solo" "1 1" \
    "$(grep -c '^ALERTA: Claude no responde: API Error: 529 overloaded; el bucle reintenta solo (hace' <<<"$ses_estado") $(grep -c '(en espera).*Claude no responde' <<<"$ses_estado")"
  rm -f "$SES/run/modo"
done
# Sin tick ninguno, en modo trabajo: puede estar colgado, y la alerta no
# afirma que esté parado ni que reintente.
sed -i -E '/ (consultando GitHub$|sin consultar GitHub: )/d' "$SES/run/watch.log"
ses_estado=$(DEVKIT_PS_BIN="$SES/ps-vivo" ses_run --estado --foto 2>&1)
check_igual "sesión, sin tick: la alerta no afirma que el bucle esté parado ni que reintente" "1 0" \
  "$(grep -c '^ALERTA: Claude no responde: API Error: 529 overloaded; bucle sin señal reciente (hace' <<<"$ses_estado") $(grep -cE 'bucle parado|reintenta' <<<"$ses_estado")"
rm "$SES/sobrecarga"
ses_run --sonda-sesion
ses_estado=$(ses_run --estado --foto 2>&1)
check_igual "sesión: si vuelve a fallar por autenticación, --estado pide /login otra vez" "$ses_desde 1 0" \
  "$(cut -f1 "$SES/run/sesion-caducada") $(grep -c '^ALERTA: sesión de Claude caducada: ejecuta claude y /login' <<<"$ses_estado") $(grep -c '^ALERTA.*529' <<<"$ses_estado")"
rm "$SES/caducada"
ses_run --sonda-sesion; ses_rc=$?
check_igual "sesión: la sonda que pasa quita la marca" "0 no" "$ses_rc $(marca_ses)"

# La card devuelta conserva su rama vacía: al relanzar parte del main actual.
git -C "$SES/ws" switch -q main
git -C "$SES/ws" commit -q --allow-empty -m "otro merge" --no-gpg-sign
git -C "$SES/ws" push -q origin main
ses_run task-start DEVKIT-9388 >/dev/null 2>&1
check_igual "sesión: la rama devuelta avanza a main sin force push" \
  "$(git -C "$SES/ws" rev-parse main)" "$(git -C "$SES/ws" rev-parse HEAD)"

# Reanudación: la card ya estaba En progreso, así que no hay a dónde
# devolverla y watch.log dice cómo relanzarla.
printf 'En progreso' >"$SES/estado"
: >"$SES/caducada"
ses_run task-start DEVKIT-9388 >/dev/null 2>&1
check_igual "sesión al reanudar: la card sigue En progreso" "En progreso" "$(cat "$SES/estado")"
check_igual "sesión al reanudar: watch.log dice cómo relanzarla" 1 \
  "$(grep -c 'DEVKIT-9388 queda En progreso sin agente.*dk task-start DEVKIT-9388' "$SES/run/watch.log")"
rm "$SES/run/sesion-caducada"

# Camino del bucle (--sync): pr-review pierde la sesión a mitad del ciclo.
: >"$SES/caducada"
rm -f "$SES/bloqueos" "$SES/llamadas"
echo revisar:9:abc1234 >"$SES/run/launched"
env "${ses_env[@]}" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" DEVKIT_REVIEW_PREP_BIN="$REVIEW_PREP_DOBLE" \
  bash "$WATCH" --run-skill pr-review-9-abc1234 "/pr-review 9" revisar:9:abc1234 DEVKIT-9388 >"$SES/bucle.out" 2>&1
check_igual "sesión en el bucle: un solo intento, sin cuota ni reintento" 1 "$(llamadas_ses)"
check_igual "sesión en el bucle: no bloquea la card" "" "$(cat "$SES/bloqueos" 2>/dev/null)"
check_igual "sesión en el bucle: desmarca para relanzar al volver" 0 \
  "$(grep -c 'revisar:9:abc1234' "$SES/run/launched" 2>/dev/null)"
check_igual "sesión en el bucle: deja la causa en el log" 1 \
  "$(grep -c 'ALARMA: pr-review-9-abc1234 terminó con error (rc=1): sesión de Claude caducada' "$SES/bucle.out")"

printf '{"is_error":true,"terminal_reason":"api_error","result":"API Error: 500"}\n' >"$SES/otro.log"
ses_run --fallo-sesion "/pr-review 9" "$SES/otro.log"; ses_rc=$?
printf '{"is_error":false,"result":"El endpoint respondió 401 por OAuth"}\n' >"$SES/otro.log"
ses_run --fallo-sesion "/pr-review 9" "$SES/otro.log"
check_igual "sesión: otro api_error y un resultado que habla de 401 no cuentan" "1 1" "$ses_rc $?"

# La entrada consolidada con la sesión caducada y sin marca (DEVKIT-491). El
# agente muere después de que el lanzador ya salió con 0, que es cuando el
# intento queda contado. El `ps` doble deja ver solo los agentes de esta Épica.
printf '[%s]\n' "$(epi_card DEVKIT-9491 '12 hours ago')" >"$SES/hechas.json"
cat >"$SES/notion-epica" <<FIN
#!/usr/bin/env bash
case "\$1" in
  epicas-hechas) cat "$SES/hechas.json" ;;
  epicas-abiertas) echo '[]' ;;
  *) exit 1 ;;
esac
FIN
# No responde hasta que `doc_pasada` volvió y abre `suelta`, con 300 s de tope.
cat >"$SES/claude-lenta" <<FIN
#!/usr/bin/env bash
case "\$*" in
  "-p ok "*|*/usage*) ;;
  *) fin=\$((SECONDS + 300))
     until [ -e "$SES/suelta" ] || [ "\$SECONDS" -ge "\$fin" ]; do sleep 0.05; done ;;
esac
exec "$SES/claude" "\$@"
FIN
printf '#!/usr/bin/env bash\nps "$@" | grep DEVKIT-9491\nexit 0\n' >"$SES/ps-epica"
chmod +x "$SES/notion-epica" "$SES/claude-lenta" "$SES/ps-epica"
mkdir -p "$SES/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$SES/ws/.devkit/devkit.toml"

doc_pasada() {
  rm -f "$SES/suelta"
  env -u GH_TOKEN "${ses_env[@]}" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" DEVKIT_NOTION_BIN="$SES/notion-epica" \
    DEVKIT_COLA_BIN=true DEVKIT_CLAUDE_BIN="$SES/claude-lenta" DEVKIT_PS_BIN="$SES/ps-epica" \
    DEVKIT_ARRANQUE_ESPERA=1 bash "$WATCH" --pasada >>"$SES/doc.out" 2>&1
  # El lanzador ya salió: ahora el agente puede responder.
  : >"$SES/suelta"
}
doc_esperar() {  # hasta que el agente lanzado deje su cierre en watch.log
  local i=0
  while [ "$i" -lt 150 ] \
    && ! grep -qE '"/task-document DEVKIT-9491" (terminado|falló)' "$SES/run/watch.log" 2>/dev/null; do
    sleep 0.2
    i=$((i + 1))
  done
}
# Lo que borra un reinicio: RUN_DIR es tmpfs, salvo lo que deja el arranque.
doc_reiniciar() {
  rm -f "$SES/run/watch.log" "$SES/run/sesion-caducada" "$SES/run/launched" \
    "$SES"/run/consolidar-* "$SES"/run/task-document-*
}
doc_cuenta() { tr '\t\n' '  ' <"$SES/ws/.devkit/consolidar.local" 2>/dev/null | sed 's/ $//'; }

doc_reiniciar
rm -f "$SES/ws/.devkit/consolidar.local" "$SES/llamadas"
: >"$SES/caducada"
for doc_vuelta in 1 2; do
  doc_pasada
  doc_esperar
  check_igual "sesión y épica, vuelta $doc_vuelta: sin marca lanza, y el agente muere y la deja" \
    "DEVKIT-9491 1 si" "$(doc_cuenta) $(marca_ses)"
  doc_pasada
  check_igual "sesión y épica, vuelta $doc_vuelta: ese intento no cuenta y lo dice" "|1" \
    "$(doc_cuenta)|$(grep -c 'doc-epica DEVKIT-9491: el task-document se cortó con la sesión' "$SES/doc.out")"
  doc_reiniciar
  : >"$SES/doc.out"
done
rm "$SES/caducada"
doc_pasada
doc_esperar
check_igual "sesión y épica: al volver la sesión, tras dos reinicios, el agente corre y termina bien" \
  "1 no DEVKIT-9491 1" \
  "$(grep -c '"/task-document DEVKIT-9491" terminado' "$SES/run/watch.log") $(marca_ses) $(doc_cuenta)"

# Otro fallo sí gasta el intento, aunque el log se revise igual.
doc_reiniciar
rm -f "$SES/ws/.devkit/consolidar.local"
: >"$SES/sobrecarga"
doc_pasada
doc_esperar
doc_pasada
check_igual "sesión y épica: un corte por otra causa sí cuenta" "DEVKIT-9491 2" "$(doc_cuenta)"
doc_esperar
rm "$SES/sobrecarga"

# --- Trabajo pendiente sin ejecutar nada: --pendiente (DEVKIT-532) ----------
# `cola.sh` real con un doble de Notion, y un `gh` de mentira que aplica el
# `--jq` de watch.sh sobre JSON, así los filtros que se prueban son los reales.
PEND="$TMP/pendiente"
mkdir -p "$PEND/bin" "$PEND/gh" "$PEND/ws/.devkit" "$PEND/ws/.git"
printf '[devkit]\nproject = "DEVKIT"\n' >"$PEND/ws/.devkit/devkit.toml"
cat >"$PEND/notion" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$PEND_DIR/notion-llamadas"
[ ! -f "$PEND_DIR/notion-falla" ] || exit 1
case "$1" in
  activas) cat "$PEND_DIR/activas" ;;
  epicas-abiertas|epicas-backlog|sueltas|sueltas-backlog) echo '[]' ;;
  *) exit 64 ;;
esac
FIN
# `gh api user` con un token sin usuario (el de Actions) imprime el cuerpo del
# error en stdout además de fallar.
cat >"$PEND/bin/gh" <<'FIN'
#!/usr/bin/env bash
d=$PEND_DIR/gh
printf '%s %s\n' "$1" "$2" >>"$PEND_DIR/gh-llamadas"
[ "$(cat "$d/falla" 2>/dev/null)" != "$1 $2" ] || { echo '{"message":"Forbidden"}'; exit 1; }
case "$1 $2" in
  "api user") echo bot ;;
  "pr list") case "$*" in
      *"--state merged"*) jq -r "${@: -1}" "$d/mergeados.json" ;;
      *) jq -r "${@: -1}" "$d/abiertos.json" ;;
    esac ;;
  "pr view") cat "$d/pr-$3.json" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$PEND/notion" "$PEND/bin/gh"

pend_reset() {
  echo '[]' >"$PEND/activas"
  echo '[]' >"$PEND/gh/mergeados.json"
  echo '[]' >"$PEND/gh/abiertos.json"
  rm -f "$PEND/notion-falla" "$PEND/gh/falla" "$PEND"/gh/pr-*.json
  : >"$PEND/gh-llamadas"
  : >"$PEND/notion-llamadas"
}
pend_abierto() {  # pend_abierto <num> <título> [isDraft]
  jq --argjson n "$1" --arg t "$2" --argjson d "${3:-false}" \
    '. + [{number: $n, title: $t, url: "u/\($n)", isDraft: $d}]' "$PEND/gh/abiertos.json" >"$PEND/gh/tmp"
  mv "$PEND/gh/tmp" "$PEND/gh/abiertos.json"
}
pend_mergeado() {  # pend_mergeado <num> <título> <hace cuánto, formato de date -d>
  jq --argjson n "$1" --arg t "$2" --arg at "$(date -u -d "$3" +%FT%TZ)" \
    '. + [{number: $n, title: $t, url: "u/\($n)", mergedAt: $at}]' "$PEND/gh/mergeados.json" >"$PEND/gh/tmp"
  mv "$PEND/gh/tmp" "$PEND/gh/mergeados.json"
}
pend_pr() {  # pend_pr <num> <mergeable> <reviews> <comments>
  printf '{"headRefOid":"a1","mergeable":"%s","reviews":[%s],"comments":[%s]}' "$2" "$3" "$4" \
    >"$PEND/gh/pr-$1.json"
}
# Deja la salida en PEND_OUT y el código en PEND_RC. Los argumentos son
# asignaciones que mandan sobre las de base.
pend() {
  PEND_OUT=$(env PEND_DIR="$PEND" PATH="$PEND/bin:$PATH" GH_TOKEN=x DEVKIT_WS="$PEND/ws" \
    DEVKIT_RUN_DIR="$PEND/no-existe" DEVKIT_NOTION_BIN="$PEND/notion" "$@" \
    bash "$WATCH" --pendiente 2>"$PEND/err")
  PEND_RC=$?
}

pend_reset
pend
check_igual "pendiente: sin trabajo, nada y rc 0" "0:nada" "$PEND_RC:$PEND_OUT"

pend_reset
echo '[{"clave":"DEVKIT-7","estado":"En progreso","nivel":"Tarea"}]' >"$PEND/activas"
pend
check_igual "pendiente: trabajo en Notion, la línea de cola.sh tal cual" \
  "0:$(printf 'vuelo\tDEVKIT-7\tEn progreso')" "$PEND_RC:$PEND_OUT"
check_igual "pendiente: con trabajo en Notion no consulta GitHub" "" "$(cat "$PEND/gh-llamadas")"

pend_reset
pend_mergeado 40 "DEVKIT-3 sin marcador" "-1 hour"
pend_mergeado 41 "DEVKIT-4 ya cerrado" "-1 hour"
pend_mergeado 42 "DEVKIT-5 fuera de la ventana" "-3 days"
pend_pr 40 UNKNOWN "" ""
pend_pr 41 UNKNOWN "" "$(closed T01 f1)"
pend_pr 42 UNKNOWN "" ""
pend
check_igual "pendiente: solo cierra el mergeado sin devkit-closed y reciente" \
  "0:$(printf 'pr\tDEVKIT-3\tcerrar #40')" "$PEND_RC:$PEND_OUT"

pend_reset
pend_abierto 50 "DEVKIT-10 comentario"
pend_pr 50 MERGEABLE "$(rev T01 a1 OK)" "$(doc T02 a1),$(comment humano T03 'falta X')"
pend_abierto 51 "DEVKIT-11 conflicto"
pend_pr 51 CONFLICTING "$(rev T01 a1 OK)" "$(doc T02 a1)"
pend_abierto 52 "DEVKIT-12 espera aprobación"
pend_pr 52 MERGEABLE "$(rev T01 a1 OK)" "$(doc T02 a1)"
pend_abierto 53 "DEVKIT-13 sin revisar"
pend_pr 53 MERGEABLE "" ""
pend_abierto 54 "DEVKIT-14 bloqueado"
pend_pr 54 MERGEABLE "" "$(block T01 a1)"
pend DEVKIT_WATCH_BOT=  # el login sale de `gh api user`
check_igual "pendiente: comentario tras el OK, conflicto y sin revisar; el resto no" \
  "0:$(printf 'pr\tDEVKIT-10\tfix-humano #50\npr\tDEVKIT-11\tmezclar #51\npr\tDEVKIT-13\trevisar #53')" \
  "$PEND_RC:$PEND_OUT"
check_igual "pendiente: solo lee GitHub" "api user,pr list,pr view" \
  "$(sort -u "$PEND/gh-llamadas" | paste -sd,)"
check_igual "pendiente: no escribe en Notion" 0 \
  "$(grep -cE '^(set|comentar|crear)' "$PEND/notion-llamadas")"
check_igual "pendiente: no crea RUN_DIR ni archivos en el workspace" ".devkit,.devkit/devkit.toml,.git" \
  "$([ ! -e "$PEND/no-existe" ] && cd "$PEND/ws" && find . -mindepth 1 | sed 's|^\./||' | sort | paste -sd,)"

# Sin pr-<n>.json: si alguno pasara el filtro, `gh pr view` fallaría.
pend_reset
pend_abierto 60 "DEVKIT-20 borrador" true
pend_abierto 61 "arreglo sin Clave"
pend_abierto 62 "DEVKIT-0 la -0"
pend_abierto 63 "OTRO-1 otro proyecto"
pend_mergeado 64 "arreglo sin Clave" "-1 hour"
pend
check_igual "pendiente: borrador, sin Clave, la -0 y otro proyecto no cuentan" "0:nada" "$PEND_RC:$PEND_OUT"

# Un fallo, con trabajo ya visto antes de él, no imprime nada.
for pend_falla in "pr list" "pr view"; do
  pend_reset
  pend_mergeado 40 "DEVKIT-3 sin marcador" "-1 hour"
  pend_abierto 50 "DEVKIT-10 sin revisar"
  pend_pr 40 UNKNOWN "" ""
  pend_pr 50 MERGEABLE "" ""
  echo "$pend_falla" >"$PEND/gh/falla"
  pend
  check_igual "pendiente: falla gh $pend_falla, rc 1 sin salida" "1:" "$PEND_RC:$PEND_OUT"
done
pend_reset
echo "api user" >"$PEND/gh/falla"
pend DEVKIT_WATCH_BOT=
check_igual "pendiente: sin login de la cuenta máquina, rc 1 sin salida" "1:" "$PEND_RC:$PEND_OUT"
pend DEVKIT_WATCH_BOT=bot
check_igual "pendiente: con DEVKIT_WATCH_BOT no hace falta gh api user" "0:nada" "$PEND_RC:$PEND_OUT"
pend_reset
: >"$PEND/notion-falla"
pend
check_igual "pendiente: Notion no responde, rc 1 sin salida" "1:" "$PEND_RC:$PEND_OUT"

# Sin forma de mirar los PRs no hay `nada`, aunque el doble de `gh` respondería.
pend_reset
pend GH_TOKEN=
check_igual "pendiente: sin GH_TOKEN, rc 1 sin salida" "1::" \
  "$PEND_RC:$PEND_OUT:$(cat "$PEND/gh-llamadas")"
rmdir "$PEND/ws/.git"
pend
check_igual "pendiente: sin .git, rc 1 sin salida" "1::" \
  "$PEND_RC:$PEND_OUT:$(cat "$PEND/gh-llamadas")"

# --- Un solo epic-plan por Épica, con procesos reales (DEVKIT-521) -----------
# watch.sh, cola.sh y devkit-run.sh reales, con el `ps` del contenedor, que solo
# muestra los `claude -p` de la corrida (DEVKIT-639); dobles solo de `claude` y
# de notion.sh. El de `claude` queda vivo hasta que la prueba
# escribe en su FIFO (300 s de tope por si la prueba muere antes). La Clave no
# existe: con una real, chocaría con un epic-plan vivo de la máquina.
REAL="$TMP/real"
mkdir -p "$REAL/run/frontera" "$REAL/proyectos" "$REAL/ws/.devkit"
: >"$REAL/run/ready"
for m in fable opus sonnet; do printf si >"$REAL/run/frontera/$m"; done
printf 'project = "DEVKIT"\n' >"$REAL/ws/.devkit/devkit.toml"
git init -q "$REAL/ws"
git -C "$REAL/ws" config user.email test@example.com
git -C "$REAL/ws" config user.name test
git -C "$REAL/ws" add -A
git -C "$REAL/ws" commit -q -m init --no-gpg-sign
git -C "$REAL/ws" branch -q -m main
mkfifo "$REAL/suelta"
echo '[]' >"$REAL/hijas"
cat >"$REAL/claude" <<FIN
#!/usr/bin/env bash
case "\$*" in "-p --model "*) ;; *) exit 1 ;; esac
cat >/dev/null
echo x >>"$REAL/llamadas"
exec 3<>"$REAL/suelta"
ps -o pgid= -p \$\$ | tr -d ' ' >"$REAL/grupo"
read -r -t 300 -u 3 _
printf '{"is_error":false,"terminal_reason":"completed","num_turns":3,"total_cost_usd":0.01,"result":"listo"}\n'
FIN
real_epica='{"id":"e521","clave":"DEVKIT-9521","estado":"Lista","nivel":"Épica","prioridad":"media","agente":"claude","depende":[]}'
cat >"$REAL/notion" <<FIN
#!/usr/bin/env bash
case "\$1" in
  activas|epicas-abiertas) echo '[$real_epica]' ;;
  card) echo '$real_epica' ;;
  hijas) cat "$REAL/hijas" ;;
  criterios) echo "criterio definido" ;;
  *) echo '[]' ;;
esac
FIN
printf '#!/usr/bin/env bash\necho "$*" >>"%s"\n' "$REAL/bloqueos" >"$REAL/task-block"
chmod +x "$REAL/claude" "$REAL/notion" "$REAL/task-block"

# Cada worker nace con `setsid`: se mata su grupo, que incluye al doble. Se
# buscan en `ps` por la ruta de su log y no solo el primero: si una guarda
# falla, nace un segundo worker que tampoco debe quedar vivo.
real_matar() {
  local g args
  ps -eo pgid=,args= -ww 2>/dev/null | while read -r g args; do
    case "$args" in *" --worker "*"$REAL/run/"*) kill -- "-$g" 2>/dev/null ;; esac
  done
}
trap 'real_matar; rm -rf "$TMP"' EXIT

real_env=(DEVKIT_WS="$REAL/ws" DEVKIT_RUN_DIR="$REAL/run" DEVKIT_CLAUDE_BIN="$REAL/claude"
  DEVKIT_NOTION_BIN="$REAL/notion" DEVKIT_RUN_BIN="$HERE/devkit-run.sh" DEVKIT_COLA_BIN="$HERE/cola.sh"
  DEVKIT_TASK_BLOCK_BIN="$REAL/task-block" DEVKIT_FRONTERA_CACHE_DIR="$REAL/run/frontera"
  DEVKIT_COSTOS_LOG="$REAL/costos.log" DEVKIT_CLAUDE_PROJECTS_DIR="$REAL/proyectos"
  DEVKIT_ROLES_FILE="$HERE/../agents/roles.toml" DEVKIT_COLA_GRACIA=0 DEVKIT_ARRANQUE_ESPERA=1)
# Sin GH_TOKEN la pasada no consulta GitHub; sin DEVKIT_ORIGEN, un lanzamiento
# a mano no se hace pasar por el del bucle.
real_bash() { env -u GH_TOKEN -u DEVKIT_ORIGEN "${real_env[@]}" bash "$@"; }
real_pasada() { real_bash "$WATCH" --pasada >>"$REAL/run/watch.log" 2>&1; }
real_planificar() { real_bash "$HERE/cola.sh" --planificar 2>&1; }
real_lanzando() { grep -c ' lanzando (origen=' "$REAL/run/watch.log"; }
real_libre() { real_otros=$(real_bash "$HERE/devkit-run.sh" --otros-agentes 2>&1); }
real_terminado() {
  grep -qF 'terminado [epic-plan-1]:' "$REAL/run/watch.log" && ! kill -0 -- "-$real_grupo" 2>/dev/null
}

# Con otro `claude -p` a la vista, el bucle espera y no lanza: si quedó vivo
# alguno de la corrida, se dice aquí en vez de dejar fallos sin causa.
esperar real_libre
check_igual "real: precondición, ningún otro claude -p vivo" 0 \
  "$(real_libre; printf '%s' "$?")"
check_igual "real: antes de lanzar, la cola ofrece la Épica" $'planificar\tDEVKIT-9521' \
  "$(real_planificar)"

real_pasada
esperar test -s "$REAL/grupo"
real_grupo=$(cat "$REAL/grupo" 2>/dev/null)
check_igual "real: primera pasada, el epic-plan queda vivo" si \
  "$(kill -0 -- "-${real_grupo:-0}" 2>/dev/null && echo si || echo no)"
check_igual "real: primera pasada, una sola línea lanzando, de la Épica y con origen bucle" "1 1" \
  "$(real_lanzando) $(grep -cE ' epic-plan-1 lanzando \(origen=bucle\) .*"/epic-plan DEVKIT-9521"' "$REAL/run/watch.log")"

real_pasada
check_igual "real: con el epic-plan vivo, la cola no la ofrece" "" "$(real_planificar)"
check_igual "real: segunda pasada, sigue una sola línea lanzando" 1 "$(real_lanzando)"
# Una línea de espera diría que cola.sh la ofreció igual y que la frenó otra
# guarda (`--otros-agentes`).
check_igual "real: segunda pasada, sin ALARMA ni espera" "0 0" \
  "$(grep -c 'ALARMA' "$REAL/run/watch.log") $(grep -cE 'cola-[0-9]+ espera: ' "$REAL/run/watch.log")"

real_salida=$(real_bash "$HERE/devkit-run.sh" epic-plan DEVKIT-9521 2>&1)
check_igual "real: a mano sobre la misma Épica, sale con 68" 68 "$?"
check_igual "real: a mano, dice que ya hay uno en curso" 1 \
  "$(grep -c 'ya hay un lanzamiento de "/epic-plan DEVKIT-9521"' <<<"$real_salida")"
check_igual "real: a mano, sin otra línea lanzando" 1 "$(real_lanzando)"

real_estado=$(real_bash "$HERE/devkit-run.sh" --estado --foto 2>&1)
# Columnas SKILL, CARD, PR y LANZÓ.
check_igual "real: --estado muestra una fila, con la Épica en CARD y bucle en LANZÓ" 1 \
  "$(grep -cE 'epic-plan +DEVKIT-9521 +[^ ]+ +bucle ' <<<"$real_estado")"

printf 'x\n' 1<>"$REAL/suelta"
esperar real_terminado
check_igual "real: liberado, el worker termina" si "$(real_terminado && echo si || echo no)"
check_igual "real: terminado y todavía sin hijas, la cola la ofrece otra vez" \
  $'planificar\tDEVKIT-9521' "$(real_planificar)"
echo '[{"id":"h521","clave":"DEVKIT-9522","nivel":"Tarea","estado":"Por refinar"}]' >"$REAL/hijas"
check_igual "real: con hijas, la cola no la ofrece" "" "$(real_planificar)"
real_pasada
check_igual "real: con hijas, otra pasada no la planifica" "1 1" \
  "$(real_lanzando) $(wc -l <"$REAL/llamadas" | tr -d ' ')"
check_igual "real: el bucle no bloqueó la Épica ni dejó ALARMA" "0 0" \
  "$(cat "$REAL/bloqueos" 2>/dev/null | wc -l | tr -d ' ') $(grep -c 'ALARMA' "$REAL/run/watch.log")"

# --- Card varada En progreso (DEVKIT-550) ------------------------------------
# watch.sh real con un doble de notion.sh, un candado de verdad y, como sesión
# interactiva, una copia de `bash` llamada `claude`. No de `sleep`: donde
# coreutils es un binario multiuso (ubuntu-26.04), la copia muere porque no
# reconoce ese nombre.
VAR=$(mktemp -d "$TMP/varada.XXXXXX")
VAR=$(cd "$VAR" && pwd -P) # interactive_session_alive compara rutas resueltas
mkdir -p "$VAR/ws/.devkit" "$VAR/run" "$VAR/bin"
printf 'project = "DEVKIT"\n' >"$VAR/ws/.devkit/devkit.toml"
# Anota cada llamada: la prueba de "solo lee" mira que no haya otra que `activas`.
cat >"$VAR/notion.sh" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$VARADA_DIR/llamadas"
[ -z "${VARADA_NOTION_RC:-}" ] || exit "$VARADA_NOTION_RC"
cat "$VARADA_DIR/activas.json"
FIN
chmod +x "$VAR/notion.sh"
cp "$(command -v bash)" "$VAR/bin/claude"
mkfifo "$VAR/espera"

var_card() {  # var_card <Clave> <Estado> <Nivel> <Agente> [PR]
  jq -nc --arg c "$1" --arg e "$2" --arg n "$3" --arg a "$4" --arg p "${5:-}" \
    '{clave: $c, estado: $e, nivel: $n, agente: $a, tipo: "feature", pr: $p}'
}
var_activas() { printf '[%s]\n' "$(join "$@")" >"$VAR/activas.json"; }
var_run() {  # deja la salida en VAR_OUT y el código en VAR_RC
  VAR_OUT=$(env VARADA_DIR="$VAR" DEVKIT_WS="$VAR/ws" DEVKIT_RUN_DIR="$VAR/run" \
    DEVKIT_NOTION_BIN="$VAR/notion.sh" bash "$WATCH" --varada 2>"$VAR/err")
  VAR_RC=$?
}

var_una=$(var_card DEVKIT-61 "En progreso" Tarea claude)
var_activas "$var_una"; var_run
check_igual "varada: sin candado ni sesión, la card está varada" $'0 varada\tDEVKIT-61' "$VAR_RC $VAR_OUT"
check_igual "varada: sin skill.lock previo, no lo crea" no \
  "$([ -e "$VAR/run/skill.lock" ] && echo si || echo no)"

var_activas "$(var_card DEVKIT-63 "En progreso" Tarea codex)" "$var_una"; var_run
check_igual "varada: una línea por card, en el orden de activas" \
  $'varada\tDEVKIT-63\nvarada\tDEVKIT-61' "$VAR_OUT"

var_activas "$(var_card DEVKIT-70 "En progreso" Épica claude)" \
  "$(var_card DEVKIT-71 "En progreso" Tarea claude https://github.com/o/r/pull/7)" \
  "$(var_card DEVKIT-72 "En progreso" Tarea humano)" \
  "$(var_card DEVKIT-73 Lista Tarea claude)" \
  "$(var_card DEVKIT-74 "Revisión automática" Tarea claude)" \
  "$(var_card DEVKIT-75 "Lista para merge" Tarea claude)" \
  "$(var_card DEVKIT-76 Bloqueada Tarea claude)"
var_run
check_igual "varada: Épica, con PR, de humano u otro Estado: nada, rc 0" "0 " "$VAR_RC $VAR_OUT"
var_activas; var_run
check_igual "varada: sin cards, nada y rc 0" "0 " "$VAR_RC $VAR_OUT"

var_activas "$var_una"
touch -d '2001-01-01T00:00:00Z' "$VAR/run/skill.lock"
var_fecha=$(stat -c %Y "$VAR/run/skill.lock")
var_run
check_igual "varada: candado libre, sigue varada" $'varada\tDEVKIT-61' "$VAR_OUT"
exec 9<"$VAR/run/skill.lock"; flock 9
var_run
exec 9<&-
check_igual "varada: con skill.lock tomado, ocupada" $'0 ocupada\tDEVKIT-61' "$VAR_RC $VAR_OUT"
check_igual "varada: no cambia la fecha de skill.lock" "$var_fecha" \
  "$(stat -c %Y "$VAR/run/skill.lock")"

# `exec` para que el pid sea el del propio `claude` y no el de un subshell.
# Espera con `read` sobre un fifo sin escritor: no deja procesos hijos.
(cd "$VAR/ws" && exec "$VAR/bin/claude" -c 'read -r -t 60 <>"$1"' _ "$VAR/espera") & var_sesion=$!
for ((i = 0; i < 100; i++)); do
  [ "$(ps -p "$var_sesion" -o comm= 2>/dev/null)" = claude ] && break
  sleep 0.1
done
check_igual "varada: la sesión de mentira está viva" claude \
  "$(ps -p "$var_sesion" -o comm= 2>/dev/null)"
var_run
kill "$var_sesion" 2>/dev/null; wait "$var_sesion" 2>/dev/null
check_igual "varada: con una sesión interactiva, ocupada" $'0 ocupada\tDEVKIT-61' "$VAR_RC $VAR_OUT"
var_run
check_igual "varada: cerrada la sesión, varada otra vez" $'varada\tDEVKIT-61' "$VAR_OUT"

VARADA_NOTION_RC=1 var_run
check_igual "varada: Notion no responde, rc 1 y stdout vacío" "1 " "$VAR_RC $VAR_OUT"
for var_mala in '' '{"object":"error"}' 'null' 'no es json' '["suelto"]'; do
  printf '%s' "$var_mala" >"$VAR/activas.json"; var_run
  check_igual "varada: respuesta «${var_mala:-vacía}», rc 1 y stdout vacío" "1 " "$VAR_RC $VAR_OUT"
done

check_igual "varada: solo consulta activas, no escribe en Notion" "activas DEVKIT" \
  "$(sort -u "$VAR/llamadas")"
check_igual "varada: no lanza nada ni escribe en RUN_DIR" skill.lock "$(ls -A "$VAR/run")"

# --- Retoma de la card varada (DEVKIT-551) -----------------------------------
# watch.sh y cola.sh reales, con dobles de notion.sh y de devkit-run.sh. El de
# devkit-run anota cada lanzamiento con su DEVKIT_ORIGEN; con `ocupado`, hay
# otro agente vivo. Sin `cola`, corre cola.sh; con él, un doble que imprime su
# contenido.
RET=$(mktemp -d "$TMP/retoma.XXXXXX")
RET=$(cd "$RET" && pwd -P)
mkdir -p "$RET/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$RET/ws/.devkit/devkit.toml"
git init -q "$RET/ws"
git -C "$RET/ws" symbolic-ref HEAD refs/heads/main # el init de CI crea master
git -C "$RET/ws" add .devkit/devkit.toml
git -C "$RET/ws" -c user.name=test -c user.email=test@example.com commit -q --no-gpg-sign -m init
cat >"$RET/notion.sh" <<FIN
#!/usr/bin/env bash
[ "\$1" = activas ] || { echo '[]'; exit 0; }
[ ! -f "$RET/notion-falla" ] || exit 1
cat "$RET/activas.json"
FIN
cat >"$RET/devkit-run" <<FIN
#!/usr/bin/env bash
if [ "\$1" = --otros-agentes ]; then
  [ ! -f "$RET/ocupado" ] || { echo "4242 claude -p /pr-review 9"; exit 1; }
  exit 0
fi
printf '%s %s\n' "\${DEVKIT_ORIGEN:-sin-origen}" "\$*" >>"$RET/lanzamientos"
FIN
cat >"$RET/cola-doble" <<FIN
#!/usr/bin/env bash
[ "\${1:-}" = --planificar ] || cat "$RET/cola"
FIN
printf '#!/usr/bin/env bash\nexit 0\n' >"$RET/ps-vacio"
chmod +x "$RET/notion.sh" "$RET/devkit-run" "$RET/cola-doble" "$RET/ps-vacio"

ret_env=(DEVKIT_WS="$RET/ws" DEVKIT_RUN_DIR="$RET/run" DEVKIT_NOTION_BIN="$RET/notion.sh"
  DEVKIT_RUN_BIN="$RET/devkit-run" DEVKIT_PS_BIN="$RET/ps-vacio" DEVKIT_COSTOS_LOG="$RET/costos.log"
  DEVKIT_WATCH_RETOMAS_FILE="$RET/run/retomas.local") # ret_limpiar la borra (DEVKIT-552)
ret_limpiar() {
  rm -rf "${RET:?}/run"
  rm -f "$RET/lanzamientos" "$RET/watch.log" "$RET/ocupado" "$RET/notion-falla" "$RET/cola" "$RET/ws/sin-commit.txt"
  git -C "$RET/ws" symbolic-ref HEAD refs/heads/main
  printf '[%s]\n' "$var_una" >"$RET/activas.json"
  mkdir -p "$RET/run"
}
ret_pasada() {  # ret_pasada <n> [VAR=valor ...]; deja en RET_OUT lo que lanzó solo ella
  local n=$1 cola=()
  shift
  [ ! -f "$RET/cola" ] || cola=(DEVKIT_COLA_BIN="$RET/cola-doble")
  rm -f "$RET/lanzamientos"
  env "${ret_env[@]}" "${cola[@]}" "$@" bash "$WATCH" --intentar-lanzar-cola "$n" >>"$RET/watch.log" 2>&1
  RET_OUT=$(cat "$RET/lanzamientos" 2>/dev/null)
}
# Como si el bucle llevara <s> segundos viendo la card varada.
ret_envejecer() { echo $(($(date +%s) - $1)) >"$RET/run/varada-DEVKIT-61"; }
ret_marca() { [ -f "$RET/run/varada-DEVKIT-61" ] && echo si || echo no; }
ret_avisos() { grep -c 'DEVKIT-61 varada En progreso' "$RET/watch.log"; }
OUT="$RET/watch.log"
RETOMA="bucle task-start DEVKIT-61"

ret_limpiar
ret_pasada 1
check_igual "retoma: la primera pasada no lanza" "" "$RET_OUT"
check_log "retoma: avisa la Clave y cuánto falta" \
  'cola-1: DEVKIT-61 varada En progreso sin nadie trabajándola; si sigue así, se retoma en 600 s'
ret_pasada 2
check_igual "retoma: la segunda tampoco lanza ni repite el aviso" " 1" "$RET_OUT $(ret_avisos)"
ret_envejecer 590; ret_pasada 3
check_igual "retoma: antes de los 600 s no lanza" "" "$RET_OUT"
ret_envejecer 600; ret_pasada 4
check_igual "retoma: a los 600 s lanza task-start con origen bucle" "$RETOMA" "$RET_OUT"
check_log "retoma: la línea terminado nombra la retoma, task-start y la Clave" \
  'cola-4 terminado: bash, retomada la card varada: task-start DEVKIT-61'
ret_pasada 5
check_igual "retoma: tras lanzar, la espera empieza de nuevo" " 2" "$RET_OUT $(ret_avisos)"

ret_limpiar
ret_pasada 1 DEVKIT_WATCH_RETOMAR_ESPERA=0
check_igual "retoma: con espera 0 lanza en la primera pasada" "$RETOMA" "$RET_OUT"
check_igual "retoma: con espera 0 no avisa cuánto falta" 0 "$(ret_avisos)"
ret_limpiar
ret_envejecer 101; ret_pasada 1 DEVKIT_WATCH_RETOMAR_ESPERA=100
check_igual "retoma: la espera es configurable" "$RETOMA" "$RET_OUT"

ret_limpiar
ret_envejecer 700
exec 9>"$RET/run/skill.lock"; flock 9
ret_pasada 1
exec 9>&-
check_igual "retoma: ocupada no lanza y olvida la espera" " no" "$RET_OUT $(ret_marca)"
ret_pasada 2
check_igual "retoma: varada otra vez, la espera empieza de cero" " 1" "$RET_OUT $(ret_avisos)"

for ret_estado in Bloqueada Lista; do
  ret_limpiar
  ret_envejecer 700
  printf '[%s]\n' "$(var_card DEVKIT-61 "$ret_estado" Tarea claude)" >"$RET/activas.json"
  [ "$ret_estado" != Lista ] || echo DEVKIT-90 >"$RET/cola"
  ret_pasada 1
  check_igual "retoma: la card pasa a $ret_estado, se olvida la espera" no "$(ret_marca)"
done

ret_limpiar
ret_envejecer 700; echo pausa >"$RET/run/modo"; ret_pasada 1
check_igual "retoma: en pausa no lanza y olvida la espera" " no" "$RET_OUT $(ret_marca)"
ret_envejecer 700; echo alto >"$RET/run/modo"; ret_pasada 2
check_igual "retoma: en alto no lanza" "" "$RET_OUT"
rm "$RET/run/modo"
ret_envejecer 700; printf '1\tcaducada\n' >"$RET/run/sesion-caducada"; ret_pasada 3
check_igual "retoma: con la sesión caducada no lanza" "" "$RET_OUT"

ret_limpiar
ret_envejecer 700; : >"$RET/ws/sin-commit.txt"; ret_pasada 1
check_igual "retoma: con el workspace sucio no lanza" "" "$RET_OUT"
check_log "retoma: con el workspace sucio deja cola-<n> espera" 'cola-1 espera: workspace sucio'
git -C "$RET/ws" symbolic-ref HEAD refs/heads/fix/DEVKIT-61-a-medias
ret_pasada 2
check_igual "retoma: sucio en la rama de la propia card, lanza" "$RETOMA" "$RET_OUT"

ret_limpiar
ret_envejecer 700; : >"$RET/ocupado"; ret_pasada 1
check_igual "retoma: con otro agente vivo no lanza" "" "$RET_OUT"
check_log "retoma: con otro agente vivo deja cola-<n> espera" 'cola-1 espera: otro agente: 4242'
rm "$RET/ocupado"; ret_pasada 2
check_igual "retoma: libre el workspace, lanza sin volver a esperar" "$RETOMA" "$RET_OUT"

ret_limpiar
ret_pasada 1 DEVKIT_WATCH_RETOMAR_ESPERA=10m
check_igual "retoma: con espera no numérica la primera pasada no lanza" "" "$RET_OUT"
check_log "retoma: con espera no numérica avisa que la ignora" \
  "cola-1: DEVKIT_WATCH_RETOMAR_ESPERA='10m' no es un número entero de segundos; se ignora y rigen 600 s"
check_log "retoma: con espera no numérica rigen los 600 s" 'si sigue así, se retoma en 600 s'

# Con cola.sh doblado la pregunta se hace aunque Notion no responda.
ret_limpiar
ret_envejecer 700; : >"$RET/cola"; : >"$RET/notion-falla"; ret_pasada 1
check_igual "retoma: si la pregunta falla no lanza, y conserva la espera" " si" "$RET_OUT $(ret_marca)"

# --- Tope de retomas (DEVKIT-552) --------------------------------------------
# Mismo montaje que DEVKIT-551, con un doble de task-block.sh que anota la Clave
# y el motivo, y un devkit-run que además sale con lo que diga `run-rc`.
cat >"$RET/task-block" <<FIN
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$RET/bloqueos"
[ ! -f "$RET/block-falla" ] || { echo "Notion no responde" >&2; exit 1; }
FIN
cat >"$RET/devkit-run-rc" <<FIN
#!/usr/bin/env bash
"$RET/devkit-run" "\$@" || exit
[ "\$1" = --otros-agentes ] || [ ! -f "$RET/run-rc" ] || exit "\$(cat "$RET/run-rc")"
FIN
chmod +x "$RET/task-block" "$RET/devkit-run-rc"
tope_limpiar() {
  ret_limpiar
  rm -f "$RET/bloqueos" "$RET/block-falla" "$RET/run-rc" "$RET/ws/.devkit/retomas.local"
}
tope_pasada() {  # tope_pasada <n> [VAR=valor ...]; sin espera entre retomas
  ret_pasada "$1" DEVKIT_WATCH_RETOMAR_ESPERA=0 DEVKIT_TASK_BLOCK_BIN="$RET/task-block" \
    DEVKIT_RUN_BIN="$RET/devkit-run-rc" "${@:2}"
}
tope_cuenta() { cat "$RET/run/retomas.local" 2>/dev/null; }
tope_bloqueos() { cat "$RET/bloqueos" 2>/dev/null | grep -c '^DEVKIT-61 '; }
UNA=$'DEVKIT-61\t1'
DOS=$'DEVKIT-61\t2'

tope_limpiar
tope_pasada 1
check_igual "tope: la primera retoma queda contada" "$RETOMA|$UNA" "$RET_OUT|$(tope_cuenta)"
tope_pasada 2
check_igual "tope: la segunda también" "$RETOMA|$DOS" "$RET_OUT|$(tope_cuenta)"
check_log "tope: watch.log dice qué retoma va" 'cola-2: retoma 2 de 2 de DEVKIT-61'
echo '2026-01-01T00:00:00+00:00 task-start-3 lanzando (origen=bucle) modelo=m esfuerzo=e ronda=1: "/task-start DEVKIT-61" log=/run/devkit/task-start-3.log' \
  >>"$RET/run/watch.log"
tope_pasada 3
check_igual "tope: con dos retomas no lanza la tercera" "|1" "$RET_OUT|$(tope_bloqueos)"
check_igual "tope: el motivo dice cuántas retomas, con el formato y el log del último" si \
  "$(grep -q '^DEVKIT-61 Qué intenté: retomar la card 2 veces .*/run/devkit/task-start-3\.log\. Qué necesito: ' "$RET/bloqueos" && echo si || echo no)"
check_log "tope: deja la ALARMA" 'ALARMA: cola-3: DEVKIT-61 sigue varada tras 2 retomas; bloqueada'
check_igual "tope: bloqueada, se olvida la cuenta" "" "$(tope_cuenta)"
tope_pasada 4
check_igual "tope: devuelta a En progreso, empieza de cero" "$RETOMA|$UNA" "$RET_OUT|$(tope_cuenta)"

tope_limpiar
printf '%s\n' "$DOS" >"$RET/run/retomas.local"
ret_pasada 1 DEVKIT_TASK_BLOCK_BIN="$RET/task-block"
check_igual "tope: con el tope, tampoco bloquea antes de la espera" "|0" "$RET_OUT|$(tope_bloqueos)"
ret_envejecer 600; ret_pasada 2 DEVKIT_TASK_BLOCK_BIN="$RET/task-block"
check_igual "tope: vencida la espera, bloquea" "|1" "$RET_OUT|$(tope_bloqueos)"
check_igual "tope: sin log en watch.log, el motivo remite a costos.log" si \
  "$(grep -q "busca la línea en $RET/costos.log" "$RET/bloqueos" && echo si || echo no)"

tope_limpiar
tope_pasada 1 DEVKIT_WATCH_RETOMAR_INTENTOS=1
tope_pasada 2 DEVKIT_WATCH_RETOMAR_INTENTOS=1
check_igual "tope: DEVKIT_WATCH_RETOMAR_INTENTOS=1 bloquea en la segunda" "|1" "$RET_OUT|$(tope_bloqueos)"
tope_limpiar
printf '%s\n' "$UNA" >"$RET/run/retomas.local"
tope_pasada 1 DEVKIT_WATCH_RETOMAR_INTENTOS=dos
check_igual "tope: con un tope no numérico rigen 2" "$RETOMA|0" "$RET_OUT|$(tope_bloqueos)"
check_log "tope: y avisa que lo ignora" \
  "DEVKIT_WATCH_RETOMAR_INTENTOS='dos' no es un número entero; se ignora y rigen 2"

for tope_rc in 65 69 71; do
  tope_limpiar
  echo "$tope_rc" >"$RET/run-rc"
  tope_pasada 1; tope_pasada 2; tope_pasada 3
  check_igual "tope: salida $tope_rc no cuenta, sigue retomando sin bloquear" "$RETOMA||0" \
    "$RET_OUT|$(tope_cuenta)|$(tope_bloqueos)"
done
tope_limpiar
echo 70 >"$RET/run-rc"; tope_pasada 1
check_igual "tope: otra salida de error sí cuenta" "$UNA" "$(tope_cuenta)"

# Reinicio: la cuenta va en su sitio por defecto y RUN_DIR (tmpfs) se vacía.
tope_limpiar
echo '*.local' >>"$RET/ws/.git/info/exclude"
tope_defecto=(DEVKIT_WATCH_RETOMAS_FILE=)
tope_pasada 1 "${tope_defecto[@]}"
rm -rf "${RET:?}/run"; mkdir -p "$RET/run"
check_igual "tope: la cuenta vive en .devkit/retomas.local" "$UNA" "$(cat "$RET/ws/.devkit/retomas.local")"
check_igual "tope: y no ensucia el workspace" "" "$(git -C "$RET/ws" status --porcelain --untracked-files=all)"
tope_pasada 2 "${tope_defecto[@]}"
check_igual "tope: tras el reinicio conserva la retoma anterior" "$RETOMA|$DOS" \
  "$RET_OUT|$(cat "$RET/ws/.devkit/retomas.local")"
rm -rf "${RET:?}/run"; mkdir -p "$RET/run"
tope_pasada 3 "${tope_defecto[@]}"
check_igual "tope: y tras otro reinicio bloquea" "|1" "$RET_OUT|$(tope_bloqueos)"
check_igual "tope: el .gitignore del repo deja fuera la cuenta y su temporal" 2 \
  "$(git -C "$HERE/../.." -c core.excludesFile=/dev/null check-ignore --no-index \
    .devkit/retomas.local .devkit/retomas.local.tmp.local | grep -c retomas)"

for tope_caso in Bloqueada Lista "Revisión automática" con-PR; do
  tope_limpiar
  tope_pasada 1
  if [ "$tope_caso" = con-PR ]; then
    printf '[%s]\n' "$(var_card DEVKIT-61 "En progreso" Tarea claude https://github.com/o/r/pull/7)"
  else
    printf '[%s]\n' "$(var_card DEVKIT-61 "$tope_caso" Tarea claude)"
  fi >"$RET/activas.json"
  tope_pasada 2
  check_igual "tope: la pregunta ya no la nombra ($tope_caso), se olvida la cuenta" "" "$(tope_cuenta)"
done

# Con la card Bloqueada la cola ofrece otra: también ahí se olvida.
tope_limpiar
printf '%s\n' "$DOS" >"$RET/run/retomas.local"
echo DEVKIT-90 >"$RET/cola"
tope_pasada 1
check_igual "tope: la cola ofrece otra card, se olvida la cuenta" "bucle task-start DEVKIT-90|" \
  "$RET_OUT|$(tope_cuenta)"

tope_limpiar
printf '%s\n' "$UNA" >"$RET/run/retomas.local"
exec 9>"$RET/run/skill.lock"; flock 9
tope_pasada 1
exec 9>&-
check_igual "tope: con la card ocupada conserva la cuenta" "|$UNA" "$RET_OUT|$(tope_cuenta)"
echo pausa >"$RET/run/modo"; tope_pasada 2; rm "$RET/run/modo"
check_igual "tope: en pausa conserva la cuenta" "$UNA" "$(tope_cuenta)"
: >"$RET/cola"; : >"$RET/notion-falla"; tope_pasada 3
check_igual "tope: si la pregunta falla conserva la cuenta" "$UNA" "$(tope_cuenta)"

tope_limpiar
printf '%s\n' "$DOS" >"$RET/run/retomas.local"
: >"$RET/block-falla"; tope_pasada 1
check_igual "tope: si task-block falla conserva la cuenta" "|$DOS" "$RET_OUT|$(tope_cuenta)"
check_log "tope: y deja la ALARMA del fallo" 'sigue varada tras 2 retomas y task-block.sh falló'
tope_pasada 2
check_igual "tope: lo reintenta en la pasada siguiente" "|2" "$RET_OUT|$(tope_bloqueos)"
rm "$RET/block-falla"; tope_pasada 3
check_igual "tope: cuando task-block responde, olvida la cuenta" "|3|" \
  "$RET_OUT|$(tope_bloqueos)|$(tope_cuenta)"

tope_limpiar
printf '%s\n' "$DOS" >"$RET/run/retomas.local"
: >"$RET/ocupado"; tope_pasada 1
check_igual "tope: con otro agente vivo no bloquea" 0 "$(tope_bloqueos)"

tope_limpiar
tope_pasada 1 DEVKIT_WATCH_RETOMAS_FILE="$RET/notion.sh/retomas.local"
check_igual "tope: si no puede anotar la retoma, no lanza" "" "$RET_OUT"
check_log "tope: y lo dice" 'no se pudo anotar la retoma de DEVKIT-61'

# --- Aprobado sin auto-merge (DEVKIT-274) -----------------------------------
# El PR ya está revisado y documentado en su head, así que no lanza nada: lo
# único que puede decir el bucle es que nadie lo va a mergear. `gh` es un
# doble que responde `$SAM/pr.json` al `pr view` de `procesar_pr`.
SAM=$(mktemp -d -p "$TMP")
mkdir -p "$SAM/bin"
cat >"$SAM/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") printf '%s\n' "$*" >>"$SAM/gh-calls"; cat "$SAM/pr.json" ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$SAM/bin/gh"
: >"$SAM/watch.log"
: >"$SAM/gh-calls"

sam_pr() {  # sam_pr <head> [filtro jq sobre el PR aprobado sin auto-merge]
  printf '{"headRefOid":"%s","isDraft":false,"mergeable":"MERGEABLE","reviewDecision":"APPROVED","autoMergeRequest":null,"mergeStateStatus":"CLEAN","body":"","reviews":[%s],"comments":[%s]}' \
    "$1" "$(rev T01 "$1" OK)" "$(comment "$BOT" T02 "<!-- devkit-doc sha=$1 -->")" \
    | jq -c "${2:-.}" >"$SAM/pr.json"
}
sam_pasada() {
  SAM="$SAM" PATH="$SAM/bin:$PATH" DEVKIT_RUN_DIR="$SAM/run" DEVKIT_WS="$SAM" \
  DEVKIT_COLA_BIN=true \
    bash "$WATCH" --procesar-pr 55 https://github.com/o/r/pull/55 "DEVKIT-9 algo" "" \
    >>"$SAM/watch.log" 2>&1
}
sam_avisos() { grep -c 'aprobado y mergeable sin auto-merge' "$SAM/watch.log"; }
sam_marca() { [ -e "$SAM/run/sin-automerge/55" ] && echo si || echo no; }

sam_pr a1b2c3d; sam_pasada; sam_pasada
OUT="$SAM/watch.log"
check_log "sin auto-merge: avisa con el comando para el humano" \
  'PR #55 \(DEVKIT-9\) aprobado y mergeable sin auto-merge: corre `gh pr merge 55 --auto --squash` o usa el botón del PR'
check_igual "sin auto-merge: una sola vez por head, y marca para --estado" "1 si" \
  "$(sam_avisos) $(sam_marca)"
check_igual "sin auto-merge: sin consultas nuevas a GitHub (una por pasada)" 2 \
  "$(wc -l <"$SAM/gh-calls" | tr -d ' ')"
check_igual "sin auto-merge: los campos salen del mismo gh pr view" 2 \
  "$(grep -c 'autoMergeRequest,reviewDecision,mergeStateStatus' "$SAM/gh-calls")"

sam_pr a1b2c3d '.mergeStateStatus = "UNKNOWN"'; sam_pasada
check_igual "sin auto-merge: con UNKNOWN la marca queda como estaba" "1 si" \
  "$(sam_avisos) $(sam_marca)"
sam_pr a1b2c3d '.autoMergeRequest = {enabledAt: "T03"}'; sam_pasada
check_igual "sin auto-merge: activado a mano, se borra la marca" "1 no" \
  "$(sam_avisos) $(sam_marca)"
sam_pr e4f5a6b; sam_pasada
check_igual "sin auto-merge: un head nuevo vuelve a avisar una vez" "2 si" \
  "$(sam_avisos) $(sam_marca)"

for sam_caso in '.reviewDecision = "REVIEW_REQUIRED"' '.mergeStateStatus = "BLOCKED"' \
  '.mergeStateStatus = "DIRTY"' '.isDraft = true'; do
  sam_pr e4f5a6b; sam_pasada
  sam_pr e4f5a6b "$sam_caso"; sam_pasada
  check_igual "sin auto-merge: no aplica con $sam_caso" no "$(sam_marca)"
done
check_igual "sin auto-merge: ninguno de esos casos repite el aviso" 2 "$(sam_avisos)"

# Sin revisión obligatoria, GitHub deja reviewDecision vacío: cuenta el approve.
rm -rf "$SAM/run"; : >"$SAM/watch.log"
sam_pr a1b2c3d '.reviewDecision = "" | .reviews += [{author: {login: "humano"}, state: "APPROVED", body: "", submittedAt: "T00"}]'
sam_pasada
check_igual "sin auto-merge: sin revisión obligatoria, cuenta el approve humano" "1 si" \
  "$(sam_avisos) $(sam_marca)"

# --- La Clave en el título y los PRs sin Clave (DEVKIT-273) ------------------
clave_titulo() { bash "$WATCH" --key-of "$1" DEVKIT || echo "nada"; }
check_igual "clave: título de task-submit" DEVKIT-257 "$(clave_titulo "DEVKIT-257 fijar VERSION")"
for tipo in feat fix chore; do
  check_igual "clave: $tipo(CLAVE):" DEVKIT-257 "$(clave_titulo "$tipo(DEVKIT-257): fijar VERSION")"
done
check_igual "clave: chore(DEVKIT-0) no da nada" nada "$(clave_titulo "chore(DEVKIT-0): algo")"
check_igual "clave: DEVKIT-0 no da nada" nada "$(clave_titulo "DEVKIT-0 declarar apt: jq")"
check_igual "clave: otro proyecto no cuenta" nada "$(clave_titulo "chore(OTRO-3): algo")"
check_igual "clave: otro tipo no cuenta" nada "$(clave_titulo "docs(DEVKIT-3): algo")"
check_igual "clave: sin los dos puntos no cuenta" nada "$(clave_titulo "chore(DEVKIT-3) algo")"
check_igual "clave: citada a mitad del título no cuenta" nada "$(clave_titulo "arreglo de DEVKIT-3")"

SC=$(mktemp -d -p "$TMP")
mkdir -p "$SC/run" "$SC/bin" "$SC/ws/.git" "$SC/ws/.devkit"
printf 'project = "DEVKIT"\n' >"$SC/ws/.devkit/devkit.toml"
cat >"$SC/bin/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list")
    [ ! -f "$SC_DIR/falla" ] || exit 1
    case "$*" in *"--state open"*) cat "$SC_DIR/abiertos" ;; esac ;;
  "api user") echo bot ;;
  *) exit 1 ;;
esac
FIN
cat >"$SC/doble" <<'FIN'
#!/usr/bin/env bash
case "$1" in epicas-abiertas) echo '[]' ;; esac
exit 0
FIN
chmod +x "$SC/bin/gh" "$SC/doble"
sc_pr() {  # sc_pr <num> <título> [draft]
  printf '%s\thttps://github.com/o/r/pull/%s\t%s\t%s\n' "$1" "$1" "$2" "${3:-false}"
}
sc_pasada() {  # sc_pasada <veces>; acumula en $SC/watch.log
  SC_DIR="$SC" GH_TOKEN=x PATH="$SC/bin:$PATH" DEVKIT_WATCH_BOT=bot \
    DEVKIT_NOTION_BIN="$SC/doble" DEVKIT_RUN_BIN="$SC/doble" DEVKIT_COLA_BIN="$SC/doble" \
    DEVKIT_RUN_DIR="$SC/run" DEVKIT_WS="$SC/ws" \
    bash "$WATCH" --pasada-n "$1" >>"$SC/watch.log" 2>&1
}
sc_avisos() { grep -c "PR #$1 sin Clave reconocible en el título; el bucle no lo toca: " "$SC/watch.log"; }
sc_salidas() { grep -c "PR #$1 deja de estar sin Clave: " "$SC/watch.log"; }
OUT="$SC/watch.log"

{ sc_pr 162 "fijar VERSION 1.2.0"; sc_pr 163 "borrador sin clave" true; sc_pr 164 "chore(DEVKIT-0): algo"; } >"$SC/abiertos"
sc_pasada 3
check_log "sin Clave: avisa con el número y el título" \
  'PR #162 sin Clave reconocible en el título; el bucle no lo toca: fijar VERSION 1\.2\.0'
check_igual "sin Clave: una sola línea en tres pasadas" 1 "$(sc_avisos 162)"
check_igual "sin Clave: el draft y la -0 no avisan" "0 0" "$(sc_avisos 163) $(sc_avisos 164)"

: >"$SC/falla"
sc_pasada 1
rm "$SC/falla"
sc_pasada 1
check_igual "sin Clave: si gh falla no repite el aviso" "1 0" "$(sc_avisos 162) $(sc_salidas 162)"

sc_pr 162 "fijar VERSION 1.2.0" true >"$SC/abiertos"
sc_pasada 2
check_igual "sin Clave: al pasar a draft lo da por resuelto, una vez" 1 "$(sc_salidas 162)"
sc_pr 162 "fijar VERSION 1.2.0" >"$SC/abiertos"
sc_pasada 2
check_igual "sin Clave: al dejar de ser draft avisa de nuevo" 2 "$(sc_avisos 162)"

sc_pr 162 "chore(DEVKIT-257): fijar VERSION 1.2.0" >"$SC/abiertos"
sc_pasada 2
check_log "sin Clave: renombrado, lo da por resuelto" \
  'PR #162 deja de estar sin Clave: el título ya trae la Clave DEVKIT-257'
check_igual "sin Clave: la salida se escribe una vez" 2 "$(sc_salidas 162)"

sc_pr 165 "otro sin clave" >"$SC/abiertos"
sc_pasada 1
: >"$SC/abiertos"
sc_pasada 2
check_log "sin Clave: cerrado o mergeado, lo da por resuelto" \
  'PR #165 deja de estar sin Clave: ya no está abierto'
check_igual "sin Clave: cerrado, una sola salida" 1 "$(sc_salidas 165)"

# --- Opción desconocida (DEVKIT-557) ----------------------------------------
# Caja propia y siempre bajo timeout: un workspace vacío, sin `.git` ni
# devkit.toml, y sin GH_TOKEN. Si el bucle llega a arrancar, no consulta
# GitHub, Notion ni la cola, y el caso falla en vez de colgar la suite.
OPC=$(mktemp -d -p "$TMP")
mkdir "$OPC/ws"
opc_rechaza() {  # opc_rechaza <nombre> <workspace> <opción>
  local rc
  env -u GH_TOKEN DEVKIT_WS="$2" DEVKIT_RUN_DIR="$OPC/run" \
    timeout "$TOPE_ESPERA" bash "$WATCH" "$3" >"$OPC/out" 2>"$OPC/err"
  rc=$?
  check_igual "$1: sale con 64" 64 "$rc"
  check_igual "$1: la nombra en stderr" "watch.sh: opción desconocida: $3" "$(cat "$OPC/err")"
  check_igual "$1: no arranca el bucle" "" "$(cat "$OPC/out")"
}
opc_rechaza "opción desconocida" "$OPC/ws" --no-existe
opc_rechaza "opción desconocida sin workspace" "$OPC/no-hay" --no-existe
opc_rechaza "argumento sin guiones" "$OPC/ws" cualquiercosa
check_igual "opción desconocida: no crea RUN_DIR" no "$([ -e "$OPC/run" ] && echo si || echo no)"

# Sin argumentos el bucle arranca. `timeout` abre un grupo de procesos con su
# PID y le reenvía la señal, así que el grupo vacío prueba que no quedó vivo
# ni el vigilante de modo alto.
opc_grupo_vacio() {  # opc_grupo_vacio <pgid>
  ps -e -o pgid=,stat= | awk -v g="$1" '$1 == g && $2 !~ /^Z/ { v = 1 } END { exit v }'
}
env -u GH_TOKEN DEVKIT_WS="$OPC/ws" DEVKIT_RUN_DIR="$OPC/run" \
  timeout $((TOPE_ESPERA * 2)) bash "$WATCH" >"$OPC/out" 2>&1 &
OPC_PID=$!
esperar grep -q 'vigilancia iniciada' "$OPC/out"
check_igual "sin argumentos: arranca el bucle" 0 "$?"
kill "$OPC_PID" 2>/dev/null
wait "$OPC_PID" 2>/dev/null
esperar opc_grupo_vacio "$OPC_PID"
check_igual "sin argumentos: al detenerlo no queda ningún proceso" 0 "$?"

exit $fail
