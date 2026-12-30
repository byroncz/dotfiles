#!/usr/bin/env bash
# Prueba de puerta.sh sin red ni GCP: `curl` es un doble de las tres APIs
# (metadatos, Secret Manager y Cloud Run). `jq`, `perl` y `base64` son los
# reales, envueltos para anotar sus argumentos.
# Cubre los avisos de GitHub y de Notion.
# Uso: bash infra/gcp/vigilante/puerta-test.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

cat >"$tmp/bin/curl" <<'FIN'
#!/usr/bin/env bash
echo "curl $*" >>"$ARGUMENTOS"
salida="" url="" cabeceras="" metodo=GET datos=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) salida="$2"; shift ;;
    -w | --max-time) shift ;;
    -H)
      case "$2" in
        @*) cabeceras+="$(cat "${2#@}");" ;;
        *) cabeceras+="$2;" ;;
      esac
      shift ;;
    --data) metodo=POST; datos="$2"; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$metodo $url $cabeceras" >>"$LLAMADAS"
# contestar <código> <cuerpo>
contestar() {
  if [ "$1" = 000 ]; then
    echo "curl: (7) no pude conectar" >&2
    printf 000
    exit 7
  fi
  printf '%s' "$2" >"$salida"
  printf '%s' "$1"
  exit 0
}
error='{"error":{"message":"permiso denegado\nsegunda línea"}}'
case "$url" in
  http://metadata.google.internal/*)
    [ "${TOKEN_CODIGO:-200}" = 200 ] || contestar "$TOKEN_CODIGO" "$error"
    contestar 200 '{"access_token":"token-de-prueba","expires_in":3599}' ;;
  https://secretmanager.googleapis.com/*:addVersion)
    cat "${datos#@}" >"$VERSION"
    # Como un error real, puede citar el valor que se envió.
    [ "${ADD_CODIGO:-200}" = 200 ] || contestar "$ADD_CODIGO" \
      "{\"error\":{\"status\":\"PERMISSION_DENIED\",\"message\":$(jq -c .payload.data "$VERSION")}}"
    contestar 200 '{"name":"projects/p/secrets/clave-notion/versions/1"}' ;;
  https://secretmanager.googleapis.com/*/versions/latest)
    [ "${ESTADO_CODIGO:-200}" = 200 ] || contestar "$ESTADO_CODIGO" "$error"
    contestar 200 "{\"state\":\"${ESTADO_VERSION:-DESTROYED}\"}" ;;
  https://secretmanager.googleapis.com/*)
    [ "${SECRETO_CODIGO:-200}" = 200 ] || contestar "$SECRETO_CODIGO" "${SECRETO_ERROR:-$error}"
    [ -z "${SECRETO_CUERPO:-}" ] || contestar 200 "$SECRETO_CUERPO"
    contestar 200 "{\"payload\":{\"data\":\"$(/usr/bin/env -i /usr/bin/base64 -w0 "$CLAVE")\"}}" ;;
  https://run.googleapis.com/*)
    [ "${RUN_CODIGO:-200}" = 200 ] || contestar "$RUN_CODIGO" "$error"
    contestar 200 '{"name":"projects/p/locations/r/operations/1"}' ;;
esac
exit 64
FIN
for programa in jq perl base64; do
  real="$(command -v "$programa")"
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$ARGUMENTOS"\nexec %s "$@"\n' \
    "$programa" "$real" >"$tmp/bin/$programa"
