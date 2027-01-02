#!/usr/bin/env bash
# Entrega para revisión el trabajo de una card en progreso (DEVKIT-91): de los
# 9 pasos de la skill task-submit, ocho eran bash que un agente ejecutaba uno
# por uno (verificar, comitear, abrir el PR, activar auto-merge, tocar
# Notion, comentar, avisar al bucle). Este script los hace todos en segundos;
# a la skill le queda solo redactar el cuerpo del PR, que es lo único que
# necesita criterio.
#
# Uso:
#   task-submit.sh [Clave] --mensaje "<tipo>(<Clave>): <resumen>"
#
# Sin Clave, la deduce de la rama actual (`feat/DEVKIT-3-...` -> `DEVKIT-3`).
# `--mensaje` es obligatorio: el mensaje del commit de lo pendiente, en
# Conventional Commits con la Clave como ámbito (lo redacta la skill, no este
# script).
#
# Pasos, en orden, deteniéndose con salida 1 y el error en el primero que
# falle (un CI en rojo sale con 2, ver el paso 8):
#   1. Localiza la card por Notion y verifica que está `En progreso`.
#   2. Nada que entregar (DEVKIT-217): si la rama no tiene commits sobre
#      `origin/main` ni cambios sin comitear, sale con 1 sin correr
#      verificaciones ni tocar Notion. El caso real: una card se bloqueó
#      antes de escribir una línea, el humano la devolvió a `En progreso` y
#      se lanzó `task-submit` igual; el fallo llegaba tarde y confuso, en
#      "falta pr-body.md".
#   3. Verificación local (DEVKIT-448): la decide el proyecto, no el núcleo.
#      Si existe `.devkit/verify.sh`, lo ejecuta con bash desde la raíz del
#      workspace bajo un timeout obligatorio (DEVKIT-449, `verify-run.sh`:
#      el proyecto declara `verify_timeout` en devkit.toml y el template
#      impone un tope). Una salida distinta de cero, o vencer el timeout,
#      detiene la entrega antes de comitear, con un mensaje distinto para
#      cada caso. Si no existe, no verifica nada del proyecto y lo dice en su
#      salida. El script es código del proyecto: se revisa en el diff del PR y
#      `dk --declarar` no lo toca.
#   4. Comitea lo pendiente con `--mensaje`.
#   5. Pregunta a `ci-pr.sh hay` si el repo tiene CI de pull request
#      (DEVKIT-506). Si la tiene y la rama ya tenía un PR listo, lo devuelve a
#      borrador (`gh pr ready --undo`) antes de subir, para que el bucle no
#      revise un head que CI todavía no verificó.
#   6. Sube la rama.
#   7. Lee `.devkit/pr-body.md` (las secciones `## Qué cambia`, `## Cómo
#      probarlo` y `## Cambios requeridos`, que escribió la skill), le agrega
#      `## Card` con la URL de la card en Notion y la línea "Implementado con
#      ..." (DEVKIT-58, de `DEVKIT_MODEL`/`DEVKIT_EFFORT`, las que exporta
#      `devkit-run` al `claude -p` que lanzó esta sesión). Si el diff contra
#      `origin/main` supera 300 líneas, agrega el aviso "Diff grande: N
#      líneas" (DEVKIT-94): no bloquea, solo lo anota para quien revisa. Sin
#      CI, `## Card` cierra con `Entrega: verificación local <n> s, sin CI de
#      PR` (DEVKIT-509). Crea el PR si no existe uno para la rama (en borrador
#      si hay CI), o actualiza su cuerpo si ya existe.
#   8. Solo con CI: espera los checks del head recién subido con `ci-pr.sh
#      esperar`, en esta misma llamada, y solo en verde marca el PR listo (`gh
#      pr ready`). Antes de marcarlo, reescribe el cuerpo con la línea
#      `Entrega: verificación local <n> s, espera de CI <m> s` al final de
#      `## Card` (DEVKIT-509); si esa escritura falla, lo avisa y sigue: es una
#      medida, no parte de la entrega. Si la espera no sale con 0, el PR sigue
#      en borrador, la card sigue `En progreso` y `.devkit/pr-body.md` se
#      conserva. Con un check en rojo (la espera sale con 1) termina con salida
#      2 (DEVKIT-507): la espera ya imprimió cada check fallido con su enlace y
#      el `gh run view <id> --log-failed` para leer su log; se corrige y se
#      repite el mismo comando, que reutiliza el PR. Cualquier otro fallo de la
#      espera sale con 1. Sin CI no hay borrador ni espera, y lo dice en su
#      salida.
#      El tope de la espera (DEVKIT-508) es `DEVKIT_CI_TIMEOUT` (1200 s),
#      acotado a lo que queda de la única llamada de Bash de la skill (2100 s)
#      menos lo ya gastado y un margen de 60 s; lo dice en su salida. Si CI no
#      responde dentro de ese tope (la espera sale con 124), o no queda tiempo
#      para esperar, bloquea la card con task-block.sh, deja el PR en borrador
#      y sale con 1: una entrega en borrador nunca queda sin aviso.
#   9. Si el PR ya existía y tiene un marcador devkit-block, publica
#      devkit-resume para levantarlo (DEVKIT-288).
#  10. Activa auto-merge (`gh pr merge --auto --squash`). GitHub lo rechaza
#      sobre un borrador, por eso va después del paso 8. Si falla, reintenta
#      tres veces con esperas de 2, 4 y 8 s (DEVKIT-274). Si sigue fallando,
#      comenta en la card y en el PR el stderr de `gh` tal cual y sigue: el PR
#      existe y es revisable, así que no bloquea.
#  11. `PR` y `Estado=Revisión automática` en la card.
#  12. Comenta en la card las dos primeras líneas de "Qué cambia" y la línea
#      "Entrega: ..." (DEVKIT-509).
#  13. `touch /run/devkit/poke`, para que `watch.sh` no espere el resto del
#      intervalo antes de lanzar `pr-review`.
#  14. Borra `.devkit/pr-body.md` (vive fuera de git, en `.gitignore`).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
RUN_DIR="${DEVKIT_RUN_DIR:-/run/devkit}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH="${DEVKIT_GH_BIN:-gh}"
VERIFY_SCRIPT=.devkit/verify.sh
VERIFY_RUN="$HERE/verify-run.sh"
PR_BODY_FILE="$WS/.devkit/pr-body.md"

