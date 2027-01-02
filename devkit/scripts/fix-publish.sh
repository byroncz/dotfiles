#!/usr/bin/env bash
# Guarda mecánica del paso 8 de `task-fix` (DEVKIT-102), mismo patrón que
# `review-publish.sh`: antes de comentar en el PR, compara los ids de la
# respuesta contra los ids `H<n>` del bloque `devkit-findings` del último
# informe del PR (mismo criterio que review-prep.sh/pr-review: el último
# marcador `devkit-review` manda, no el que la propia respuesta declara en su
# `review=`). Si ese último informe es de verdad CAMBIOS, exige además que
# `review=` sea igual, carácter a carácter, al sha de ese informe -un sha
# corto o el sha del head nuevo no cuelan- y que cada `H<n>` del informe tenga
# su fila: una respuesta que solo trae un `C<n>` inventado, colado porque
# `claude -p` se comió una fila ajena de una tubería (DEVKIT-102), aborta
# antes de publicar, así una lectura equivocada del modelo no puede cerrar un
# informe con hallazgos reales sin atender. Una fila con un id ajeno al
# informe (la decisión `C3` del humano, texto) no es error: la respuesta se
# publica y watch.log la anota como aviso (DEVKIT-389).
# Si el último informe es OK, o si la respuesta solo trae
# ids `C<n>` -un comentario humano, que no tiene `devkit-findings` que cumplir
# (paso 3, primera viñeta de task-fix/SKILL.md)- y además lleva `manual=1` o
# responde a un comentario humano genuino posterior al corte (mismo criterio
# que `$human` en `decide` de watch.sh: login distinto de la cuenta máquina,
# sin marcador `<!-- devkit-`, no vacío), no hay nada que comparar y se
# publica igual: cubre el caso de un informe CAMBIOS seguido de un OK sobre
# el mismo sha (respuesta sin push, DEVKIT-22) y el de `fix-humano` lanzado
# por el bucle sobre un informe CAMBIOS vigente (DEVKIT-102, H5), que
# comparar contra el CAMBIOS marcaba como falso positivo.
#
# Uso:
#   fix-publish.sh [--conservar] <número de PR> <archivo de la respuesta>
#
# <archivo> es lo que escribió la skill: el marcador `<!-- devkit-fix
# sha=<head nuevo> review=<sha del marcador atendido><marca manual> -->` en
# la primera línea y el bloque `<!-- devkit-fixes --> ... <!-- /devkit-fixes
# -->` con una línea por hallazgo (paso 8 de task-fix/SKILL.md).
#
# Tras publicar fija el Estado de la card (DEVKIT-480): `Lista para merge` si
# el último informe es OK y la respuesta no trae commits sobre el head que ese
# informe revisó; si no, `Revisión automática`. Con un hallazgo que necesita
# aprobación humana no la toca: la bloquea el paso 9 de la skill. Sale con 3 si
# publicó pero no pudo mover la card.
#
# Borra <archivo> al salir, publicación exitosa o no (mismo criterio que
# review-publish.sh, DEVKIT-99): un residuo deja el árbol sucio y bloquea la
# siguiente card (`task-begin.sh` rechaza con árbol sucio antes de mirar
# Notion). Con `--conservar` lo deja, para depurar una publicación que falló.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN_DIR="${DEVKIT_RUN_DIR:-/run/devkit}"
NOTION="${DEVKIT_NOTION_BIN:-$HERE/notion.sh}"
GH="${DEVKIT_GH_BIN:-gh}"
WATCH_LOG="${DEVKIT_WATCH_LOG:-$RUN_DIR/watch.log}"

err() { printf 'fix-publish: %s\n' "$*" >&2; }

conservar=0
if [ "${1:-}" = --conservar ]; then
  conservar=1
  shift
fi
numero="${1:-}"
archivo="${2:-}"
if [ -z "$numero" ] || [ -z "$archivo" ]; then
  echo "uso: fix-publish.sh [--conservar] <número de PR> <archivo de la respuesta>" >&2
  exit 64
fi
[ -f "$archivo" ] || { err "no existe $archivo"; exit 1; }

limpiar() {
  [ "$conservar" = 1 ] && return
  rm -f "$archivo"
}
trap limpiar EXIT

marcador_fix=$(grep -m1 -oE '<!-- devkit-fix sha=[0-9a-f]+ review=[0-9a-f]+( manual=1)?( merge=1)? -->' "$archivo")
if [ -z "$marcador_fix" ]; then
  err "$archivo no empieza con el marcador <!-- devkit-fix sha=... review=... -->"
  exit 1
fi
review_sha=$(printf '%s' "$marcador_fix" | sed -nE 's/.*review=([0-9a-f]+).*/\1/p')
manual=0
[[ "$marcador_fix" == *" manual=1 -->" ]] && manual=1

alarma() {  # alarma <motivo>
  printf '%s ALARMA: fix-publish PR #%s aborta: %s\n' "$(date +%FT%T%:z)" "$numero" "$1" \
    >> "$WATCH_LOG" 2>/dev/null
}

