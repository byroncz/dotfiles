#!/usr/bin/env bash
# Deja `.devkit/verify.sh` por defecto en un proyecto nuevo (DEVKIT-447).
#
# Tras DEVKIT-448 la verificación local es código del proyecto: `task-submit`
# corre `.devkit/verify.sh` si existe y, si no, no verifica nada. Un proyecto
# nuevo no puede nacer sin red, así que el arranque (`entrypoint.sh`, que es
# quien crea `.devkit/devkit.toml` porque `new-project.sh` no toca el repo)
# copia aquí la plantilla `agents/verify.template.sh` del template.
#
# Uso: verify-seed.sh <workspace> <directorio-del-template>
#
# Nunca pisa un `.devkit/verify.sh` que ya exista: desde que se crea, el
# archivo es del proyecto. Sale con 0 si lo dejó o ya estaba, y con 1 si falta
# la plantilla.
set -eu
ws="${1:?uso: verify-seed.sh <workspace> <directorio-del-template>}"
template="${2:?uso: verify-seed.sh <workspace> <directorio-del-template>}"

destino="$ws/.devkit/verify.sh"
origen="$template/agents/verify.template.sh"

[ -f "$origen" ] || { echo "verify-seed: falta la plantilla $origen" >&2; exit 1; }
if [ -e "$destino" ]; then
  echo "verify-seed: ya existe .devkit/verify.sh; no se toca"
  exit 0
fi
mkdir -p "$ws/.devkit"
cp "$origen" "$destino"
chmod 0755 "$destino"
echo "verify-seed: .devkit/verify.sh por defecto creado (bash -n sobre los .sh del repo); edítalo para sumar los linters y pruebas del proyecto"