done
chmod +x "$tmp/bin"/*

clave="clave-muy-secreta"
printf '%s' "$clave" >"$tmp/clave"
clave_b64="$(printf '%s' "$clave" | base64 -w0)"
token_notion="secret_token-de-notion"
printf '%s' "$token_notion" >"$tmp/clave-notion"
token_notion_b64="$(printf '%s' "$token_notion" | base64 -w0)"

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FALLA $1"
  sed 's/^/      /' "$tmp/salida" "$tmp/log" "$tmp/llamadas" 2>/dev/null
  fallos=1
}

# firmar <archivo> [clave]
firmar() {
  printf 'sha256=%s' "$(openssl dgst -sha256 -hmac "${2:-$clave}" <"$1" | awk '{print $NF}')"
}
# cuerpo <texto>: el cuerpo del próximo aviso, tal cual.
cuerpo() { printf '%s' "$1" >"$tmp/cuerpo"; }
# avisar <evento> <firma> [VAR=valor]...
avisar() {
  local evento="$1" firma="$2"
  shift 2
  : >"$tmp/llamadas"
  : >"$tmp/argumentos"
  env -u HTTP_X_HUB_SIGNATURE_256 -u HTTP_X_NOTION_SIGNATURE PATH="$tmp/bin:$PATH" \
    DEVKIT_GCP_PROJECT=p DEVKIT_GCP_REGION=r DEVKIT_PUERTA_JOB=pasada \
    DEVKIT_PUERTA_SECRETO_GITHUB=clave-github \
    CONTENT_LENGTH="$(wc -c <"$tmp/cuerpo" | tr -d ' ')" \
    ${firma:+HTTP_X_HUB_SIGNATURE_256="$firma"} HTTP_X_GITHUB_EVENT="$evento" \
    CLAVE="$tmp/clave" LLAMADAS="$tmp/llamadas" ARGUMENTOS="$tmp/argumentos" "$@" \
    bash "$aqui/puerta.sh" <"$tmp/cuerpo" >"$tmp/salida" 2>"$tmp/log"
  rc=$?
}
lanzamientos() { grep -c '^POST https://run\.googleapis\.com/' "$tmp/llamadas"; }
# espera <nombre> <estado> <pasadas lanzadas> <texto en el log>: además, sale
# con 0, deja una sola línea en el log y la clave no aparece en el log, la
# respuesta ni los argumentos de ningún proceso.
espera() {
  local bien=1
  [ "$rc" = 0 ] || bien=0
  head -n1 "$tmp/salida" | grep -q "^Status: $2 " || bien=0
  [ "$(lanzamientos)" = "$3" ] || bien=0
  [ "$(wc -l <"$tmp/log" | tr -d ' ')" = 1 ] || bien=0
  grep -q '^devkit-puerta: ' "$tmp/log" || bien=0
  grep -qF -- "$4" "$tmp/log" || bien=0
  if grep -qF -e "$clave" -e "$clave_b64" -e token-de-prueba \
    -e "$token_notion" -e "$token_notion_b64" \
    "$tmp/log" "$tmp/salida" "$tmp/argumentos"; then bien=0; fi
  if [ "$bien" = 1 ]; then ok "$1"; else falla "$1 (rc=$rc, lanzamientos=$(lanzamientos))"; fi
}
# aviso <nombre> <evento> <cuerpo> <estado> <pasadas>: firmado con la clave.
aviso() {
  cuerpo "$3"
  avisar "$2" "$(firmar "$tmp/cuerpo")"
  espera "$1" "$4" "$5" "$2"
}

merge='{"action":"closed","pull_request":{"merged":true}}'
aviso "PR cerrado con merge: lanza" pull_request "$merge" 202 1
if grep -qxF 'GET http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token Metadata-Flavor: Google;' "$tmp/llamadas" &&
  grep -qxF 'GET https://secretmanager.googleapis.com/v1/projects/p/secrets/clave-github/versions/latest:access Authorization: Bearer token-de-prueba;' "$tmp/llamadas" &&
  grep -qxF 'POST https://run.googleapis.com/v2/projects/p/locations/r/jobs/pasada:run Authorization: Bearer token-de-prueba;Content-Type: application/json;' "$tmp/llamadas"; then
  ok "las tres llamadas, con su cabecera"
else
  falla "las tres llamadas, con su cabecera"
fi
aviso "comentario en un PR: lanza" issue_comment \
  '{"action":"created","issue":{"number":1,"pull_request":{"url":"u"}}}' 202 1
aviso "revisión enviada: lanza" pull_request_review '{"action":"submitted"}' 202 1

aviso "ping" ping '{"zen":"x"}' 200 0
aviso "PR cerrado sin merge" pull_request '{"action":"closed","pull_request":{"merged":false}}' 200 0
aviso "PR abierto" pull_request '{"action":"opened","pull_request":{"merged":false}}' 200 0
aviso "comentario en un issue" issue_comment '{"action":"created","issue":{"number":1}}' 200 0
aviso "comentario editado" issue_comment \
  '{"action":"edited","issue":{"pull_request":{"url":"u"}}}' 200 0
aviso "revisión descartada" pull_request_review '{"action":"dismissed"}' 200 0
aviso "otro evento" push "$merge" 200 0
aviso "cuerpo que no es JSON" pull_request 'payload=%7B%7D' 200 0
aviso "cuerpo vacío" pull_request '' 200 0

# Los saltos de línea finales entran en la firma.
aviso "cuerpo con saltos de línea finales" pull_request "$merge"$'\n\n\n' 202 1
cuerpo "$merge"
firma_sin_salto="$(firmar "$tmp/cuerpo")"
cuerpo "$merge"$'\n'
avisar pull_request "$firma_sin_salto"
espera "un salto de línea de más: no coincide" 401 0 "no coincide"

# Vector oficial de GitHub («Validating webhook deliveries»).
vector="sha256=757107ea0eb2509fc211221cce984b8a37570b6d7586c22c46f4379c8b043e17"
printf '%s' "It's a Secret to Everybody" >"$tmp/clave-vector"
cuerpo 'Hello, World!'
avisar ping "$vector" CLAVE="$tmp/clave-vector"
espera "vector oficial de GitHub" 200 0 "sin trabajo"
avisar ping "${vector%7}8" CLAVE="$tmp/clave-vector"
espera "vector con un dígito cambiado" 401 0 "no coincide"

cuerpo "$merge"
avisar pull_request ""
espera "sin firma" 401 0 "sin firma"
buena="$(firmar "$tmp/cuerpo")"
for mala in "${buena#sha256=}" "sha1=${buena#sha256=}" "${buena%?}" "${buena}0" \
  "sha256=$(printf 'z%.0s' {1..64})"; do
  avisar pull_request "$mala"
  espera "firma mal formada (${#mala} caracteres, ${mala:0:7})" 401 0 "mal formada"
done
avisar pull_request "$(firmar "$tmp/cuerpo" otra-clave)"
espera "firma con otra clave" 401 0 "no coincide"

# Sin clave.
avisar pull_request "$buena" SECRETO_CODIGO=404
espera "secreto sin valor" 503 0 "no pude leer el secreto clave-github: código 404"
avisar pull_request "$buena" SECRETO_CODIGO=403
espera "secreto sin permiso" 503 0 "permiso denegado segunda línea"
avisar pull_request "$buena" SECRETO_CODIGO=000
espera "Secret Manager no responde" 503 0 "no pude conectar"
avisar pull_request "$buena" SECRETO_CUERPO='{"payload":{}}'
espera "respuesta sin payload.data" 503 0 "no trae un valor"
: >"$tmp/vacia"
avisar pull_request "$buena" CLAVE="$tmp/vacia"
espera "clave vacía" 503 0 "está vacío"
avisar pull_request "$buena" TOKEN_CODIGO=500
espera "sin token" 503 0 "no pude obtener el token"
avisar pull_request "$buena" DEVKIT_PUERTA_SECRETO_GITHUB=
espera "sin nombre de secreto" 503 0 "falta el nombre del secreto"

echo "$clave" >"$tmp/clave-con-salto"
avisar pull_request "$buena" CLAVE="$tmp/clave-con-salto"
espera "secreto guardado con echo: coincide igual" 202 1 "lancé"

# Cloud Run no acepta.
avisar pull_request "$buena" RUN_CODIGO=403
espera "Cloud Run rechaza" 500 1 "Cloud Run no aceptó: código 403"
avisar pull_request "$buena" RUN_CODIGO=000
espera "Cloud Run no responde" 500 1 "Cloud Run no confirmó: código 000"
avisar pull_request "$buena" DEVKIT_PUERTA_JOB=
espera "sin nombre del job" 500 0 "falta DEVKIT_GCP_REGION o DEVKIT_PUERTA_JOB"

# --- Notion ---

# avisar_notion <firma> [VAR=valor]...: firma vacía = sin la cabecera.
avisar_notion() {
  local firma="$1"
  shift
  : >"$tmp/llamadas"
  : >"$tmp/argumentos"
  rm -f "$tmp/version"
  env -u HTTP_X_HUB_SIGNATURE_256 -u HTTP_X_NOTION_SIGNATURE PATH="$tmp/bin:$PATH" \
    DEVKIT_GCP_PROJECT=p DEVKIT_GCP_REGION=r DEVKIT_PUERTA_JOB=pasada \
    DEVKIT_PUERTA_SECRETO_NOTION=clave-notion \
    DEVKIT_PUERTA_PROPIEDAD_ESTADO='Vo%60%3A' \
    CONTENT_LENGTH="$(wc -c <"$tmp/cuerpo" | tr -d ' ')" \
    ${firma:+HTTP_X_NOTION_SIGNATURE="$firma"} VERSION="$tmp/version" \
    CLAVE="$tmp/clave-notion" LLAMADAS="$tmp/llamadas" ARGUMENTOS="$tmp/argumentos" "$@" \
    bash "$aqui/puerta.sh" <"$tmp/cuerpo" >"$tmp/salida" 2>"$tmp/log"
  rc=$?
}
versiones() { grep -c '^POST https://secretmanager\.googleapis\.com/.*:addVersion ' "$tmp/llamadas"; }
# guardado <nombre> <estado> <versiones agregadas> <texto en el log>
guardado() {
  if [ "$(versiones)" = "$3" ]; then
    espera "$1" "$2" 0 "$4"
  else
    falla "$1 (versiones=$(versiones))"
  fi
}

sin_versiones=(SECRETO_CODIGO=404)
alta="{\"verification_token\":\"$token_notion\"}"
cuerpo "$alta"
avisar_notion "" "${sin_versiones[@]}"
guardado "alta sin token guardado: lo guarda" 200 1 "guardé el token de verificación"
if [ "$(jq -r .payload.data "$tmp/version" | base64 -d)" = "$token_notion" ] &&
  grep -qxF 'GET https://secretmanager.googleapis.com/v1/projects/p/secrets/clave-notion/versions/latest:access Authorization: Bearer token-de-prueba;' "$tmp/llamadas" &&
  grep -qxF 'POST https://secretmanager.googleapis.com/v1/projects/p/secrets/clave-notion:addVersion Authorization: Bearer token-de-prueba;Content-Type: application/json;' "$tmp/llamadas"; then
  ok "la versión nueva es el token, sin salto de línea"
else
  falla "la versión nueva es el token, sin salto de línea"
fi
destruida='{"error":{"code":400,"status":"FAILED_PRECONDITION","message":"Secret Version is in DESTROYED state."}}'
avisar_notion "" SECRETO_CODIGO=400 SECRETO_ERROR="$destruida"
guardado "alta tras destruir el token: lo guarda" 200 1 "guardé"
if grep -qxF 'GET https://secretmanager.googleapis.com/v1/projects/p/secrets/clave-notion/versions/latest Authorization: Bearer token-de-prueba;' "$tmp/llamadas"; then
  ok "el estado de la versión se consulta con su cabecera"
else
  falla "el estado de la versión se consulta con su cabecera"
fi
avisar_notion "" SECRETO_CODIGO=400 SECRETO_ERROR="$destruida" ESTADO_VERSION=DISABLED
guardado "alta con el token desactivado: no escribe" 503 0 "no está destruida (estado DISABLED)"
avisar_notion "" SECRETO_CODIGO=400 SECRETO_ERROR="$destruida" ESTADO_CODIGO=403
guardado "alta sin poder consultar el estado: no escribe" 503 0 "no pude consultar el estado"
avisar_notion ""
guardado "alta con token guardado: no lo reemplaza" 409 0 "ya tiene uno"
avisar_notion "$(firmar "$tmp/cuerpo" otro-token)"
guardado "alta firmada con token guardado: no lo reemplaza" 409 0 "ya tiene uno"
avisar_notion "" SECRETO_CODIGO=400 SECRETO_ERROR='{"error":{"status":"INVALID_ARGUMENT"}}'
guardado "alta con otro 400: no escribe" 503 0 "no pude leer el secreto clave-notion"
for codigo in 403 500 000; do
  avisar_notion "" SECRETO_CODIGO="$codigo"
  guardado "alta sin saber si hay token ($codigo): no escribe" 503 0 "no pude leer el secreto"
done
avisar_notion "" "${sin_versiones[@]}" ADD_CODIGO=403
guardado "Secret Manager no guarda: sin el valor en el log" 500 1 "código 403 PERMISSION_DENIED"
avisar_notion "" TOKEN_CODIGO=500
guardado "alta sin token de acceso" 503 0 "no pude obtener el token de acceso"
avisar_notion "" DEVKIT_PUERTA_SECRETO_NOTION=
guardado "alta sin nombre de secreto" 503 0 "falta el nombre del secreto"
for malo in '{"verification_token":""}' '{"verification_token":1}' '[1]' 'no es JSON' ''; do
  cuerpo "$malo"
  avisar_notion "" "${sin_versiones[@]}"
  guardado "sin firma y sin un token que guardar (${malo:-vacío})" 401 0 "sin firma"
done

# notion <nombre> <cuerpo> <estado> <pasadas> <texto en el log>: firmado con el
# token guardado.
notion() {
  cuerpo "$2"
  avisar_notion "$(firmar "$tmp/cuerpo" "$token_notion")"
  espera "$1" "$3" "$4" "$5"
}
# con_propiedades <ids en JSON>
con_propiedades() {
  printf '{"type":"page.properties_updated","data":{"updated_properties":%s}}' "$1"
}
notion "cambia el Estado, id codificado" "$(con_propiedades '["title","Vo%60%3A"]')" \
  202 1 "lancé una pasada (page.properties_updated)"
notion "cambia el Estado, id decodificado" "$(con_propiedades '["Vo`:"]')" 202 1 "lancé"
cuerpo "$(con_propiedades '["Vo%60%3A"]')"
avisar_notion "$(firmar "$tmp/cuerpo" "$token_notion")" DEVKIT_PUERTA_PROPIEDAD_ESTADO='Vo`:'
espera "id del entorno decodificado, aviso codificado" 202 1 "lancé"
notion "card nueva" '{"type":"page.created"}' 202 1 "lancé una pasada (page.created)"
notion "card restaurada" '{"type":"page.undeleted"}' 202 1 "lancé una pasada (page.undeleted)"

notion "otra propiedad" "$(con_propiedades '["title","Vo%60"]')" 200 0 \
  "sin trabajo (page.properties_updated)"
notion "sin lista de propiedades" '{"type":"page.properties_updated"}' 200 0 "sin trabajo"
notion "cambia el contenido" '{"type":"page.content_updated","data":{"x":"dato-privado"}}' \
  200 0 "sin trabajo (page.content_updated)"
if grep -qF dato-privado "$tmp/log"; then falla "del aviso solo queda el tipo"; else ok "del aviso solo queda el tipo"; fi
notion "comentario" '{"type":"comment.created"}' 200 0 "sin trabajo (comment.created)"
notion "sin tipo" '{"entity":{}}' 200 0 "sin tipo"
notion "aviso de Notion que no es JSON" 'x=1' 200 0 "sin tipo"

cuerpo '{"type":"page.created"}'
buena="$(firmar "$tmp/cuerpo" "$token_notion")"
avisar_notion ""
espera "Notion sin firma" 401 0 "sin firma"
for mala in "${buena#sha256=}" "${buena%?}" "${buena}0"; do
  avisar_notion "$mala"
  espera "firma de Notion mal formada (${#mala} caracteres)" 401 0 "firma de Notion mal formada"
done
avisar_notion "$(firmar "$tmp/cuerpo" otro-token)"
espera "firma de Notion con otra clave" 401 0 "la firma de Notion no coincide"
avisar_notion "$buena" SECRETO_CODIGO=404
espera "sin token guardado" 503 0 "no pude leer el secreto clave-notion: código 404"
avisar_notion "$buena" SECRETO_CODIGO=400 SECRETO_ERROR="$destruida"
espera "token destruido" 503 0 "no pude leer el secreto clave-notion: código 400"
avisar_notion "$buena" RUN_CODIGO=403
espera "Cloud Run rechaza un aviso de Notion" 500 1 "no lancé (page.created)"
cuerpo "$(con_propiedades '["Vo%60%3A"]')"
avisar_notion "$(firmar "$tmp/cuerpo" "$token_notion")" DEVKIT_PUERTA_PROPIEDAD_ESTADO=
espera "sin el id de Estado" 500 0 "falta DEVKIT_PUERTA_PROPIEDAD_ESTADO"

if [ -x "$aqui/puerta.sh" ]; then
  ok "puerta.sh es ejecutable"
else
  echo "FALLA puerta.sh es ejecutable"
  fallos=1
fi
exit "$fallos"
