#!/usr/bin/env bash
# Autoprueba de la orden de verificación de la skill `task-fix` (DEVKIT-539).
# Toma de la skill cada línea que llama a `verify-run.sh`, cambia `<copia>` por
# la ruta de una copia de trabajo y la ejecuta, con `/workspace` en otra rama.
# Aquí `/workspace` es un repo de prueba que se pasa como `DEVKIT_WS` heredado:
# la orden de la skill debe imponerse sobre él.
#
# Uso: task-fix-test.sh
set -u
aqui=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
skill="$aqui/../agents/skills/task-fix/SKILL.md"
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

# main sin error; la rama de la card trae un `.sh` roto y vive en un worktree.
ws="$tmp/ws"
copia="$tmp/copia"
git init -q "$ws"
git -C "$ws" symbolic-ref HEAD refs/heads/main
git -C "$ws" config user.email prueba@example.invalid
git -C "$ws" config user.name prueba
mkdir "$ws/.devkit"
# shellcheck disable=SC2016
printf '%s\n' 'for f in *.sh; do bash -n "$f" || exit 1; done' >"$ws/.devkit/verify.sh"
echo 'echo hola' >"$ws/app.sh"
git -C "$ws" add -A
git -C "$ws" commit -qm base
git -C "$ws" worktree add -q -b fix/card "$copia"
echo 'if then' >"$copia/app.sh"
git -C "$copia" commit -qam roto

# correr <orden>: la ejecuta como la recibe el corrector, parado en /workspace.
correr() {
  (cd "$ws" && DEVKIT_WS="$ws" DEVKIT_SCRIPTS_DIR="$aqui" bash -c "$1" >"$tmp/salida" 2>&1)
  echo $?
}

mapfile -t ordenes < <(grep -E '/verify-run\.sh"' "$skill" | sed -E 's/^[[:space:]]+//')
check "la skill llama a verify-run.sh en el paso 6 y al mezclar main" 2 "${#ordenes[@]}"

# Control: sin DEVKIT_WS en la orden, el caso pasa en verde y no probaría nada.
# shellcheck disable=SC2016
check "control: la orden sin DEVKIT_WS no ve el error de la copia" 0 \
  "$(correr '"$DEVKIT_SCRIPTS_DIR/verify-run.sh"')"

for i in "${!ordenes[@]}"; do
  orden=${ordenes[$i]//<copia>/$copia}
  check "orden $((i + 1)) de la skill: sale con 1 por el .sh roto de la copia" 1 "$(correr "$orden")"
  check "orden $((i + 1)) de la skill: el error es el de la copia" 1 \
    "$(grep -c 'verify.sh falló' "$tmp/salida")"
done

exit "$fallos"
