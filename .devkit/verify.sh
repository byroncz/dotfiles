#!/usr/bin/env bash
# Verificación local de DEVKIT antes de abrir el PR (DEVKIT-448). task-submit.sh
# la corre desde la raíz del workspace; salir con distinto de cero detiene la
# entrega. Aquí: `bash -n` sobre cada `.sh` versionado o nuevo (sin ignorados).
# Las pruebas largas (`devkit-run.sh --test`, etc.) las corre el revisor y CI.
set -u
fallo=0
while IFS= read -r f; do
  [ -f "$f" ] || continue
  if ! salida=$(bash -n "$f" 2>&1); then
    printf 'bash -n falló en %s:\n%s\n' "$f" "$salida" >&2
    fallo=1
  fi
done < <(git ls-files --cached --others --exclude-standard -- '*.sh')
exit "$fallo"
