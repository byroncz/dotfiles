#!/usr/bin/env bash
# Autoprueba de pr-solape.sh (DEVKIT-647) sobre un repo de prueba en un
# directorio temporal y un doble de `gh` que registra cada llamada. Cubre además
# el modo `--pr` (DEVKIT-658), que no mira el repo.
#
# Uso: pr-solape-test.sh
set -u
aqui=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
fallos=0

check() {  # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado %q, obtenido %q\n' "$1" "$2" "$3"
    fallos=1
  fi
}

# main con tres archivos; la rama de la card comitea un cambio en `app.sh`.
ws="$tmp/ws"
g() { git -C "$ws" -c user.name=prueba -c user.email=prueba@example.invalid "$@"; }
git init -q "$ws"
g symbolic-ref HEAD refs/heads/main
echo uno >"$ws/app.sh"
echo dos >"$ws/otro.sh"
echo tres >"$ws/viejo.sh"
g add -A
g commit -qm base --no-gpg-sign
g update-ref refs/remotes/origin/main HEAD
g checkout -qb feat/DEVKIT-1-propia
echo cambio >>"$ws/app.sh"
g commit -qam cambio --no-gpg-sign

cat >"$tmp/gh-doble" <<'DOBLE'
#!/usr/bin/env bash
echo "$*" >>"$GH_LLAMADAS"
if [ -n "${GH_CAIDO:-}" ]; then
  echo "error connecting to api.github.com" >&2
  exit 1
fi
cat "$GH_LISTA"
DOBLE
chmod +x "$tmp/gh-doble"

pr() {  # pr <número> <rama> <archivo>...: un PR como lo entrega `gh`
  local numero=$1 rama=$2
  shift 2
  jq -cn --argjson n "$numero" --arg r "$rama" \
    '{number: $n, headRefName: $r, files: [$ARGS.positional[] | {path: .}]}' --args "$@"
}
abiertos() {  # abiertos <pr>...: lo que responde `gh pr list`
  printf '%s\n' "$@" | jq -cs . >"$tmp/lista"
}
# correr [argumento]...: deja stdout en `salida`, stderr en $tmp/err, el código en `rc` y las
# llamadas al doble en $tmp/llamadas.
correr() {
  : >"$tmp/llamadas"
  salida=$(DEVKIT_WS="${WS_PRUEBA:-$ws}" DEVKIT_GH_BIN="$tmp/gh-doble" GH_LISTA="$tmp/lista" \
    GH_LLAMADAS="$tmp/llamadas" bash "$aqui/pr-solape.sh" "$@" 2>"$tmp/err")
  rc=$?
}
caso() {  # caso <nombre> <salida esperada>: corre y espera salir con 0
  correr
  check "$1: sale con 0" 0 "$rc"
  check "$1: salida" "$2" "$salida"
}

abiertos "$(pr 7 fix/DEVKIT-2-otra app.sh nuevo.sh)"
caso "un PR sobre el mismo archivo" "#7 DEVKIT-2 app.sh"
check "una sola llamada a gh" \
  "pr list --state open --limit 100 --json number,headRefName,files" "$(cat "$tmp/llamadas")"

abiertos "$(pr 7 fix/DEVKIT-2-otra otro.sh)"
caso "ningún PR sobre el mismo archivo" ""

abiertos
caso "sin PR abiertos" ""

abiertos "$(pr 8 feat/DEVKIT-1-propia app.sh)"
caso "solo el PR de la propia rama" ""

abiertos "$(pr 12 devkit/template-1.2.0 app.sh)" "$(pr 7 fix/DEVKIT-2-otra app.sh)"
caso "rama sin Clave, y orden por número de PR" \
  "#7 DEVKIT-2 app.sh
#12 devkit/template-1.2.0 app.sh"

# Sin comitear: modificado, preparado, nuevo en un directorio nuevo y con
# espacio y tilde, y movido.
echo cambio >>"$ws/otro.sh"
abiertos "$(pr 7 fix/DEVKIT-2-otra otro.sh)"
caso "un archivo sin comitear" "#7 DEVKIT-2 otro.sh"
g add otro.sh
caso "un archivo preparado sin comitear" "#7 DEVKIT-2 otro.sh"

