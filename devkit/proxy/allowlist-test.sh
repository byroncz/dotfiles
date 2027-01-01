#!/usr/bin/env bash
# Autoprueba de allowlist.base (DEVKIT-390): los dominios de los logs de CI
# pasan y las cuentas de Azure ajenas no. tinyproxy compara cada línea con
# fnmatch; `[[ $dominio == $patrón ]]` usa las mismas reglas.
set -u
lista="$(dirname "${BASH_SOURCE[0]}")/allowlist.base"
mapfile -t patrones < <(grep -vE '^[[:space:]]*(#|$)' "$lista")
pruebas=0
fallos=0

permitido() {
  local p
  for p in "${patrones[@]}"; do
    # shellcheck disable=SC2053  # el patrón va sin comillas a propósito
    [[ $1 == $p ]] && return 0
  done
  return 1
}

# esperar <pasa|bloqueado> <dominio>...
esperar() {
  local esperado=$1 d obtenido
  shift
  for d in "$@"; do
    pruebas=$((pruebas + 1))
    obtenido=bloqueado
    ! permitido "$d" || obtenido=pasa
    [ "$obtenido" = "$esperado" ] && continue
    fallos=$((fallos + 1))
    echo "FAIL $d: esperaba $esperado y quedó $obtenido"
  done
}

# Las 140 cuentas que publica `gh api meta` en .domains.actions_inbound.
for n in {0..19} {30..49} {100..199}; do
  esperar pasa "productionresultssa$n.blob.core.windows.net"
done
esperar pasa api.github.com results-receiver.actions.githubusercontent.com

esperar bloqueado \
  productionresultssa.blob.core.windows.net \
  productionresultssaevil.blob.core.windows.net \
  productionresultssa20.blob.core.windows.net \
  productionresultssa50.blob.core.windows.net \
  productionresultssa200.blob.core.windows.net \
  productionresultssa1000.blob.core.windows.net \
  otracuenta.blob.core.windows.net \
  blob.core.windows.net

echo "allowlist: $pruebas pruebas, $fallos fallos"
[ "$fallos" -eq 0 ]
