#!/usr/bin/env bash
# Sube sandbox.local a Dropbox cada 60 s, solo si hubo cambios.
#   $1 directorio local   $2 remoto rclone (ej. dropbox:devkit/sandbox.local)
# Una sola dirección: el contenedor escribe, Dropbox recibe. --backup-dir
# guarda en Dropbox lo que se borre localmente, por fecha del día del Mac
# (TZ, DEVKIT-64): el corte de día es el suyo, no UTC.
set -u
local_dir="$1"; remote="$2"
stamp="$local_dir/.last-sync"
[ -f "$stamp" ] || touch -d '1970-01-01' "$stamp"
# DEVKIT-478: .last-sync sobrevive en el volumen, así que solo avanza si la
# subida termina bien; si no, lo que falló no se reintentaría tras recrear. La
# hora se toma antes de subir, para no perder lo escrito durante la subida, y
# fuera de $local_dir: un temporal ahí cambiaría la fecha del directorio y se
# subiría sin fin. Va un segundo atrás porque `-newer` es estricto y el kernel
# repite la misma fecha dentro de un tic: ante la duda se sube de nuevo, que es
# gratis; un archivo no detectado se perdería.
mark="$(mktemp)"
while true; do
  if [ -n "$(find "$local_dir" -newer "$stamp" -not -name '.last-sync' -print -quit 2>/dev/null)" ]; then
    touch -d "-1 second" "$mark"
    if rclone sync "$local_dir" "$remote" \
      --exclude '.last-sync' --exclude '.restored' \
      --backup-dir "${remote%/*}/.trash/$(date +%Y%m%d)" \
      --transfers 2 --checkers 4 --quiet
    then
      touch -r "$mark" "$stamp"
    else
      echo "$(date +%FT%T%:z) sync falló" >&2
    fi
  fi
  sleep 60
done
