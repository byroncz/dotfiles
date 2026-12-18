#!/usr/bin/env bash
# Deja `.devkit/setup.sh` comentado en un proyecto nuevo (DEVKIT-451).
#
# `entrypoint.sh` corre `.devkit/setup.sh` del proyecto en cada arranque (ver
# `setup-run.sh`). Un proyecto nuevo nace con la plantilla
# `agents/setup.template.sh` del template: no hace nada hasta que el proyecto
# descomenta lo suyo. Mismo camino que `verify-seed.sh`.
#
# Uso: setup-seed.sh <workspace> <directorio-del-template>
#
# Nunca pisa un `.devkit/setup.sh` que ya exista: desde que se crea, el
# archivo es del proyecto. Sale con 0 si lo dejó o ya estaba, y con 1 si falta
# la plantilla.
set -eu
ws="${1:?uso: setup-seed.sh <workspace> <directorio-del-template>}"
template="${2:?uso: setup-seed.sh <workspace> <directorio-del-template>}"

destino="$ws/.devkit/setup.sh"
origen="$template/agents/setup.template.sh"

[ -f "$origen" ] || { echo "setup-seed: falta la plantilla $origen" >&2; exit 1; }
if [ -e "$destino" ]; then
  echo "setup-seed: ya existe .devkit/setup.sh; no se toca"
  exit 0
fi
mkdir -p "$ws/.devkit"
cp "$origen" "$destino"
chmod 0755 "$destino"
echo "setup-seed: .devkit/setup.sh comentado creado; descomenta lo que tu proyecto necesite instalar al arrancar"
