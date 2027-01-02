#!/usr/bin/env bash
# Pasos 8 a 10 de `pr-review` en bash (DEVKIT-93): publicar el informe que
# escribió el agente, mover la card según el veredicto, pedir el review al
# humano cuando corresponde y borrar el worktree. Lo único que necesita
# criterio -leer el diff, juzgar la rúbrica, redactar el informe- ya quedó
# hecho antes de llamar a este script; de acá para abajo es mecánico.
#
# Uso:
#   review-publish.sh [--conservar] <número de PR> <archivo del informe>
#   review-publish.sh [--conservar] <número de PR> -
#
# <archivo> es el informe que escribió la skill en `.devkit/review-<N>.md`,
# con el formato de la rúbrica: el marcador `<!-- devkit-review sha=<head>
# verdict=<OK|CAMBIOS> -->` en la primera línea, la tabla de Criterios de
# aceptación, la lectura adversarial, el Veredicto y, si hay hallazgos, el
# bloque `<!-- devkit-findings -->`.
#
# `-` en vez de un archivo lee el informe de `stdin` (DEVKIT-125, revisión
# del PR 92, H2): el perfil restringido de pr-review no trae `Edit` ni
# `Write`, así que la skill no puede dejar el informe en
# `.devkit/review-<N>.md` antes de llamar a este script. Con `-`, el informe
# llega por un heredoc en el mismo comando de Bash y este script lo copia a
# un archivo temporal propio.
#
# Borra el informe al salir, publicación exitosa o no (DEVKIT-99): un residuo
# de ese informe en el workspace deja el árbol sucio y bloquea la siguiente
# card (`task-begin.sh` rechaza con árbol sucio antes de mirar Notion). Con
# `--conservar` lo deja -en `.devkit/review-<N>.md`, también cuando vino por
# `stdin`-, para depurar un informe que falló al publicarse.
#
# Criterios sin verificar (DEVKIT-471): cada fila de la tabla que no se
# comprobó dice por qué, y este script lo exige.
#   No verificado (humano)    nada del contenedor lo comprueba. No bloquea.
#   No verificado (permisos)  había un comando y el perfil lo rechazó. Nunca
#                             sale OK: el informe se publica como CAMBIOS y,
#                             si no queda nada más que corregir (ni `Falla`
#                             ni hallazgo alta o media), la card pasa a
#                             Bloqueada con task-block.sh. No va a task-fix:
#                             el perfil sale de los scripts instalados, no de
#                             la rama, así que el corrector no puede abrirlo
#                             y el ciclo se repetiría.
#
# Hallazgos abiertos (DEVKIT-499): un informe con un hallazgo `alta` o `media`
# en devkit-findings tampoco sale OK, haya o no criterios sin verificar; con
# hallazgos solo `baja`, sí. El Veredicto dice cuál de las dos reglas lo forzó.
#
# Criterio en `Falla` (DEVKIT-575, DEVKIT-604): un informe con alguna fila en
# `Falla` y sin hallazgo `alta` o `media` no se publica, sea OK o CAMBIOS; el
# script sale con 1 y cita las filas.
#
# Último paso, siempre: `touch /run/devkit/poke` (DEVKIT-108), para que
# watch.sh no espere el resto del intervalo antes de decidir sobre este PR
# otra vez (CAMBIOS -> task-fix, OK -> documentar). Con el bucle mismo
# (`--sync`) esto ya no hace falta -reacciona sin poke-, pero un pr-review
# que corre el humano a mano con `devkit-run` sí lo necesita.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="${DEVKIT_WS:-/workspace}"
RUN_DIR="${DEVKIT_RUN_DIR:-/run/devkit}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH="${DEVKIT_GH_BIN:-gh}"
TASK_BLOCK="${DEVKIT_TASK_BLOCK_BIN:-$HERE/task-block.sh}"
WORKTREE_DIR="${DEVKIT_REVIEW_WORKTREE_DIR:-/tmp}"

