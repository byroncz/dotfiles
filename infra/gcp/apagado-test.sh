#!/usr/bin/env bash
# Prueba de apagado.sh sin VM ni Docker: `docker`, `ss` y `shutdown` son
# dobles. apagado.sh no llama a `ss`: su doble está para probar que una sesión
# SSH no cambia el resultado. Uso: bash infra/gcp/apagado-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# EN_MARCHA: contenedores `dev` que corren. RC_<nombre> y SALIDA_<nombre>
# (guiones como _) dicen qué responde `--ocioso` en cada uno.
cat > "$tmp/bin/docker" <<'FIN'
#!/usr/bin/env bash
if [ "$1" = ps ]; then
  [ "${PS_FALLA:-0}" = 0 ] || exit 1
  printf '%s\n' $EN_MARCHA
  exit 0
fi
echo "$2" >> "$PREGUNTADOS"
id="${2//-/_}"
rc="RC_$id"; salida="SALIDA_$id"
printf '%s\n' "${!salida-ocioso: sin agentes vivos, sin cards en vuelo y cola vacía}"
exit "${!rc:-0}"
FIN
cat > "$tmp/bin/ss" <<'FIN'
#!/bin/sh
echo "$*" >> "$LLAMADAS_SS"
[ "${SS_RC:-0}" = 0 ] || exit 1
[ -z "${SSH_ABIERTO:-}" ] || echo "0 0 10.10.0.2:22 35.235.240.5:40000"
FIN
printf '#!/bin/sh\necho "$*" >> "$APAGADOS"\n' > "$tmp/bin/shutdown"
chmod +x "$tmp/bin/"*

fallos=0
ok() { echo "ok    $1"; }
falla() { echo "FALLA $1"; sed 's/^/      /' "$tmp/salida"; fallos=1; }

nuevo() {  # borra contador, configuración y registros
  rm -f "$tmp/conf" "$tmp/lecturas" "$tmp/apagados" "$tmp/preguntados" "$tmp/ss"
}
lectura() {  # lectura [VAR=valor]...
  env PATH="$tmp/bin:$PATH" DEVKIT_APAGADO_CONF="$tmp/conf" \
    DEVKIT_APAGADO_ESTADO="$tmp/lecturas" DEVKIT_PROJECT=p EN_MARCHA=devkit-p \
    APAGADOS="$tmp/apagados" PREGUNTADOS="$tmp/preguntados" LLAMADAS_SS="$tmp/ss" "$@" \
    bash "$aqui/apagado.sh" >"$tmp/salida" 2>&1
}
apagados() { if [ -f "$tmp/apagados" ]; then cat "$tmp/apagados"; fi; }
espera() {  # espera <nombre> <apagados esperados> <texto en el log>
  if [ "$(apagados)" = "$2" ] && grep -qF -- "$3" "$tmp/salida"; then ok "$1"; else falla "$1"; fi
}

nuevo
lectura; espera "primera lectura ociosa: no apaga" "" "ocioso, lectura 1 de 2"
lectura; espera "segunda: apaga con shutdown -h now" "-h now" "apago la VM"

nuevo; echo DEVKIT_APAGADO_LECTURAS=3 > "$tmp/conf"
lectura; espera "con LECTURAS=3, primera: no apaga" "" "lectura 1 de 3"
lectura; espera "con LECTURAS=3, segunda: tampoco" "" "lectura 2 de 3"
lectura; espera "con LECTURAS=3, tercera: apaga" "-h now" "apago la VM"

# Una sesión SSH, o un `ss` que falla, no cambia nada (DEVKIT-512).
con_ssh() {  # con_ssh <nombre> VAR=valor...
  local nombre="$1"; shift
  nuevo
  lectura "$@"; espera "$nombre: la lectura cuenta" "" "ocioso, lectura 1 de 2"
  lectura "$@"; espera "$nombre: apaga al umbral" "-h now" "apago la VM"
  if [ ! -e "$tmp/ss" ]; then ok "$nombre: no llama a ss"; else falla "$nombre: no llama a ss"; fi
}
con_ssh "SSH abierto" SSH_ABIERTO=1
con_ssh "ss falla" SS_RC=1

# Cada motivo para no apagar, tras una lectura ociosa, reinicia la cuenta.
reinicia() {  # reinicia <nombre> <texto en el log> VAR=valor...
  local nombre="$1" texto="$2"; shift 2
  nuevo; lectura
  lectura "$@"; espera "$nombre: no apaga" "" "$texto"
  lectura; espera "$nombre: vuelve a contar" "" "lectura 1 de 2"
}
reinicia "hay trabajo" "hay trabajo: en cola DEVKIT-9" \
  RC_devkit_p=1 SALIDA_devkit_p="hay trabajo: en cola DEVKIT-9 (Lista)"
reinicia "no pudo consultar" "no pudo consultar (rc=2): no sé" \
  RC_devkit_p=2 SALIDA_devkit_p="no sé si hay trabajo"
reinicia "contenedor caído" "no pude preguntar a devkit-p (rc=126)" \
  RC_devkit_p=126 SALIDA_devkit_p="Error: not running"
reinicia "0 sin salida" "sin decir que está ocioso" SALIDA_devkit_p=
reinicia "docker no responde" "Docker no respondió" PS_FALLA=1
reinicia "otro proyecto con trabajo" "devkit-otro: hay trabajo" \
  EN_MARCHA="devkit-p devkit-otro" RC_devkit_otro=1 SALIDA_devkit_otro="hay trabajo"

nuevo
lectura EN_MARCHA="ajeno"
if [ "$(cat "$tmp/preguntados")" = devkit-p ]; then
  ok "pregunta al proyecto aunque no esté en marcha, y a ningún ajeno"
else
  falla "pregunta al proyecto aunque no esté en marcha, y a ningún ajeno"
fi

nuevo; echo DEVKIT_APAGADO=off > "$tmp/conf"
lectura; lectura; lectura; espera "desactivado: nunca apaga" "" "desactivado"
nuevo; echo DEVKIT_APAGADO_LECTURAS=1 > "$tmp/conf"
lectura; espera "con LECTURAS=1 exige dos" "" "lectura 1 de 2"
lectura; espera "con LECTURAS=1 apaga a la segunda" "-h now" "apago la VM"
nuevo; echo DEVKIT_APAGADO_LECTURAS=tres > "$tmp/conf"
lectura; espera "LECTURAS inválida: no apaga" "" "no es un número"
nuevo; echo 'DEVKIT_APAGADO=(' > "$tmp/conf"
lectura; espera "configuración rota: no apaga" "" "no pude leer"
exit "$fallos"
