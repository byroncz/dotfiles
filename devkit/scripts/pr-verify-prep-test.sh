#!/usr/bin/env bash
# Autoprueba de `pr-verify-prep.sh` (DEVKIT-656). `gh` y `notion.sh` son dobles
# que anotan cada llamada; git es real, sobre un repo temporal cuyo origin
# publica el PR en `refs/pull/7/head`.
#
# Uso: pr-verify-prep-test.sh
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

# --- El repo -----------------------------------------------------------------
ws="$tmp/ws"
g() { git -C "$ws" -c user.name=test -c user.email=test@example.com "$@"; }
commit() { g add -A && g commit -q --no-gpg-sign -m "$1"; }
git init -q --bare "$tmp/origin.git"
git init -q "$ws"
g checkout -q -b main
mkdir "$ws/.devkit"
echo 'project = "DEVKIT"' >"$ws/.devkit/devkit.toml"
echo base >"$ws/base.txt"
commit base
g remote add origin "$tmp/origin.git"
g push -q origin main
g checkout -q -b rama
printf 'uno\ndos\ntres\n' >"$ws/nuevo.txt"
echo cambiado >"$ws/base.txt"
commit cambio
H=$(g rev-parse HEAD)
g push -q origin rama:refs/pull/7/head
g checkout -q main

# --- Los dobles --------------------------------------------------------------
# El de gh va también en PATH como `gh`: una llamada que se salte DEVKIT_GH_BIN
# queda anotada igual.
mkdir "$tmp/bin" "$tmp/wt"
cat >"$tmp/bin/gh" <<'FIN'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$LLAMADAS"
case "$1 $2" in
  "pr view")
    [ -z "${GH_SIN_VIEW:-}" ] || exit 1
    cat "$PR_JSON" ;;
  "pr checks")
    [ -z "${GH_SIN_CHECKS:-}" ] || { echo "HTTP 502" >&2; exit 1; }
    [ -z "${GH_NINGUN_CHECK:-}" ] || { echo "no checks reported on the 'rama' branch" >&2; exit 1; }
    cat "$CHECKS_JSON"
    exit 8 ;;  # como gh con un check pendiente
  *) exit 1 ;;
esac
FIN
cat >"$tmp/bin/notion" <<'FIN'
#!/usr/bin/env bash
printf 'notion %s\n' "$*" >>"$LLAMADAS"
[ "${NOTION_SIN:-}" != "$1" ] || exit 1
case "$1" in
  card) jq -nc --arg e "${CARD_ESTADO:-Lista para merge}" \
    '{id: "card-1", titulo: "Hace algo", estado: $e}' ;;
  contenido) printf '## Objetivo\nQue haga algo.\n## Criterios de aceptación\n- uno\n## Notas\n- nota interna\n' ;;
  criterios) printf 'Primer criterio\nSegundo criterio\n' ;;
  *) exit 1 ;;
esac
FIN
chmod +x "$tmp/bin/gh" "$tmp/bin/notion"
export PR_JSON="$tmp/pr.json" CHECKS_JSON="$tmp/checks.json" LLAMADAS="$tmp/llamadas" TODAS="$tmp/todas"
: >"$TODAS"
cat >"$CHECKS_JSON" <<'FIN'
[{"name":"autopruebas","bucket":"pass","link":"https://ci/1"},
 {"name":"linters","bucket":"fail","link":"https://ci/2"},
 {"name":"lento","bucket":"pending","link":"https://ci/3"}]
FIN

# --- El PR -------------------------------------------------------------------
V=0000000000000000000000000000000000000000   # head anterior al actual
informe1="<!-- devkit-review sha=$V verdict=CAMBIOS -->
Informe primero
<!-- devkit-findings -->
H1 | alta | a:1 | falla | arreglar
| H2 | media | b:2 | falla | arreglar |
<!-- /devkit-findings -->"
informe2="<!-- devkit-review sha=$H verdict=OK -->
Informe segundo, con H9 citado fuera del bloque
H9 | no es un hallazgo
<!-- devkit-findings -->
H3 | baja | c:3 | falla | arreglar
H1 | baja | a:1 | sigue | arreglar
<!-- /devkit-findings -->"
fix1="<!-- devkit-fix sha=$H review=$V -->
<!-- devkit-fixes -->
H1 | atendido | abc1234
<!-- /devkit-fixes -->"

