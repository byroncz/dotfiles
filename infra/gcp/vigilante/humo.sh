#!/usr/bin/env bash
# La prueba de humo de la imagen del vigilante (DEVKIT-564): la construye y la
# usa como job. Necesita Docker: la corre el workflow `imagen-vigilante`, no las
# autopruebas.
# Uso: bash infra/gcp/vigilante/humo.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
raiz="$(cd "$aqui/../../.." && pwd)"
imagen=devkit-vigilante:humo

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FALLA $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/      /'
  fallos=1
}

docker build -t "$imagen" "$aqui" || { echo "FALLA la imagen no se construye"; exit 1; }

plataforma="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$imagen")"
if [ "$plataforma" = linux/amd64 ]; then ok "la imagen es linux/amd64"; else
  falla "plataforma de la imagen" "$plataforma"
fi

if salida="$(docker run --rm "$imagen" bash -c '
  for programa in bash curl jq git gh gcloud awk flock ps; do
    command -v "$programa" || { echo "falta $programa"; exit 1; }
  done
  gh --version && gcloud version' 2>&1)"; then
  ok "trae las herramientas que llama la pasada"
else
  falla "herramientas de la imagen" "$salida"
fi

# sin_configuracion <nombre> [orden]: la pasada sin variables no enciende nada.
sin_configuracion() {
  local salida rc
  salida="$(docker run --rm "$imagen" "${@:2}" 2>&1)"
  rc=$?
  if [ "$rc" = 1 ] && [[ "$salida" == "devkit-vigilante: no enciendo: "* ]]; then
    ok "$1 sin configuración sale con 1 y dice por qué"
  else
    falla "$1 sin configuración (rc=$rc)" "$salida"
  fi
}
sin_configuracion pasada.sh bash /opt/vigilante/pasada.sh
sin_configuracion "la orden por defecto"

if salida="$(docker run --rm --network none -v "$raiz:/repo:ro" "$imagen" \
  bash /repo/infra/gcp/ciclo-test.sh 2>&1)"; then
  ok "ciclo-test.sh pasa dentro de la imagen"
else
  falla "ciclo-test.sh dentro de la imagen" "$salida"
fi

exit "$fallos"
