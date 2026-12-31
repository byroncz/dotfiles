#!/usr/bin/env bash
# Verificación local de DEVKIT antes de abrir el PR (DEVKIT-448). task-submit.sh
# la corre desde la raíz del workspace; salir con distinto de cero detiene la
# entrega. Aquí: `bash -n` sobre cada `.sh` versionado o nuevo (sin ignorados).
# Las autopruebas las corre CI en cada PR (DEVKIT-488); aquí solo corren como
# respaldo, si el repo no tiene un workflow de `pull_request` (DEVKIT-504). El
# límite de tiempo lo pone verify-run.sh (`verify_timeout` en devkit.toml).
# `terraform fmt`, `terraform validate`, `terraform plan` y `actionlint` solo
# corren en CI: la imagen no los trae.
set -u
fallo=0
while IFS= read -r f; do
  [ -f "$f" ] || continue
  if ! salida=$(bash -n "$f" 2>&1); then
    printf 'bash -n falló en %s:\n%s\n' "$f" "$salida" >&2
    fallo=1
  fi
done < <(git ls-files --cached --others --exclude-standard -- '*.sh')
[ "$fallo" -eq 0 ] || exit 1 # con un error de sintaxis, probar no aporta
if DEVKIT_WS="$PWD" bash devkit/scripts/ci-pr.sh hay; then
  echo "verify: hay CI de pull request; las autopruebas corren allá"
  exit 0
fi
exec bash .devkit/autopruebas.sh