# preparar [<filtro jq sobre el PR>]: el PR verificable, con ese cambio.
preparar() {
  jq -n --arg h "$H" --arg i1 "$informe1" --arg i2 "$informe2" --arg f "$fix1" '{
    title: "feat(DEVKIT-9): algo", state: "OPEN", isDraft: false, headRefOid: $h,
    body: "## Qué cambia\nCuerpo del PR.",
    reviews: [{submittedAt: "T3", body: $i2}, {submittedAt: "T1", body: $i1},
              {submittedAt: "T4", body: "Review humana sin marcador"}],
    comments: [{createdAt: "T2", body: $f}, {createdAt: "T5", body: "Comentario suelto"}]
  }' | jq "${1:-.}" >"$PR_JSON"
}

wt="$tmp/wt/devkit-verify-7"
# correr [<número>]: imprime el código de salida; deja stdout en $tmp/salida y
# stderr en $tmp/error.
correr() {
  : >"$LLAMADAS"
  PATH="$tmp/bin:$PATH" DEVKIT_GH_BIN="$tmp/bin/gh" DEVKIT_NOTION_BIN="$tmp/bin/notion" \
    DEVKIT_WS="$ws" DEVKIT_VERIFY_WORKTREE_DIR="$tmp/wt" DEVKIT_VERIFY_DIFF_LINEAS="${TOPE:-}" \
    bash "$aqui/pr-verify-prep.sh" "${1:-7}" >"$tmp/salida" 2>"$tmp/error" </dev/null
  local rc=$?
  cat "$LLAMADAS" >>"$TODAS"
  echo "$rc"
}
contiene() {  # contiene <nombre> <texto>: línea completa del material
  check "$1" si "$(grep -qxF -- "$2" "$tmp/salida" && echo si || echo no)"
}
sin_rastro() {  # sin_rastro <nombre>
  check "$1: no crea nada" "" "$(ls -A "$tmp/wt")"
  check "$1: sin material" "" "$(cat "$tmp/salida")"
  check "$1: dice por qué en stderr" si "$([ -s "$tmp/error" ] && echo si || echo no)"
}

# --- Sale con 3 --------------------------------------------------------------
nada() {  # nada <nombre> <texto del motivo>
  check "$1: sale con 3" 3 "$(correr)"
  sin_rastro "$1"
  check "$1: el motivo" si "$(grep -qF -- "$2" "$tmp/error" && echo si || echo no)"
}
preparar '.state = "MERGED"';  nada "PR mergeado" "no está abierto"
preparar '.state = "CLOSED"';  nada "PR cerrado" "no está abierto"
preparar '.isDraft = true';    nada "PR borrador" "es un borrador"
preparar '.title = "algo sin clave"';       nada "título sin Clave" "no trae una Clave"
preparar '.title = "feat(OTRO-9): algo"';   nada "Clave de otro proyecto" "no trae una Clave"
preparar
for estado in "Revisión automática" "En progreso" "Bloqueada" "Hecha"; do
  CARD_ESTADO=$estado nada "card en $estado" "está en \"$estado\""
done
preparar '.reviews = []';      nada "sin informe" "ningún informe"
preparar '.reviews |= map(select(.submittedAt != "T3"))'
nada "último informe CAMBIOS sobre otro head" "no es OK"
preparar '.reviews += [{submittedAt: "T9", body: "<!-- devkit-review sha=\(.headRefOid) verdict=CAMBIOS -->"}]'
nada "CAMBIOS posterior al OK" "no es OK"
preparar ".headRefOid = \"$V\""; nada "informe OK sobre un head anterior" "no es OK"

# --- Sale con 1 y con 64 -----------------------------------------------------
preparar
falla() {  # falla <nombre> <variable> <valor>
  export "$2=$3"
  check "$1: sale con 1" 1 "$(correr)"
  sin_rastro "$1"
  unset "$2"
}
falla "gh pr view no responde" GH_SIN_VIEW 1
falla "gh pr checks no responde" GH_SIN_CHECKS 1
falla "notion card no responde" NOTION_SIN card
falla "notion contenido no responde" NOTION_SIN contenido
falla "notion criterios no responde" NOTION_SIN criterios
# Sin `project` no se puede decidir si la Clave es del proyecto: es un fallo y
# no un «no hay qué verificar», aunque el título esté bien.
mv "$ws/.devkit/devkit.toml" "$tmp/devkit.toml"
check "sin devkit.toml: sale con 1" 1 "$(correr)"
sin_rastro "sin devkit.toml"
check "sin devkit.toml: el motivo" si \
  "$(grep -qF "no pude leer project de $ws/.devkit/devkit.toml" "$tmp/error" && echo si || echo no)"