# Deja en `clave` y `card_id` la card que nombra el título del PR.
card_del_pr() {
  local titulo card
  card_id=""
  titulo=$("$GH" pr view "$numero" --json title --jq '.title // ""' 2>/dev/null)
  clave=$(printf '%s\n' "$titulo" | sed -nE 's/^((feat|fix|chore)\(([A-Z][A-Z0-9]+-[0-9]+)\):|([A-Z][A-Z0-9]+-[0-9]+)).*/\3\4/p')
  [ -n "$clave" ] || return 1
  card=$("$NOTION" card "$clave" 2>/dev/null) || return 1
  card_id=$(jq -r '.id // ""' <<<"$card")
  [ -n "$card_id" ]
}

# Comenta el motivo en la card. No hace fallar el script si algo de esto no
# responde: el motivo ya quedó en stderr y en watch.log, que es lo que no
# depende de Notion.
comentar_card() {  # comentar_card <texto>
  card_del_pr || return 0
  "$NOTION" comentar "$card_id" "$1" >/dev/null 2>&1
}

abortar() {  # abortar <motivo>
  err "$1"
  alarma "$1"
  comentar_card "fix-publish: $1"
  exit 1
}

# --- Ids válidos: devkit-findings del último informe del PR, si su veredicto
# vigente es CAMBIOS (mismo jq que review-prep.sh/decide) -------------------
pr_json=$("$GH" pr view "$numero" --json reviews 2>/dev/null) || { err "gh pr view $numero no respondió"; exit 1; }
marcador=$(jq -r '
  [.reviews[] | select(.body | test("<!-- devkit-review "))] | sort_by(.submittedAt) | last | .body // ""
' <<<"$pr_json")
linea_marcador=$(printf '%s' "$marcador" | grep -m1 -oE '<!-- devkit-review sha=[0-9a-f]+ verdict=(OK|CAMBIOS) -->')
marcador_sha=$(printf '%s' "$linea_marcador" | sed -nE 's/.*sha=([0-9a-f]+).*/\1/p')
marcador_verdict=$(printf '%s' "$linea_marcador" | sed -nE 's/.*verdict=([A-Z]+).*/\1/p')

ids_respuesta=$(sed -n '/<!-- devkit-fixes -->/,/<!-- \/devkit-fixes -->/p' "$archivo" | grep -oE '^[A-Za-z0-9]+')
if [ -z "$ids_respuesta" ]; then
  abortar "la respuesta no trae un bloque devkit-fixes con al menos un id"
fi
solo_c=1
while IFS= read -r id; do
  [[ "$id" =~ ^H[0-9]+$ ]] && solo_c=0
done <<<"$ids_respuesta"

# `H0` (DEVKIT-262): el id fijo y reservado que task-fix publica tras mezclar
# origin/main (sección "Mezclar origin/main" de SKILL.md), no un hallazgo de
# ningún informe. El conflicto contra main es ortogonal al ciclo de revisión
# -puede llegar a mitad de un CAMBIOS real, antes de que se atiendan sus
# hallazgos, o con el head del merge ya distinto del que revisó el último
# informe-, así que una respuesta que trae exactamente `H0` y nada más no
# tiene nada que comparar contra `ids_validos` ni contra el sha del último
# informe.
solo_h0=0
[ "$ids_respuesta" = "H0" ] && solo_h0=1

# --- Comentario humano genuino posterior al corte, mismo criterio que
# `$human` en `decide` de watch.sh (DEVKIT-102, H5): una respuesta que solo
# trae `C<n>` y responde a ese comentario no tiene `devkit-findings` que
# cumplir, aunque no lleve `manual=1` (la lanzó el bucle vía `fix-humano`).
bot_login=$("$GH" api user --jq .login 2>/dev/null)
comentarios_json=$("$GH" pr view "$numero" --json comments 2>/dev/null)
[ -n "$comentarios_json" ] || comentarios_json='{"comments":[]}'
HUMANO='
def markers($re; $ts):
  [ .[] | . as $x | ($x.body // "" | capture($re)) | . + {at: $x[$ts]} ];

(.reviews | markers("<!-- devkit-review sha=(?<sha>[0-9a-f]+) verdict=(?<verdict>OK|CAMBIOS) -->"; "submittedAt")
   | sort_by(.at)) as $reviews
| (.comments | markers("<!-- devkit-fix sha=(?<sha>[0-9a-f]+) review=(?<review>[0-9a-f]+)(?<manual> manual=1)?(?<merge> merge=1)? -->"; "createdAt")) as $fixes
# La respuesta H0 de una mezcla de main (DEVKIT-262, H1) lleva `merge=1` y no
# atiende ningún comentario humano: se excluye del corte, mismo criterio que
# $real_fixes en decide de watch.sh.
| ([$fixes[] | select(.merge == null)]) as $real_fixes
| (.comments | markers("<!-- devkit-block sha=(?<sha>[0-9a-f]+) -->"; "createdAt") | sort_by(.at)) as $blocks
| (.comments | markers("<!-- devkit-resume sha=(?<sha>[0-9a-f]+) -->"; "createdAt")) as $resumes
| (([$real_fixes[].at, $blocks[].at, $resumes[].at] | max)
   // ($reviews | map(.at) | min)
   // "") as $human_cutoff
| ([ (.reviews[] | select(.state != "APPROVED" and .state != "DISMISSED")
       | {body, at: .submittedAt, login: .author.login}),
     (.comments[] | {body, at: .createdAt, login: .author.login}) ]
   | map(select(.login != $bot
                and ((.body // "") | test("<!-- devkit-") | not)
                and ((.body // "") | gsub("\\s"; "") != "")
                and .at > $human_cutoff))
   | length) as $n
| if $n > 0 then "si" else "no" end
'
comentario_humano=$(jq -nr --argjson a "$pr_json" --argjson b "$comentarios_json" --arg bot "$bot_login" \
  "\$a + \$b | $HUMANO")

saltar_validacion=0
if { [ "$solo_c" = 1 ] && { [ "$manual" = 1 ] || [ "$comentario_humano" = si ]; }; } || [ "$solo_h0" = 1 ]; then
  saltar_validacion=1
fi

if [ "$marcador_verdict" = "CAMBIOS" ] && [ "$saltar_validacion" != 1 ]; then
  if [ "$review_sha" != "$marcador_sha" ]; then
    abortar "review=$review_sha no coincide con el sha del último informe del PR ($marcador_sha)"
  fi
  ids_validos=$(printf '%s\n' "$marcador" | sed -n '/<!-- devkit-findings -->/,/<!-- \/devkit-findings -->/p' \
    | grep -oE '^H[0-9]+')
  if [ -z "$ids_validos" ]; then
    abortar "el informe sobre $marcador_sha no trae ids H<n> en su bloque devkit-findings"
  fi
  faltan=$(grep -vxF "$ids_respuesta" <<<"$ids_validos" | paste -sd' ' -)
  if [ -n "$faltan" ]; then
    abortar "a la respuesta le faltan filas para $faltan, hallazgos del informe sobre $marcador_sha"
  fi
  ajenos=$(grep -vxF "$ids_validos" <<<"$ids_respuesta" | paste -sd' ' -)
  if [ -n "$ajenos" ]; then
    printf '%s AVISO: fix-publish PR #%s publica filas que no son hallazgos del informe sobre %s: %s\n' \
      "$(date +%FT%T%:z)" "$numero" "$marcador_sha" "$ajenos" >> "$WATCH_LOG" 2>/dev/null
  fi
fi

# --- Publica, idempotente por cuerpo completo (mismo criterio que
# review-publish.sh: dos respuestas con el mismo marcador pueden no ser la
# misma si una es posterior a otra ronda) -----------------------------------
ultimo_cuerpo=$("$GH" pr view "$numero" --json comments \
  --jq '[.comments[] | select(.body | test("<!-- devkit-fix "))] | sort_by(.createdAt) | last | .body' 2>/dev/null)
if [ -n "$ultimo_cuerpo" ] && [ "$ultimo_cuerpo" = "$(cat "$archivo")" ]; then
  echo "fix-publish: PR $numero, respuesta ya publicada para ese sha, no la repito"
elif ! "$GH" pr comment --body-file "$archivo" "$numero" >/dev/null; then
  err "gh pr comment falló sobre el PR $numero"
  exit 1
fi

echo "fix-publish: PR $numero, respuesta publicada (review=$review_sha)"

# --- Estado de la card (DEVKIT-480) -------------------------------------------
# Va aquí y no en la prosa de la skill porque nadie más lo corrige: con el
# head sin cambios desde un informe OK, `decide` de watch.sh devuelve `nada` y
# la card quedaría en Revisión automática, frenando la cola.
if sed -n '/<!-- devkit-fixes -->/,/<!-- \/devkit-fixes -->/p' "$archivo" \
     | grep -qiE '^[^ ]+ \| descartado \| necesita aprobaci(o|ó)n humana'; then
  echo "fix-publish: PR $numero, hay un hallazgo que necesita aprobación humana; bloquea la card"
  exit 0
fi

# El head del PR lo dice GitHub y el de la respuesta lo escribió el corrector:
# los dos deben ser el revisado, así un `gh` atrasado tras el push no cuela. Sin
# respuesta de `gh`, Revisión automática.
destino="Revisión automática"
head_pr=$("$GH" pr view "$numero" --json headRefOid --jq .headRefOid 2>/dev/null)
fix_sha=$(printf '%s' "$marcador_fix" | sed -nE 's/.* sha=([0-9a-f]+).*/\1/p')
if [ "$marcador_verdict" = OK ] && [ "$marcador_sha" = "$head_pr" ] && [ "$marcador_sha" = "$fix_sha" ]; then
  destino="Lista para merge"
fi

if ! card_del_pr || ! "$NOTION" set "$card_id" "Estado=$destino"; then
  motivo="respuesta publicada, pero no pude pasar ${clave:-la card} a $destino"
  err "$motivo: muévela tú"
  printf '%s ALARMA: fix-publish PR #%s: %s\n' "$(date +%FT%T%:z)" "$numero" "$motivo" \
    >> "$WATCH_LOG" 2>/dev/null
  exit 3
fi
echo "fix-publish: PR $numero, $clave en $destino"