err() { printf 'review-publish: %s\n' "$*" >&2; }

conservar=0
if [ "${1:-}" = --conservar ]; then
  conservar=1
  shift
fi
numero="${1:-}"
archivo="${2:-}"
if [ -z "$numero" ] || [ -z "$archivo" ]; then
  echo "uso: review-publish.sh [--conservar] <número de PR> <archivo del informe|->" >&2
  exit 64
fi
tmp_stdin=""
if [ "$archivo" = "-" ]; then
  tmp_stdin=$(mktemp)
  cat >"$tmp_stdin"
  archivo="$tmp_stdin"
fi
[ -f "$archivo" ] || { err "no existe $archivo"; exit 1; }

limpiar() {
  if [ -n "$tmp_stdin" ]; then
    if [ "$conservar" = 1 ]; then
      mkdir -p "$WS/.devkit"
      cp "$tmp_stdin" "$WS/.devkit/review-$numero.md" 2>/dev/null
    fi
    rm -f "$tmp_stdin"
    return
  fi
  [ "$conservar" = 1 ] && return
  rm -f "$archivo"
}
trap limpiar EXIT

marcador=$(grep -m1 -oE '<!-- devkit-review sha=[0-9a-f]+ verdict=(OK|CAMBIOS) -->' "$archivo")
if [ -z "$marcador" ]; then
  err "$archivo no empieza con el marcador <!-- devkit-review sha=... verdict=... -->"
  exit 1
fi
verdict=$(printf '%s' "$marcador" | sed -nE 's/.*verdict=([A-Z]+).*/\1/p')

# --- Marcadores de devkit-findings (DEVKIT-578) -----------------------------
# Solo abren o cierran el bloque cuando ocupan la línea entera: una celda o un
# hallazgo que los cite es texto. Admiten espacios alrededor, incluido el `\r`.
abre_hallazgos='^[[:space:]]*<!-- devkit-findings -->[[:space:]]*$'
cierra_hallazgos='^[[:space:]]*<!-- /devkit-findings -->[[:space:]]*$'
# bloque_hallazgos: el bloque del informe, con sus dos marcadores. `\#` deja
# usar `#` como delimitador, porque el cierre trae una `/`.
bloque_hallazgos() {
  sed -n "\\#$abre_hallazgos#,\\#$cierra_hallazgos#p" "$archivo"
}

# --- Normaliza filas de tabla en devkit-findings (DEVKIT-261) ---------------
# La rúbrica pide una fila por hallazgo sin barra inicial (`H8 | media | ...`),
# pero a veces el agente la escribe como fila de tabla completa
# (`| H8 | media | ... |`). fix-publish.sh y task-document.sh extraen el id
# de cada línea asumiendo que empieza con `H<n>`, así que una fila con barra
# inicial se pierde: si el informe es CAMBIOS, la guarda de DEVKIT-102 aborta
# una respuesta de task-fix que sí atendía ese hallazgo (PR 145, DEVKIT-258).
# Se normaliza acá, antes de publicar, para que el cuerpo que queda en GitHub
# -de donde leen fix-publish.sh, task-document.sh y cualquier otro
# consumidor- tenga siempre el mismo formato, sin importar cuál usó el
# agente.
awk -v abre="$abre_hallazgos" -v cierra="$cierra_hallazgos" '
  $0 ~ abre { activo = 1 }
  activo && /^[[:space:]]*\|/ {
    sub(/^[[:space:]]*\|[[:space:]]*/, "")
    sub(/[[:space:]]*\|[[:space:]]*$/, "")
  }
  $0 ~ cierra { activo = 0 }
  { print }
' "$archivo" > "$archivo.norm" && mv "$archivo.norm" "$archivo"