mkdir "$ws/dir"
echo x >"$ws/dir/guía nueva.md"
abiertos "$(pr 7 fix/DEVKIT-2-otra "dir/guía nueva.md")"
caso "un archivo nuevo con espacio y tilde" "#7 DEVKIT-2 dir/guía nueva.md"

g mv viejo.sh movido.sh
abiertos "$(pr 7 fix/DEVKIT-2-otra viejo.sh)"
caso "un archivo movido, por su nombre viejo" "#7 DEVKIT-2 viejo.sh"

abiertos "$(pr 7 fix/DEVKIT-2-otra app.sh)"
GH_CAIDO=1 correr
check "gh caído: sale con 1" 1 "$rc"
check "gh caído: no imprime coincidencias" "" "$salida"
check "gh caído: lo dice por stderr" 1 "$(grep -c 'pr-solape.sh: gh no pudo' "$tmp/err")"
check "gh caído: una sola llamada" 1 "$(wc -l <"$tmp/llamadas" | tr -d ' ')"


# --- --pr (DEVKIT-658) --------------------------------------------------------
# El directorio no es un repo: si el modo `--pr` mirara la rama o el árbol,
# fallaría.
mkdir "$tmp/sin-repo"
export WS_PRUEBA="$tmp/sin-repo"
caso_pr() {  # caso_pr <nombre> <salida esperada>: corre `--pr 9` y espera 0
  correr --pr 9
  check "--pr, $1: sale con 0" 0 "$rc"
  check "--pr, $1: salida" "$2" "$salida"
}

abiertos "$(pr 7 fix/DEVKIT-2-otra app.sh nuevo.sh)" "$(pr 9 feat/DEVKIT-3-pedida app.sh)"
caso_pr "una coincidencia" "#7 DEVKIT-2 app.sh"
check "--pr: una sola llamada a gh" \
  "pr list --state open --limit 100 --json number,headRefName,files" "$(cat "$tmp/llamadas")"

abiertos "$(pr 7 fix/DEVKIT-2-otra otro.sh)" "$(pr 9 feat/DEVKIT-3-pedida app.sh)"
caso_pr "ninguna coincidencia" ""

abiertos "$(pr 9 feat/DEVKIT-3-pedida app.sh otro.sh)"
caso_pr "el propio PR excluido" ""

# Con la rama actual en la lista, ese PR también cuenta: solo se excluye el 9.
abiertos "$(pr 9 feat/DEVKIT-3-pedida "dir/guía nueva.md" app.sh)" \
  "$(pr 12 feat/DEVKIT-1-propia app.sh)" "$(pr 7 fix/DEVKIT-2-otra "dir/guía nueva.md")"
WS_PRUEBA="$ws" caso_pr "sobre la rama de otro PR" \
  "#7 DEVKIT-2 dir/guía nueva.md
#12 DEVKIT-1 app.sh"

abiertos "$(pr 7 fix/DEVKIT-2-otra app.sh)"
correr --pr 9
check "--pr que no está abierto: sale con 1" 1 "$rc"
check "--pr que no está abierto: no imprime coincidencias" "" "$salida"
check "--pr que no está abierto: lo dice por stderr" 1 "$(grep -c 'el PR 9 no está' "$tmp/err")"

for malo in "" nueve; do
  correr --pr $malo
  check "--pr '$malo': sale con 1" 1 "$rc"
  check "--pr '$malo': no llama a gh" "" "$(cat "$tmp/llamadas")"
done

GH_CAIDO=1 correr --pr 9
check "--pr, gh caído: sale con 1" 1 "$rc"
check "--pr, gh caído: no imprime coincidencias" "" "$salida"
check "--pr, gh caído: lo dice por stderr" 1 "$(grep -c 'pr-solape.sh: gh no pudo' "$tmp/err")"

exit "$fallos"