mv "$tmp/devkit.toml" "$ws/.devkit/devkit.toml"
check "sin número: sale con 64" 64 "$(bash "$aqui/pr-verify-prep.sh" 2>/dev/null; echo $?)"
check "número que no es número: sale con 64" 64 "$(correr "../7")"

# --- Hay qué verificar -------------------------------------------------------
preparar
check "sale con 0" 0 "$(correr)"
check "worktree en el head" "$H" "$(git -C "$wt" rev-parse HEAD 2>/dev/null)"
check "worktree suelto" HEAD "$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)"
check "registro de mutaciones vacío" "si vacío" \
  "$([ -f "$wt.mutaciones" ] && [ ! -s "$wt.mutaciones" ] && echo "si vacío" || echo no)"

contiene "Clave de la card" "Clave: DEVKIT-9"
contiene "título de la card" "Título: Hace algo"
contiene "Objetivo" "Que haga algo."
contiene "CA1" "- CA1: Primer criterio"
contiene "CA2" "- CA2: Segundo criterio"
check "sin las Notas de la card" no "$(grep -qF 'nota interna' "$tmp/salida" && echo si || echo no)"
contiene "título del PR" "Título: feat(DEVKIT-9): algo"
contiene "head del PR" "Head: $H"
contiene "cuerpo del PR" "Cuerpo del PR."
contiene "archivo modificado" "- base.txt"
contiene "archivo nuevo" "- nuevo.txt"
check "informes y respuestas en orden" \
  "Informe devkit-review (T1),Respuesta devkit-fix (T2),Informe devkit-review (T3)" \
  "$(sed -nE 's/^### ((Informe|Respuesta) .*)/\1/p' "$tmp/salida" | paste -sd, -)"
contiene "cuerpo del primer informe" "Informe primero"
contiene "cuerpo de la respuesta" "H1 | atendido | abc1234"
check "sin reviews ni comentarios sin marcador" no \
  "$(grep -qE 'Review humana|Comentario suelto' "$tmp/salida" && echo si || echo no)"
contiene "hallazgos a rehacer" "Hallazgos a rehacer: H1 H2 H3"
contiene "check que pasó" "- autopruebas: pass https://ci/1"
contiene "check que falló" "- linters: fail https://ci/2"
contiene "check en curso" "- lento: pending (sigue en curso) https://ci/3"
contiene "ruta del worktree" "$wt"
contiene "diff: línea añadida" "+tres"
contiene "diff: línea cambiada" "+cambiado"
check "diff entero: sin aviso" no "$(grep -qF 'quedaron fuera' "$tmp/salida" && echo si || echo no)"

# Una segunda corrida reemplaza el worktree y vacía el registro.
echo basura >"$wt/basura.txt"
echo "mutación anterior" >"$wt.mutaciones"
check "segunda corrida: sale con 0" 0 "$(correr)"
check "segunda corrida: worktree nuevo" no "$([ -e "$wt/basura.txt" ] && echo si || echo no)"
check "segunda corrida: registro vacío" 0 "$(wc -c <"$wt.mutaciones" | tr -d ' ')"

total=$(git -C "$ws" diff "main...$H" | wc -l | tr -d ' ')
check "diff con tope: sale con 0" 0 "$(TOPE=5 correr)"
check "diff con tope: líneas mostradas" 5 \
  "$(sed -n '/^````diff$/,/^````$/p' "$tmp/salida" | sed '1d;$d' | wc -l | tr -d ' ')"
check "diff con tope: cuántas quedaron fuera" si \
  "$(grep -qF "(quedaron fuera $((total - 5)) líneas del diff" "$tmp/salida" && echo si || echo no)"

preparar '.reviews |= map(select(.submittedAt == "T3") | .body |= sub("<!-- devkit-findings -->(.|\n)*"; ""))'
check "sin hallazgos ni checks: sale con 0" 0 "$(GH_NINGUN_CHECK=1 correr)"
contiene "Hallazgos: ninguno" "Hallazgos a rehacer: ninguno"
contiene "PR sin checks" "(el PR no tiene ningún check)"

# --- Solo lee ----------------------------------------------------------------
check "gh: solo pr view y pr checks" "" "$(grep '^gh ' "$TODAS" | grep -vE '^gh pr (view|checks) ')"
check "notion: solo card, contenido y criterios" "" \
  "$(grep '^notion ' "$TODAS" | grep -vE '^notion (card|contenido|criterios) ')"
check "los dobles recibieron llamadas" si \
  "$(grep -q '^gh pr view ' "$TODAS" && grep -q '^notion criterios ' "$TODAS" && echo si || echo no)"

exit "$fallos"
