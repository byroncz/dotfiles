#!/usr/bin/env bash
# Autoprueba de la compuerta de `review-prep.sh` (DEVKIT-662): sin `project`
# legible es un fallo, y con él un PR sin card propia sigue sin revisarse. `gh`
# y `notion.sh` son dobles; los casos terminan antes de usar git, Notion o CI.
#
# Uso: review-prep-test.sh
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

# --- El proyecto y los dobles ------------------------------------------------
ws="$tmp/ws"
toml="$ws/.devkit/devkit.toml"
mkdir -p "$ws/.devkit" "$tmp/wt"
cat >"$tmp/gh" <<'FIN'
#!/usr/bin/env bash
[ "$1 $2" = "pr view" ] || exit 1
jq -nc --arg t "$PR_TITULO" --arg s "$PR_ESTADO" \
  '{title: $t, state: $s, headRefOid: "abc1234", body: "", reviews: [], comments: []}'
FIN
cat >"$tmp/notion" <<'FIN'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$LLAMADAS"
echo '{"id": "card-1", "estado": "En progreso"}'
FIN
chmod +x "$tmp/gh" "$tmp/notion"
export LLAMADAS="$tmp/llamadas" PR_TITULO PR_ESTADO

# correr <título del PR> [<estado del PR>]: imprime el código de salida; deja
# stdout en $tmp/salida y stderr en $tmp/error.
correr() {
  : >"$LLAMADAS"
  PR_TITULO="$1" PR_ESTADO="${2:-OPEN}"
  DEVKIT_GH_BIN="$tmp/gh" DEVKIT_NOTION_BIN="$tmp/notion" DEVKIT_WS="$ws" \
    DEVKIT_REVIEW_WORKTREE_DIR="$tmp/wt" \
    bash "$aqui/review-prep.sh" 7 >"$tmp/salida" 2>"$tmp/error" </dev/null
  echo $?
}

# --- Sin `project`: falla y dice por qué -------------------------------------
sin_project() {  # sin_project <nombre>
  check "$1: sale con 1" 1 "$(correr "feat(DEVKIT-9): algo")"
  check "$1: el motivo" "review-prep: no pude leer project de $toml" "$(cat "$tmp/error")"
  check "$1: sin material" "" "$(cat "$tmp/salida")"
  check "$1: no crea nada" "" "$(ls -A "$tmp/wt")"
  check "$1: no llama a Notion" "" "$(cat "$LLAMADAS")"
}
sin_project "sin devkit.toml"
echo 'template = "1.0.0"' >"$toml"
sin_project "devkit.toml sin project"

# La guarda va después del estado: un PR cerrado no necesita la configuración.
check "PR cerrado sin project: sale con 3" 3 "$(correr "feat(DEVKIT-9): algo" CLOSED)"
check "PR cerrado sin project: el motivo" "PR no abierto" "$(cat "$tmp/salida")"

# --- Con `project`: un PR sin card propia no se revisa -----------------------
echo 'project = "DEVKIT"' >"$toml"
sin_card() {  # sin_card <nombre> <título del PR>
  check "$1: sale con 3" 3 "$(correr "$2")"
  check "$1: el motivo" "sin card que revisar" "$(cat "$tmp/salida")"
}
sin_card "título sin Clave" "algo sin clave"
sin_card "Clave de otro proyecto" "feat(OTRO-9): algo"

# Control: con la Clave propia pasa la compuerta y pregunta por la card.
check "Clave propia: sale con 3" 3 "$(correr "feat(DEVKIT-9): algo")"
check "Clave propia: llega a Notion" "card DEVKIT-9" "$(cat "$LLAMADAS")"

exit "$fallos"