err() { printf 'task-submit: %s\n' "$*" >&2; }

# bloquear_sin_ci <qué pasó> <qué necesito> (DEVKIT-508): sin respuesta de CI
# nadie más retoma un PR en borrador, así que la card pasa a Bloqueada.
bloquear_sin_ci() {
  if "$HERE/task-block.sh" "$clave" "Qué intenté: entregar $clave; $pr_url quedó en borrador porque $1. Qué necesito: $2; luego mueve la card a En progreso y relanza con dk task-start $clave"; then
    err "CI no respondió: $1. $pr_url sigue en borrador; card bloqueada, no reintentes"
  else
    err "CI no respondió: $1. $pr_url sigue en borrador y no pude bloquear la card"
  fi
  exit 1
}

mensaje="" clave_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --mensaje)
      if [ $# -lt 2 ]; then
        echo 'uso: task-submit.sh [Clave] --mensaje "<tipo>(<Clave>): <resumen>"' >&2
        exit 64
      fi
      mensaje="$2"; shift 2 ;;
    *)
      clave_arg="$1"; shift ;;
  esac
done
if [ -z "$mensaje" ]; then
  echo 'uso: task-submit.sh [Clave] --mensaje "<tipo>(<Clave>): <resumen>"' >&2
  exit 64
fi

rama=$(git -C "$WS" rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ -z "$rama" ]; then
  err "no pude leer la rama actual en $WS"
  exit 1
fi
clave="${clave_arg:-$(printf '%s' "$rama" | grep -oE '[A-Z][A-Z0-9]+-[0-9]+' | head -1)}"
if [ -z "$clave" ]; then
  err "no pude deducir la Clave de la rama $rama; pásala como primer argumento"
  exit 1
fi
if [ "$rama" = main ] || ! printf '%s' "$rama" | grep -qE "^(feat|fix|chore)/${clave}-"; then
  err "la rama $rama no es una rama de card válida para $clave (se espera feat/, fix/ o chore/ con /$clave- en el nombre)"
  exit 1
fi

