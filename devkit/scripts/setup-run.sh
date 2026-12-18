#!/usr/bin/env bash
# Corre `.devkit/setup.sh` del proyecto bajo un timeout obligatorio
# (DEVKIT-451). Lo usa `entrypoint.sh` en cada arranque del contenedor, tras
# clonar el workspace y antes de lanzar los bucles: es la forma en que el
# proyecto instala su propio lenguaje y herramientas (Python, uv, Node...),
# que desde 2.0.0 ya no vienen en la imagen.
#
# Uso: setup-run.sh        (desde cualquier directorio; usa DEVKIT_WS)
#
# Corre como el usuario del contenedor (dev), sin sudo, desde la raíz del
# workspace. No instala paquetes de sistema: esos se declaran en `apt` de
# `.devkit/devkit.toml` y entran en el build de la imagen.
#
# Salida (el arranque la traduce a un aviso y sigue siempre):
#   0    el script pasó, o el proyecto no define `.devkit/setup.sh` (en ese
#        caso no imprime nada: el arranque sigue sin ruido).
#   1    el script falló: terminó con salida distinta de cero antes del
#        límite. Imprime el final de su salida.
#   124  TIMEOUT: no terminó en el límite y se detuvo. Un contenedor que no
#        arranca deja al humano sin forma de entrar a arreglarlo, así que un
#        script colgado nunca puede retener el arranque.
#
# Al revés que verify.sh, un fallo aquí NO corta nada: si el proyecto queda sin
# sus herramientas, lo caza su `verify.sh` en la primera entrega, con un
# mensaje propio.
#
# El script corre sin stdin (un prompt no puede quedarse esperando), con su
# salida en un archivo (un hijo huérfano que conserve la tubería no puede
# colgar este script) y todo su grupo de procesos bajo el timeout: al vencer,
# SIGTERM al grupo y, si sigue vivo tras DEVKIT_SETUP_KILL_AFTER segundos,
# SIGKILL.
#
# Variables, pensadas para las pruebas (no las usa el flujo normal):
#   DEVKIT_WS                    raíz del workspace (por defecto /workspace)
#   DEVKIT_SETUP_TIMEOUT         límite en segundos (600)
#   DEVKIT_SETUP_KILL_AFTER      gracia entre SIGTERM y SIGKILL (10)
set -u
WS="${DEVKIT_WS:-/workspace}"
SETUP_SCRIPT=.devkit/setup.sh

err() { printf 'setup-run: %s\n' "$*" >&2; }
say() { printf 'setup-run: %s\n' "$*"; }

entero_positivo() { [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]; }

limite=${DEVKIT_SETUP_TIMEOUT:-600}
gracia=${DEVKIT_SETUP_KILL_AFTER:-10}
for v in "$limite" "$gracia"; do
  entero_positivo "$v" || { err "configuración interna inválida (\"$v\"): se esperaba un entero positivo de segundos"; exit 1; }
done

[ -f "$WS/$SETUP_SCRIPT" ] || exit 0

salida=$(mktemp) || { err "no pude crear un archivo temporal"; exit 1; }
trap 'rm -f "$salida"' EXIT
say "corriendo $SETUP_SCRIPT (límite $limite s)"
inicio=$SECONDS
(cd "$WS" && exec timeout --kill-after="$gracia" "$limite" bash "$SETUP_SCRIPT" </dev/null >"$salida" 2>&1)
rc=$?
dur=$((SECONDS - inicio))

# 124 es la señal de `timeout`; 137 es SIGKILL tras la gracia. Que el script
# haya salido con 124 por su cuenta no es nuestro timeout: solo cuenta si
# además agotó el tiempo.
if { [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; } && [ "$dur" -ge "$limite" ]; then
  err "TIMEOUT: $SETUP_SCRIPT no terminó en el límite de $limite s y se detuvo a los $dur s."
  err "Revisa si espera red, git o un prompt. El contenedor sigue arrancando sin sus herramientas."
  if [ -s "$salida" ]; then
    err "Final de la salida hasta el corte:"
    tail -n 40 "$salida" >&2
  else
    err "El script no escribió nada antes del corte."
  fi
  exit 124
fi

if [ "$rc" -ne 0 ]; then
  err "$SETUP_SCRIPT falló (salida $rc tras $dur s). El contenedor sigue arrancando; si faltan herramientas, lo dirá verify.sh. Final de la salida:"
  tail -n 40 "$salida" >&2
  exit 1
fi

say "$SETUP_SCRIPT pasó en $dur s"
exit 0
