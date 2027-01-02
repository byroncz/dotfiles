#!/usr/bin/env bash
# Autoprueba del Estado que `fix-publish.sh` deja en la card (DEVKIT-480).
# `gh` y `notion.sh` son dobles: el PR es un JSON en disco al que `pr comment`
# agrega la respuesta, así `watch.sh --decide` lee después lo mismo que leería
# de GitHub.
#
# Uso: fix-publish-test.sh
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

cat >"$tmp/gh" <<'FIN'
#!/usr/bin/env bash
case "$1 $2" in
  "api user") echo bot ;;
  "pr view")
    filtro=.
    while [ $# -gt 0 ]; do [ "$1" != --jq ] || filtro=$2; shift; done
    [ -z "${GH_SIN_HEAD:-}" ] || [ "$filtro" != .headRefOid ] || exit 1
    jq -r "$filtro" "$PR_JSON" ;;
  "pr comment")  # pr comment --body-file <archivo> <número>
    jq --rawfile b "$4" '.comments += [{author: {login: "bot"}, createdAt: "T05", body: $b}]' \
      "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON" ;;
  *) exit 1 ;;
esac
FIN
cat >"$tmp/notion" <<'FIN'
#!/usr/bin/env bash
case "$1" in
  card) echo '{"id":"card-9"}' ;;
  set) [ -z "${NOTION_CAIDO:-}" ] || exit 1; echo "${3#Estado=}" >"$ESTADO" ;;
  *) exit 0 ;;
esac
FIN
chmod +x "$tmp/gh" "$tmp/notion"
export PR_JSON="$tmp/pr.json" ESTADO="$tmp/estado"

H=aaaaaaa   # head revisado
N=bbbbbbb   # head tras un commit del corrector

# preparar <head del PR> <veredicto del informe sobre H>: informe, head
# documentado y un comentario humano posterior, que es lo que lanza task-fix.
preparar() {
  jq -n --arg head "$1" --arg v "$2" --arg h "$H" '{
    title: "fix(DEVKIT-9): algo", headRefOid: $head,
    reviews: [{author: {login: "bot"}, state: "COMMENTED", submittedAt: "T01",
               body: "<!-- devkit-review sha=\($h) verdict=\($v) -->"}],
    comments: [{author: {login: "bot"}, createdAt: "T02", body: "<!-- devkit-doc sha=\($h) -->"},
               {author: {login: "humano"}, createdAt: "T03", body: "esto es un falso positivo"}]
  }' >"$PR_JSON"
  echo "Lista para merge" >"$ESTADO"
}

# publicar <sha de la respuesta> <fila> [review]
publicar() {
  printf '<!-- devkit-fix sha=%s review=%s -->\n<!-- devkit-fixes -->\n%s\n<!-- /devkit-fixes -->\n' \
    "$1" "${3:-$H}" "$2" >"$tmp/fix.md"
  DEVKIT_GH_BIN="$tmp/gh" DEVKIT_NOTION_BIN="$tmp/notion" DEVKIT_WATCH_LOG="$tmp/watch.log" \
    bash "$aqui/fix-publish.sh" 7 "$tmp/fix.md" >"$tmp/salida" 2>&1
  echo $?
}
accion() { DEVKIT_WATCH_BOT=bot bash "$aqui/watch.sh" --decide <"$PR_JSON" | cut -f1; }
estado() { cat "$ESTADO"; }

# El escenario de la card: informe OK y respuesta sin commits.
preparar "$H" OK
check "antes de responder, el comentario humano lanza task-fix" fix-humano "$(accion)"
echo "Revisión automática" >"$ESTADO"
check "informe OK sin commits: publica" 0 "$(publicar "$H" 'C1 | descartado | falso positivo')"
check "informe OK sin commits: watch.sh ya no haría nada con la card" nada "$(accion)"
check "informe OK sin commits: la card queda en Lista para merge" "Lista para merge" "$(estado)"

preparar "$N" OK
check "con commits: publica" 0 "$(publicar "$N" "C1 | atendido | $N")"
check "con commits: Revisión automática" "Revisión automática" "$(estado)"

# `gh` todavía devuelve el head anterior al push.
preparar "$H" OK
publicar "$N" "C1 | atendido | $N" >/dev/null
check "con commits y head atrasado en GitHub: Revisión automática" "Revisión automática" "$(estado)"

# El head de GitHub no es el revisado aunque la respuesta no declare commits: el
# corrector empujó algo y dejó el sha viejo en su marcador.
preparar "$N" OK
publicar "$H" 'C1 | descartado | falso positivo' >/dev/null
check "head de GitHub distinto del revisado: Revisión automática" "Revisión automática" "$(estado)"

preparar "$H" OK
GH_SIN_HEAD=1 publicar "$H" 'C1 | descartado | falso positivo' >/dev/null
check "gh no da el head del PR: Revisión automática" "Revisión automática" "$(estado)"

# Con CAMBIOS vigente, pr-review vuelve a juzgar el mismo head (DEVKIT-22).
preparar "$H" CAMBIOS
jq '.reviews[0].body += "\n<!-- devkit-findings -->\nH1 | media | a.sh:1 | falla | corregir\n<!-- /devkit-findings -->"
    | .comments |= map(select(.author.login == "bot"))' "$PR_JSON" >"$PR_JSON.new" && mv "$PR_JSON.new" "$PR_JSON"
publicar "$H" 'H1 | descartado | falso positivo' >/dev/null
check "informe CAMBIOS sin commits: Revisión automática" "Revisión automática" "$(estado)"
check "informe CAMBIOS sin commits: watch.sh pide otra revisión" revisar "$(accion)"

preparar "$H" OK
publicar "$H" 'C1 | descartado | necesita aprobación humana: elegir el enfoque' >/dev/null
check "necesita aprobación humana: no toca el Estado, lo bloquea la skill" "Lista para merge" "$(estado)"

preparar "$H" OK
check "Notion caído: sale con 3" 3 "$(NOTION_CAIDO=1 publicar "$H" 'C1 | descartado | falso positivo')"
check "Notion caído: dice a qué Estado moverla" 1 "$(grep -c 'a Lista para merge: muévela tú' "$tmp/salida")"

exit "$fallos"