# --- 1. La card, En progreso ------------------------------------------------
card=$("$NOTION" card "$clave") || { err "no pude leer $clave en Notion"; exit 1; }
id=$(jq -r .id <<<"$card")
card_url=$(jq -r .url <<<"$card")
titulo=$(jq -r '.titulo // ""' <<<"$card")
estado=$(jq -r '.estado // ""' <<<"$card")
if [ "$estado" != "En progreso" ]; then
  err "$clave no está En progreso (está ${estado:-vacío}); no se puede entregar"
  exit 1
fi

# --- 2. Nada que entregar (DEVKIT-217) --------------------------------------
# Cero commits sobre origin/main (no main local: en el contenedor puede estar
# atrás) y árbol limpio. Antes esto llegaba hasta "falta pr-body.md" o, si
# existiera, hasta un push que no sube nada y un gh pr create sin diff: el
# mensaje apuntaba al síntoma, no a la causa.
if [ "$(git -C "$WS" rev-list --count origin/main..HEAD 2>/dev/null)" = "0" ] \
  && [ -z "$(git -C "$WS" status --porcelain 2>/dev/null)" ]; then
  err "$clave: la rama $rama no tiene commits ni cambios; no hay nada que entregar. La card sigue En progreso. Para implementarla: dk task-start $clave (reanuda sobre la rama)."
  exit 1
fi

# --- 3. Verificación local (DEVKIT-448) --------------------------------------
# Qué se verifica dentro del contenedor, y qué se deja a GitHub Actions, lo
# decide cada proyecto con un script en su repo. Una ruta fija, no una clave de
# devkit.toml: se revisa en el diff del PR y no hay discusión sobre si se lee
# del checkout vivo o de origin/<rama> (DEVKIT-270, DEVKIT-182).
#
# Bajo timeout obligatorio (DEVKIT-449): verify-run.sh impone el límite que
# declara el proyecto (`verify_timeout`, con el tope del template) y distingue
# un timeout de una verificación que falló; su mensaje ya sale por stderr.
verif_inicio=$SECONDS
if ! DEVKIT_WS="$WS" "$VERIFY_RUN"; then
  err "entrega detenida: la verificación local no pasó (el motivo, arriba); no se comitea ni se sube nada"
  exit 1
fi
verif_seg=$((SECONDS - verif_inicio))

# El cuerpo del PR, antes de comitear y subir nada: si falta o le faltan
# secciones, mejor fallar aquí que dejar la rama subida sin PR (H7).
if [ ! -f "$PR_BODY_FILE" ]; then
  err "falta $PR_BODY_FILE; escribe primero las secciones Qué cambia, Cómo probarlo y Cambios requeridos"
  exit 1
fi
for encabezado in "## Qué cambia" "## Cómo probarlo" "## Cambios requeridos"; do
  grep -qF "$encabezado" "$PR_BODY_FILE" || {
    err "$PR_BODY_FILE no tiene la sección \"$encabezado\""
    exit 1
  }
done

# --- 4. Commit ----------------------------------------------------------------
if [ -n "$(git -C "$WS" status --porcelain 2>/dev/null)" ]; then
  # `git add -A -- . ':!.devkit/pr-body.md'` (la forma obvia de excluirlo)
  # falla con git 2.47: negar un pathspec que además está en .gitignore hace
  # que `git add` reporte el archivo como ignorado y salga con 1, aunque la
  # exclusión sí se aplique. Se evita ese caso agregando todo y desagregando
  # el archivo después: funciona igual si el .gitignore de un proyecto viejo
  # todavía no tiene la regla (queda sin comitear, sin más).
  git -C "$WS" add -A -- . || { err "git add falló"; exit 1; }
  git -C "$WS" reset -q -- .devkit/pr-body.md 2>/dev/null
  git -C "$WS" commit -q -m "$mensaje" || { err "git commit falló"; exit 1; }
fi

# --- 5. CI de pull request: el PR, en borrador antes de subir (DEVKIT-506) ----
# Después del commit, para que `hay` vea un workflow que llega en esta entrega.
DEVKIT_WS="$WS" "$HERE/ci-pr.sh" hay
case $? in
  0) con_ci=1 ;;
  1) con_ci=0; echo "task-submit: el repo no tiene CI de pull request; entrego sin borrador ni espera" ;;
  *) err "ci-pr.sh hay falló; no sé si el repo tiene CI de pull request"; exit 1 ;;
esac

