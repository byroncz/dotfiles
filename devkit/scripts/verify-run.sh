#!/usr/bin/env bash
# Corre `.devkit/verify.sh` del proyecto bajo un timeout obligatorio
# (DEVKIT-449). Lo usan `task-submit.sh` y la skill `task-fix`: la
# verificación local es código del proyecto, y un script mal escrito o una
# red lenta no pueden dejar al agente esperando sin límite (caso de origen:
# tres lanzamientos de ITSC-445 bloqueados 25 a 40 minutos por operaciones de
# git colgadas).
#
# Uso: verify-run.sh        (desde cualquier directorio; usa DEVKIT_WS)
#
# El límite lo declara el proyecto con `verify_timeout = <segundos>` en
# `.devkit/devkit.toml`; el template impone un tope que el proyecto no puede
# superar (si declara más, se usa el tope y se avisa). Sin la clave rige el
# valor por defecto. Un valor que no sea un entero positivo se ignora con aviso:
# nunca equivale a "sin límite".
#
# Salida:
#   0    la verificación pasó, o el proyecto no define `.devkit/verify.sh`.
#   1    la verificación falló de verdad: el script terminó con salida distinta
#        de cero antes del límite. Imprime su salida completa.
#   124  TIMEOUT: el script no terminó en el límite y se detuvo. No es una
#        verificación en rojo, es una que no acabó; el mensaje lo dice, con el
#        límite y lo que duró, y muestra el final de la salida hasta el corte.
#
# El script corre sin stdin (un prompt interactivo no puede quedarse esperando),
# con su salida en un archivo (un proceso hijo huérfano que conserve la tubería
# abierta no puede colgar este script) y con todo su grupo de procesos bajo el
# timeout: al vencer, SIGTERM al grupo y, si sigue vivo tras
# DEVKIT_VERIFY_KILL_AFTER segundos, SIGKILL.
#
# Variables, pensadas para las pruebas (no las usa el flujo normal):
#   DEVKIT_WS                      raíz del workspace (por defecto /workspace)
#   DEVKIT_VERIFY_TIMEOUT_DEFAULT  límite si el proyecto no declara (600)
#   DEVKIT_VERIFY_TIMEOUT_MAX      tope del template (1800)
#   DEVKIT_VERIFY_KILL_AFTER       gracia entre SIGTERM y SIGKILL (10)
set -u
WS="${DEVKIT_WS:-/workspace}"
VERIFY_SCRIPT=.devkit/verify.sh
TOML="$WS/.devkit/devkit.toml"

err() { printf 'verify-run: %s\n' "$*" >&2; }
say() { printf 'verify-run: %s\n' "$*"; }

entero_positivo() { [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]; }

# Una variable de entorno inválida es un error de quien invoca, no del
# proyecto: se rechaza en vez de caer en silencio a otro valor.
por_defecto=${DEVKIT_VERIFY_TIMEOUT_DEFAULT:-600}
tope=${DEVKIT_VERIFY_TIMEOUT_MAX:-1800}
gracia=${DEVKIT_VERIFY_KILL_AFTER:-10}
for v in "$por_defecto" "$tope" "$gracia"; do
  entero_positivo "$v" || { err "configuración interna inválida (\"$v\"): se esperaba un entero positivo de segundos"; exit 1; }
done
[ "$por_defecto" -le "$tope" ] || por_defecto=$tope

if [ ! -f "$WS/$VERIFY_SCRIPT" ]; then
  say "no hay $VERIFY_SCRIPT; no se verifica nada del proyecto antes de entregar"
  exit 0
fi

# --- El límite: declarado, por defecto o acotado al tope ---------------------
limite=$por_defecto origen="por defecto del template"
if [ -f "$TOML" ]; then
  # Solo la tabla [devkit] (o claves de primer nivel) y con sangría permitida:
  # TOML válido no exige la clave pegada al margen, y una clave de otra tabla
  # no es del proyecto (H2 de DEVKIT-449). Un comentario al final del
  # encabezado (`[devkit] # config`) se quita antes de comparar (H4).
  linea=$(awk '
    BEGIN { en = 1 }
    /^[[:space:]]*\[/ { t = $0; sub(/#.*/, "", t); gsub(/[[:space:]]/, "", t); en = (t == "[devkit]"); next }
    en && /^[[:space:]]*verify_timeout[[:space:]]*=/ { print; exit }
  ' "$TOML")
  if [ -n "$linea" ]; then
    declarado=${linea#*=}
    # Quita un comentario al final de la línea y los espacios sobrantes.
    declarado=${declarado%%#*}
    declarado=${declarado//[[:space:]]/}
    if ! entero_positivo "$declarado"; then
      err "verify_timeout en .devkit/devkit.toml no es un entero positivo de segundos (\"$declarado\"); uso el valor por defecto, $por_defecto s"
    elif [ "$declarado" -gt "$tope" ]; then
      err "verify_timeout = $declarado s supera el tope del template ($tope s); uso el tope"
      limite=$tope origen="tope del template; el proyecto declaró $declarado s"
    else
      limite=$declarado origen="verify_timeout de .devkit/devkit.toml"
    fi
  fi
fi

# --- Ejecución bajo timeout ---------------------------------------------------
salida=$(mktemp) || { err "no pude crear un archivo temporal"; exit 1; }
trap 'rm -f "$salida"' EXIT
say "corriendo $VERIFY_SCRIPT (límite $limite s: $origen)"
inicio=$SECONDS
(cd "$WS" && exec timeout --kill-after="$gracia" "$limite" bash "$VERIFY_SCRIPT" </dev/null >"$salida" 2>&1)
rc=$?
dur=$((SECONDS - inicio))

# 124 es la señal de `timeout`; 137 es SIGKILL tras la gracia. Que el script
# haya salido con 124 por su cuenta (un `timeout` propio por dentro) no es
# nuestro timeout: solo cuenta si además agotó el tiempo.
if { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && [ "$dur" -ge "$limite" ]; then
  err "TIMEOUT: $VERIFY_SCRIPT no terminó en el límite de $limite s y se detuvo a los $dur s."
  err "No es una verificación que falló: el script se colgó o tarda más de lo declarado. Revisa si espera red, git o un prompt; si de verdad tarda más, sube verify_timeout en .devkit/devkit.toml (tope del template: $tope s)."
  if [ -s "$salida" ]; then
    err "Final de la salida hasta el corte:"
    tail -n 40 "$salida" >&2
  else
    err "El script no escribió nada antes del corte."
  fi
  exit 124
fi

if [ "$rc" -ne 0 ]; then
  err "$VERIFY_SCRIPT falló (salida $rc tras $dur s):"
  cat "$salida" >&2
  exit 1
fi

say "$VERIFY_SCRIPT pasó en $dur s (límite $limite s)"
exit 0