# --- Criterios sin verificar (DEVKIT-471) -----------------------------------
# Las filas de la tabla de Criterios, con la `\|` de una celda escondida para
# que no cuente como separador de columna.
filas_criterios=$(awk -v abre="$abre_hallazgos" '
  /^### Criterios de aceptaci/ { activo = 1; next }
  /^##/ || $0 ~ abre { activo = 0 }
  activo && /^[[:space:]]*\|/ { gsub(/\\\|/, "\001"); print }
' "$archivo")
# La columna Estado se valida contra una lista cerrada, sin negritas ni
# comillas. Un estado mixto ("Verificado (lectura) / No verificado
# (ejecución)") o con otras mayúsculas escondería un criterio sin causa.
normalizar_estado='{ estado = $3; gsub(/[*`"]/, "", estado); gsub(/^[[:space:]]+|[[:space:]]+$/, "", estado) }'
estado_invalido=$(awk -F'|' "$normalizar_estado"'
  estado == "Estado" || estado ~ /^:?-+:?$/ { next }
  estado != "Verificado" && estado != "Falla" && estado != "No verificado (humano)" && estado != "No verificado (permisos)"
' <<<"$filas_criterios")
if [ -n "$estado_invalido" ]; then
  err "la columna Estado solo admite \"Verificado\", \"Falla\", \"No verificado (permisos)\" o \"No verificado (humano)\"; un criterio comprobado a medias va sin verificar, con su causa, y el detalle en la tercera columna. Corrige estas filas y repite:"
  printf '%s\n' "$estado_invalido" | tr '\001' '|' >&2
  exit 1
fi
# filas_con <estado>: filas de la tabla con ese estado exacto. Solo mira la
# columna Estado: citar la etiqueta en otra columna no cambia el veredicto.
filas_con() {
  awk -F'|' -v buscado="$1" "$normalizar_estado"' estado == buscado' <<<"$filas_criterios"
}
filas_permisos=$(filas_con 'No verificado (permisos)')
# Umbral de severidad (DEVKIT-499), decidido a propósito: con un hallazgo
# `alta` o `media` en devkit-findings el informe no puede salir OK; con
# hallazgos solo `baja`, sí. Las filas ya llegan normalizadas (DEVKIT-261).
hay_hallazgo=$(bloque_hallazgos \
  | grep -E '^H[0-9]+[[:space:]]*\|[[:space:]]*(alta|media)[[:space:]]*\|')

# Criterio en `Falla` (DEVKIT-575): sin ningún hallazgo `alta` o `media`, el
# informe no se publica, sea cual sea su veredicto (DEVKIT-604). Como CAMBIOS
# dejaría la card varada: `task-fix` solo lee devkit-findings y fix-publish.sh
# aborta una respuesta sin ids. Tampoco se arma el hallazgo aquí, porque no
# tendría `archivo:línea` ni «qué hacer». Lo corrige el revisor, que sigue vivo.
hay_falla=$(filas_con Falla)
if [ -n "$hay_falla" ] && [ -z "$hay_hallazgo" ]; then
  err "hay criterios en \"Falla\" sin ningún hallazgo alta o media en devkit-findings; no publico. Si el criterio falla, usa verdict=CAMBIOS y añade su hallazgo alta o media en devkit-findings; si no, corrige la columna Estado. Filas:"
  printf '%s\n' "$hay_falla" | tr '\001' '|' >&2
  exit 1
fi

bloquear_por_permisos=0
# Una fila `Falla` llega hasta aquí solo con su hallazgo: basta mirar este.
if [ -n "$filas_permisos" ]; then
  [ -n "$hay_hallazgo" ] || bloquear_por_permisos=1
fi

# Dos reglas independientes impiden el OK; el informe dice cuál se cumplió, o
# las dos. El bucle solo lee el marcador (watch.sh), no los hallazgos.
motivo=""
[ -z "$hay_hallazgo" ] || motivo="hay hallazgos \`alta\` o \`media\` abiertos en \`devkit-findings\`"
[ -z "$filas_permisos" ] || motivo="$motivo${motivo:+ y }hay criterios en \`No verificado (permisos)\`"
if [ "$verdict" = OK ] && [ -n "$motivo" ]; then
  verdict=CAMBIOS
  awk -v nota="**CAMBIOS** (puesto por review-publish.sh): $motivo, así que no puede salir OK. El revisor había escrito:" '
    !marcado && sub(/verdict=OK -->/, "verdict=CAMBIOS -->") { marcado = 1 }
    /^### Veredicto/ { print; en_veredicto = 1; next }
    en_veredicto && NF {
      print nota
      print ""
      en_veredicto = 0
    }
    { print }
  ' "$archivo" > "$archivo.norm" && mv "$archivo.norm" "$archivo"
fi

# --- Publica la review --------------------------------------------------------
# Idempotente: si un paso de más abajo (gh pr view, Notion) falla y la skill
# manda repetir este script (paso 4 de `pr-review`), no publica el mismo
# informe dos veces sobre el mismo head (H4 de la revisión del PR 67). El
# reintento vuelve a necesitar `archivo` en disco: el trap de arriba ya lo
# borró al salir, así que la skill lo reescribe (o corre con `--conservar`
# para depurar) antes de repetir (DEVKIT-99).
# Compara el cuerpo completo, no solo el marcador: dos informes sobre el
# mismo head y el mismo veredicto pueden tener marcadores idénticos y no ser
# el mismo informe -por ejemplo, uno posterior a una respuesta de task-fix
# sin push (H7 de la revisión del PR 67)-, y ese sí hay que publicarlo.
ultimo_cuerpo=$("$GH" pr view "$numero" --json reviews \
  --jq '[.reviews[] | select(.body | test("<!-- devkit-review "))] | sort_by(.submittedAt) | last | .body' 2>/dev/null)
if [ -n "$ultimo_cuerpo" ] && [ "$ultimo_cuerpo" = "$(cat "$archivo")" ]; then
  echo "review-publish: PR $numero, informe ya publicado para ese head, no lo repito"
elif ! "$GH" pr review --comment --body-file "$archivo" "$numero" >/dev/null; then
  err "gh pr review --comment falló sobre el PR $numero"
  exit 1
fi

# --- Borra el worktree, si existe (una card de código lo crea; una de
# documentación no) --------------------------------------------------------
git -C "$WS" worktree remove --force "$WORKTREE_DIR/devkit-review-$numero" 2>/dev/null || true

# pedir_review: al `reviewer` de .devkit/devkit.toml o, sin él, al dueño del
# repo si es un usuario. Deja el aviso en $sin_revisor si no hay a quién.
sin_revisor=""
pedir_review() {
  local reviewer bot_login owner_type
  reviewer=$(sed -n 's/^reviewer[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$WS/.devkit/devkit.toml" 2>/dev/null | head -1)
  bot_login=$("$GH" api user --jq .login 2>/dev/null)
  if [ -z "$reviewer" ]; then
    owner_type=$("$GH" api "repos/{owner}/{repo}" --jq .owner.type 2>/dev/null)
    if [ "$owner_type" = User ]; then
      reviewer=$("$GH" api "repos/{owner}/{repo}" --jq .owner.login 2>/dev/null)
    fi
  fi
  if [ -z "$reviewer" ] || [ "$reviewer" = "$bot_login" ]; then
    sin_revisor="Sin revisor declarado (\`reviewer\` en .devkit/devkit.toml): el humano debe agregarlo."
    return
  fi
  "$GH" pr edit "$numero" --add-reviewer "$reviewer" >/dev/null 2>&1 \
    || err "no pude pedir review a $reviewer en el PR $numero"
}

# clave_de_titulo <título del PR>: la Clave del título, en las dos formas que
# reconoce `key_of` (watch.sh).
clave_de_titulo() {
  printf '%s\n' "$1" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p'
}

# --- Bloqueo por permisos (DEVKIT-471): la review ya salió como CAMBIOS; la
# card pasa a Bloqueada con lo que el humano tiene que correr. El marcador
# devkit-block que deja task-block.sh detiene al bucle (`decide`, watch.sh).
if [ "$bloquear_por_permisos" = 1 ]; then
  pr_json=$("$GH" pr view "$numero" --json title,url,body 2>/dev/null) || { err "gh pr view $numero no respondió"; exit 1; }
  clave=$(clave_de_titulo "$(jq -r '.title // ""' <<<"$pr_json")")
  url=$(jq -r '.url // ""' <<<"$pr_json")
  if [ -z "$clave" ] || [ -z "$url" ]; then
    err "no pude deducir la Clave o la URL del PR $numero; no bloqueo ninguna card"
    exit 1
  fi
  # Criterio y comprobación de cada fila, recortados: un comentario de Notion
  # admite 2000 caracteres. El recorte va en bash, que cuenta caracteres: el
  # `substr` de mawk cuenta bytes y partiría un acento. Lo recortado se avisa,
  # porque puede ser el comando que el humano va a copiar.
  pendientes=""
  recortado=0
  while IFS=$'\002' read -r criterio como; do
    [ "${#criterio}" -le 150 ] || { criterio="${criterio:0:150} (…)"; recortado=1; }
    [ "${#como}" -le 400 ] || { como="${como:0:400} (…)"; recortado=1; }
    pendientes="$pendientes${pendientes:+
}- $criterio: $como"
  done < <(awk -F'|' '
    { criterio = $2; como = $4
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", criterio); gsub(/^[[:space:]]+|[[:space:]]+$/, "", como)
      printf "%s\002%s\n", criterio, como }
  ' <<<"$filas_permisos" | tr '\001' '|')
  [ "${#pendientes}" -le 1000 ] || { pendientes="${pendientes:0:1000} (…)"; recortado=1; }
  [ "$recortado" = 0 ] || pendientes="$pendientes
Hay texto recortado (…): copia los comandos completos de la review, en $url"
  # El worktree que citan esos comandos ya se borró arriba: el mensaje dice
  # cómo recrearlo, con la misma ruta y el head revisado.
  sha=$(printf '%s' "$marcador" | sed -nE 's/.*sha=([0-9a-f]+).*/\1/p')
  recrear="git -C $WS fetch origin pull/$numero/head && git -C $WS worktree add --detach $WORKTREE_DIR/devkit-review-$numero $sha"
  # Sin OK, `decide` no llega a documentar: la entrada de decisión la escribe
  # el agente que task-close.sh lanza tras el merge (DEVKIT-486).
  nota_decision=""
  if jq -r '.body // ""' <<<"$pr_json" | tr -d '\r' | grep -qx 'Tipo: decisión'; then
    nota_decision=" El PR lleva \`Tipo: decisión\`: su entrada todavía no está escrita; al cerrar la card se lanza task-document solo, sin nada que correr a mano."
  fi
  pedir_review
  "$TASK_BLOCK" --pr "$url" "$clave" "Qué intenté: comprobar los criterios y el perfil de permisos del revisor lo impidió en:
$pendientes
Qué necesito: en una terminal del contenedor, recrea el worktree que citan (\`$recrear\`) y corre esos comandos tú. Si pasan, aprueba el PR $url (el auto-merge lo mergea y la card se cierra sola); si fallan, comenta en el PR qué falló.$nota_decision${sin_revisor:+ $sin_revisor}" \
    || { err "no pude bloquear $clave; repite el mismo comando"; exit 1; }
  touch "$RUN_DIR/poke" 2>/dev/null || true
  echo "review-publish: PR $numero, veredicto CAMBIOS por permisos, $clave Bloqueada"
  exit 0
fi

if [ "$verdict" != OK ]; then
  # CAMBIOS: la card se queda en Revisión automática, task-fix lee los
  # hallazgos directamente del PR. Nada más que hacer.
  touch "$RUN_DIR/poke" 2>/dev/null || true
  echo "review-publish: PR $numero, veredicto CAMBIOS, informe publicado"
  exit 0
fi

# --- OK: mueve la card, pide review al humano y comenta ---------------------
pr_json=$("$GH" pr view "$numero" --json title,body 2>/dev/null) || { err "gh pr view $numero no respondió"; exit 1; }
titulo=$(jq -r '.title // ""' <<<"$pr_json")
cuerpo_pr=$(jq -r '.body // ""' <<<"$pr_json")
clave=$(clave_de_titulo "$titulo")
if [ -z "$clave" ]; then
  err "no pude deducir la Clave del título \"$titulo\"; no muevo ninguna card"
  exit 1
fi
card=$("$NOTION" card "$clave" 2>/dev/null) || { err "no pude leer $clave en Notion"; exit 1; }
card_id=$(jq -r '.id // ""' <<<"$card")
"$NOTION" set "$card_id" "Estado=Lista para merge" || { err "no pude pasar $clave a Lista para merge"; exit 1; }

pedir_review

# --- Comentario para el humano, mecánico: reusa lo que ya escribió el autor
# (sección "## Qué cambia" del cuerpo del PR, DEVKIT-91) y lo que ya juzgó el
# informe (Criterios "No verificado (humano)" y hallazgos baja del bloque
# devkit-findings), sin redactar nada nuevo de criterio.
#
# El primer párrafo completo (hasta la primera línea en blanco), con las
# líneas físicas unidas por espacios: task-submit.sh envuelve el cuerpo del
# PR a unos 75 caracteres, así que una sola línea física es media frase
# (DEVKIT-115).
que_cambia=$(awk '
  $0 == "## Qué cambia" { activo = 1; next }
  activo && /^## / { exit }
  activo && !NF { if (parrafo) exit; next }
  activo { printf "%s ", $0; parrafo = 1 }
' <<<"$cuerpo_pr" | sed -E 's/[[:space:]]+$//')
if [ -z "$que_cambia" ]; then
  que_cambia="(el PR no trae la sección \"## Qué cambia\")"
elif [ "${#que_cambia}" -gt 400 ]; then
  limite="${que_cambia:0:400}"
  corte="${limite%. *}"
  if [ "$corte" != "$limite" ]; then
    que_cambia="$corte. (…)"
  else
    que_cambia="$limite (…)"
  fi
fi

no_verificado=$(filas_con 'No verificado (humano)' \
  | sed -E 's/^[[:space:]]*\|[[:space:]]*//; s/[[:space:]]*\|.*$//' | tr '\001' '|' | paste -sd', ' -)

hallazgos_baja=$(bloque_hallazgos \
  | grep -E '^[A-Za-z0-9]+ \| baja \|' | head -1)

{
  echo "Listo para tu aprobación."
  echo "Qué hace: $que_cambia"
  if [ -n "$no_verificado" ]; then
    echo "Qué se verificó: todos los criterios, salvo los que solo tú puedes comprobar: $no_verificado."
  else
    echo "Qué se verificó: todos los criterios de aceptación, ver la review."
  fi
  if [ -n "$hallazgos_baja" ]; then
    id_baja=$(cut -d'|' -f1 <<<"$hallazgos_baja" | tr -d ' ')
    ruta_baja=$(cut -d'|' -f3 <<<"$hallazgos_baja" | tr -d ' ')
    echo "Qué mirar primero: $id_baja en $ruta_baja."
    echo "Recomendación: aprobar. $id_baja puede ir a una card aparte."
  else
    echo "Qué mirar primero: nada en particular."
    echo "Recomendación: aprobar."
  fi
  [ -z "$sin_revisor" ] || echo "$sin_revisor"
} | "$GH" pr comment --body-file - "$numero" >/dev/null \
  || err "no pude comentar en el PR $numero para el humano"

touch "$RUN_DIR/poke" 2>/dev/null || true
echo "review-publish: PR $numero, veredicto OK, $clave en Lista para merge"