pr_existente=$(cd "$WS" && "$GH" pr view "$rama" --json url,number,comments,isDraft 2>/dev/null)
if [ -n "$pr_existente" ]; then
  pr_url=$(jq -r .url <<<"$pr_existente")
  pr_num=$(jq -r .number <<<"$pr_existente")
  # Antes del push: con el PR listo, watch.sh vería el head nuevo sin verificar.
  if [ "$con_ci" = 1 ] && [ "$(jq -r .isDraft <<<"$pr_existente")" != true ]; then
    if ! (cd "$WS" && "$GH" pr ready "$pr_num" --undo) >/dev/null; then
      err "gh pr ready --undo falló sobre $pr_url; no subo nada"
      exit 1
    fi
  fi
fi

# --- 6. Push ------------------------------------------------------------------
push_err=$(mktemp)
if ! git -C "$WS" push -q origin "HEAD:$rama" 2>"$push_err"; then
  if grep -qi 'workflow.*scope' "$push_err"; then
    err "push rechazado por falta del scope workflow; card bloqueada, no reintentes"
    cat "$push_err" >&2
    rm -f "$push_err"
    # DEVKIT-184: además de bloquear, task-block.sh deja un hallazgo en
    # DEVKIT -el scope del token es un problema del template, no de este
    # proyecto (ejemplo real: DEVKIT-180).
    DEVKIT_HALLAZGO_TITULO="Token del bot sin scope workflow" \
      "$HERE/task-block.sh" "$clave" "Qué intenté: push de la rama; GitHub lo rechazó porque el token del bot no tiene el scope workflow. Qué necesito: añade el scope workflow al token del bot, mueve la card $clave a En progreso y relanza con dk task-start $clave" \
      || err "$clave: push sin scope workflow, pero no pude bloquear la card"
    exit 1
  fi
  err "git push falló:"; cat "$push_err" >&2; rm -f "$push_err"
  exit 1
fi
rm -f "$push_err"

# --- 7. Cuerpo del PR y creación/actualización -------------------------------
# Diff grande (DEVKIT-94): un aviso, no un bloqueo. `--numstat` da líneas
# añadidas/borradas por archivo; un binario marca "-" en vez de un número,
# se cuenta como 0 en vez de romper la suma con `awk`.
diff_lineas=$(git -C "$WS" diff --numstat origin/main...HEAD 2>/dev/null \
  | awk '{a=$1; d=$2; if (a !~ /^[0-9]+$/) a=0; if (d !~ /^[0-9]+$/) d=0; suma+=a+d} END{print suma+0}')

cuerpo="$(cat "$PR_BODY_FILE")

## Card
$card_url

Implementado con ${DEVKIT_MODEL:-sin registrar}, esfuerzo ${DEVKIT_EFFORT:-sin registrar}"
if [ "$diff_lineas" -gt 300 ] 2>/dev/null; then
  # Después de "## Card", nunca antes: `task-document.sh` (`seccion`) corta
  # cada sección del cuerpo hasta el siguiente "## ", y este aviso no es
  # parte de "Cambios requeridos" (H2 del informe sobre el PR #68).
  cuerpo="$cuerpo

Diff grande: $diff_lineas líneas"
fi
# Cuánto ocupó la VM esta entrega (DEVKIT-509), al final de "## Card". Con CI
# la línea se completa tras la espera, y el cuerpo se reescribe entonces.
entrega="Entrega: verificación local $verif_seg s"
if [ "$con_ci" = 0 ]; then
  entrega="$entrega, sin CI de PR"
  cuerpo="$cuerpo

$entrega"
fi

if [ -n "$pr_existente" ]; then
  if ! printf '%s' "$cuerpo" | (cd "$WS" && "$GH" pr edit "$pr_num" --body-file -) >/dev/null; then
    err "gh pr edit falló sobre $pr_url"
    exit 1
  fi
else
  borrador=()
  [ "$con_ci" = 1 ] && borrador=(--draft)
  if ! pr_url=$(printf '%s' "$cuerpo" | (cd "$WS" && "$GH" pr create ${borrador[@]+"${borrador[@]}"} --base main --title "$clave $titulo" --head "$rama" --body-file -)); then
    err "gh pr create falló"
    exit 1
  fi
  pr_url=$(printf '%s' "$pr_url" | tail -1)
fi

