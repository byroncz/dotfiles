#!/usr/bin/env bash
# Verificación local de DEVKIT antes de abrir el PR (DEVKIT-448). task-submit.sh
# la corre desde la raíz del workspace; salir con distinto de cero detiene la
# entrega. Aquí: `bash -n` sobre cada `.sh` versionado o nuevo (sin ignorados)
# y las autopruebas, las mismas que corre CI (DEVKIT-488). El límite de tiempo
# lo pone verify-run.sh (`verify_timeout` en devkit.toml). `terraform fmt` y
# `actionlint` solo corren en CI: la imagen no los trae.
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
exec bash .devkit/autopruebas.sh
