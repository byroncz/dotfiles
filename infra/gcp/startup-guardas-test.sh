#!/usr/bin/env bash
# Prueba de la prueba (DEVKIT-616): sobre una copia de startup.sh quita una
# guarda por vez y exige que startup-test.sh falle en el caso que la cubre.
# Uso: bash infra/gcp/startup-guardas-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fallos=0

sin_guarda() {  # sin_guarda <guarda> <expresión sed> <caso que debe fallar>
  local copia="$tmp/startup.sh" falla=""
  # Un sed que no coincide, o que rompe la sintaxis, no cuenta como éxito.
  sed "$2" "$aqui/startup.sh" > "$copia"
  if cmp -s "$aqui/startup.sh" "$copia"; then
    falla="la alteración no cambió startup.sh"
  elif ! bash -n "$copia"; then
    falla="la copia alterada no pasa bash -n"
  elif DEVKIT_STARTUP_SH="$copia" bash "$aqui/startup-test.sh" > "$tmp/salida" 2>&1; then
    falla="startup-test.sh pasó sin la guarda"
  elif ! grep -qxF "FALLA $3" "$tmp/salida"; then
    falla="no falló el caso: $3"
  fi
  if [ -z "$falla" ]; then
    echo "ok    $1"
  else
    echo "FALLA $1: $falla"; fallos=1
  fi
}

sin_guarda "sin la escritura de la línea" \
  '/printf "%s\\n" "\$2" >> "\$1"/s/printf "%s\\n" "\$2" >> "\$1"/:/' \
  "sin .bashrc: nace con la línea, sin expandir"
sin_guarda "reemplaza el archivo en vez de agregar" \
  '/printf "%s\\n" "\$2" >> "\$1"/s/>>/>/' \
  ".bashrc sin salto de línea final: conserva lo que había"
sin_guarda "sin el salto de línea previo" \
  '/|| echo >> "\$1"/d' \
  ".bashrc sin salto de línea final: conserva lo que había"
sin_guarda "escribe sin runuser" \
  's/^runuser -u "\$DEVKIT_USER" -- sh -c/sh -c/' \
  "sin .bashrc: se escribe como el usuario"
sin_guarda "no mira si la línea ya está" \
  '/grep -qF \.devkit\/bin/d' \
  "tres arranques: una sola línea"
sin_guarda "el fallo no pasa a aviso" \
  '/"\$linea_path" ||$/s/ ||$//; /echo "devkit-startup: no se pudo poner/d' \
  "no puede escribir .bashrc, dev creado: levanta igual: salió con error"

exit "$fallos"