# --- 8. Esperar CI y marcar listo ---------------------------------------------
if [ "$con_ci" = 1 ]; then
  # DEVKIT-508: la skill corre este script en una sola llamada de Bash con
  # `timeout: 2100000` (BASH_MAX_TIMEOUT_MS). Si la espera se pasa de ahí, la
  # herramienta mata la llamada antes del bloqueo. SECONDS es lo ya gastado; el
  # margen cubre los pasos que siguen a la espera.
  presupuesto=${DEVKIT_SUBMIT_PRESUPUESTO:-2100}
  restante=$((presupuesto - SECONDS - ${DEVKIT_SUBMIT_MARGEN:-60}))
  tope=${DEVKIT_CI_TIMEOUT:-1200}
  [ "$restante" -ge "$tope" ] || tope=$restante
  if [ "$tope" -le 0 ]; then
    bloquear_sin_ci "no quedó tiempo para esperar a CI: la verificación local y los pasos previos gastaron $SECONDS s de los $presupuesto s de la llamada" \
      "revisa los checks del PR y acorta .devkit/verify.sh, que deja sin tiempo a la espera"
  fi
  # `ci-pr.sh esperar` aplica la gracia aparte del tope: también se recorta.
  gracia=${DEVKIT_CI_GRACIA:-180}
  [ "$tope" -ge "$gracia" ] || gracia=$tope
  echo "task-submit: espero los checks de CI con un tope de $tope s (quedan $restante s para esperar de los $presupuesto s de la llamada)"
  # La salida de la espera (un check por línea) pasa tal cual: es el motivo. El
  # `timeout` de afuera corta un `gh` colgado, que ci-pr.sh no puede medir.
  espera_err=$(mktemp)
  espera_inicio=$SECONDS
  espera_out=$(DEVKIT_WS="$WS" DEVKIT_GH_BIN="$GH" DEVKIT_CI_TIMEOUT="$tope" \
    DEVKIT_CI_GRACIA="$gracia" \
    timeout --kill-after=5 $((tope + ${DEVKIT_SUBMIT_CORTE:-30})) \
    "$HERE/ci-pr.sh" esperar "$pr_url" "$(git -C "$WS" rev-parse HEAD)" 2>"$espera_err")
  espera_rc=$?
  espera_seg=$((SECONDS - espera_inicio))
  [ -z "$espera_out" ] || printf '%s\n' "$espera_out"
  cat "$espera_err" >&2
  detalle=$(sed -n 's/^ci-pr\.sh: //p' "$espera_err" | tail -1)
  rm -f "$espera_err"
  # 137: el `timeout` de afuera tuvo que usar SIGKILL.
  if [ "$espera_rc" -eq 124 ] || [ "$espera_rc" -eq 137 ]; then
    pendientes=$(printf '%s\n' "$espera_out" | sed -n 's/^\(.*\): pending .*/\1/p' | paste -sd, - | sed 's/,/, /g')
    if [ -n "$pendientes" ]; then
      bloquear_sin_ci "tras $tope s seguían pendientes los checks: $pendientes" \
        "revisa en el PR por qué no terminan (Actions lento o caído, o un job colgado)"
    fi
    # Cortada por fuera o con `gh` sin responder, no se sabe si CI corrió.
    case "$detalle" in
      "" | "gh "*)
        bloquear_sin_ci "la espera se cortó sin respuesta de GitHub y no se sabe el estado de los checks (${detalle:+$detalle; }tope de la espera: $tope s)" \
          "revisa en el PR el estado de los checks y que GitHub responda" ;;
    esac
    # Sin checks corta la gracia, antes que el tope: el detalle dice cuánto esperó.
    bloquear_sin_ci "CI no corrió ($detalle; tope de la espera: $tope s)" \
      "revisa por qué CI no corrió: un conflicto con main (GitHub no dispara pull_request si el PR no se puede mergear), Actions caído o el workflow deshabilitado"
  fi
  if [ "$espera_rc" -eq 1 ]; then
    err "CI en rojo: $pr_url sigue en borrador, $clave sigue En progreso y .devkit/pr-body.md se conserva. Lee el log de cada check fallido (arriba), corrige y repite el mismo comando"
    exit 2
  fi
  if [ "$espera_rc" -ne 0 ]; then
    err "CI no quedó en verde (ci-pr.sh esperar salió con $espera_rc): $pr_url sigue en borrador, $clave sigue En progreso y .devkit/pr-body.md se conserva"
    exit 1
  fi
  entrega="$entrega, espera de CI $espera_seg s"
  # Antes de marcarlo listo: quien revisa ya ve el cuerpo completo.
  if ! printf '%s\n\n%s' "$cuerpo" "$entrega" | (cd "$WS" && "$GH" pr edit "$pr_url" --body-file -) >/dev/null; then
    err "no pude agregar \"$entrega\" al cuerpo de $pr_url; sigo, queda en el comentario de la card"
  fi
  if ! (cd "$WS" && "$GH" pr ready "$pr_url") >/dev/null; then
    err "CI en verde, pero gh pr ready falló sobre $pr_url. Repite el mismo comando"
    exit 1
  fi
