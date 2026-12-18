#!/usr/bin/env bash
# ---------------------------------------------------------------------------
#  Verificación local de este proyecto, antes de abrir cada PR.
#
#  Este archivo es TUYO: el devkit lo dejó aquí al crear el proyecto, y desde
#  ahora lo mantiene el proyecto, con revisión como cualquier otro código. El
#  devkit no sabe qué lenguaje usas ni qué herramientas tienes; solo lo corre.
#
#  Cómo lo usa el devkit:
#    - `task-submit` lo ejecuta con bash desde la raíz del repo antes de
#      comitear y subir la rama. Si sale con un código distinto de cero, la
#      entrega se detiene y se muestra su salida.
#    - Corre bajo un tiempo máximo (por defecto 600 s, tope 1800 s). Para
#      cambiarlo, declara `verify_timeout = <segundos>` en `.devkit/devkit.toml`.
#    - Sin stdin: no pidas nada por teclado.
#
#  Qué poner aquí: lo que tu proyecto necesita para estar sano antes de
#  revisarse. Cuanto más corto, mejor: las pruebas largas conviene dejarlas
#  al CI. Imprime los errores en stderr y termina con distinto de cero.
# ---------------------------------------------------------------------------
set -u
fallo=0

# --- Piso mínimo: sintaxis de los scripts de shell ------------------------
# `bash -n` lee cada `.sh` sin ejecutarlo y avisa si no es válido. Cubre los
# archivos versionados y los nuevos (sin los ignorados por git).
while IFS= read -r f; do
  [ -f "$f" ] || continue
  if ! salida=$(bash -n "$f" 2>&1); then
    printf 'bash -n falló en %s:\n%s\n' "$f" "$salida" >&2
    fallo=1
  fi
done < <(git ls-files --cached --others --exclude-standard -- '*.sh')

# --- Linters y pruebas del proyecto ---------------------------------------
# Agrega aquí lo que uses y asegúrate de que esté instalado en el contenedor
# (paquete de sistema en `apt` de `.devkit/devkit.toml`, o instalado en el
# arranque del proyecto). Ejemplos, descomenta lo que aplique:
#
#   Python (con uv, ruff y pytest instalados):
#     uv run ruff check . || fallo=1
#     uv run ruff format --check . || fallo=1
#     uv run pytest -q || fallo=1
#
#   Node:
#     npm run lint || fallo=1
#     npm test --silent || fallo=1
#
#   SQL / dbt:
#     dbt parse || fallo=1

exit "$fallo"