fi

# --- 9. Levantar un bloqueo anterior ------------------------------------------
# Entregar de nuevo levanta un bloqueo anterior (DEVKIT-288): sin este
# marcador, `decide` en watch.sh seguiría viendo el devkit-block y no revisaría
# el head nuevo hasta que alguien comentara en el PR.
if [ -n "$pr_existente" ]; then
  bloqueado=$(jq -r '
    def ultimo($re): [ .comments[]? | select((.body // "") | test($re)) | .createdAt ] | max // "";
    ultimo("<!-- devkit-block sha=[0-9a-f]+ -->") > ultimo("<!-- devkit-resume sha=[0-9a-f]+ -->")
  ' <<<"$pr_existente")
  if [ "$bloqueado" = true ]; then
    if ! (cd "$WS" && "$GH" pr comment "$pr_num" --body "<!-- devkit-resume sha=$(git rev-parse HEAD) -->
Entrega nueva de $clave sobre este PR: se levanta el bloqueo anterior y el ciclo sigue solo.") >/dev/null; then
      err "no pude publicar el marcador devkit-resume en $pr_url; el bucle seguiría viendo el bloqueo. Repite el mismo comando"
      exit 1
    fi
  fi
fi

# --- 10. Auto-merge -----------------------------------------------------------
# Recién creado o marcado listo, GitHub puede rechazarlo unos segundos
# (DEVKIT-274): se reintenta antes de avisar, y el aviso cita lo que dijo `gh`.
merge_err=$(mktemp)
activar_auto_merge() { (cd "$WS" && "$GH" pr merge --auto --squash "$pr_url") >/dev/null 2>"$merge_err"; }
if ! activar_auto_merge; then
  activado=0
  intentos=1
  for espera in ${DEVKIT_SUBMIT_MERGE_ESPERAS-2 4 8}; do
    sleep "$espera"
    intentos=$((intentos + 1))
    if activar_auto_merge; then activado=1; break; fi
  done
  if [ "$activado" = 0 ]; then
    salida_gh=$(cat "$merge_err")
    motivo="task-submit: no pude activar el auto-merge de $pr_url tras $intentos intentos. Respuesta de gh:
${salida_gh:-(gh no escribió nada en stderr)}"
    err "$motivo"
    "$NOTION" comentar "$id" "$motivo" || err "no pude comentar en la card el fallo del auto-merge"
    (cd "$WS" && "$GH" pr comment "$pr_url" --body "<!-- devkit-automerge sha=$(git rev-parse HEAD) -->
$motivo") >/dev/null || err "no pude comentar en $pr_url el fallo del auto-merge"
  fi
fi
rm -f "$merge_err"

# --- 11. Card: PR y Estado ----------------------------------------------------
"$NOTION" set "$id" "PR=$pr_url" "Estado=Revisión automática" \
  || { err "no pude actualizar PR/Estado de $clave en Notion"; exit 1; }

# --- 12. Comentario -----------------------------------------------------------
que_cambia=$(awk '
  $0 == "## Qué cambia" { activo=1; next }
  /^## / { activo=0 }
  activo && NF { print }
' "$PR_BODY_FILE" | head -2)
"$NOTION" comentar "$id" "$que_cambia
$entrega" || err "no pude comentar en $clave"

# --- 13. Poke -----------------------------------------------------------------
touch "$RUN_DIR/poke" 2>/dev/null || true

# --- 14. Limpieza -------------------------------------------------------------
rm -f "$PR_BODY_FILE"

echo "task-submit: $clave entregada, PR $pr_url, Revisión automática"
