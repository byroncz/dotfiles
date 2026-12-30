#!/usr/bin/env bash
# La puerta del vigilante (DEVKIT-562, DEVKIT-563): atiende cada aviso HTTP que
# llega al servicio de GCP. Comprueba que viene de GitHub o de Notion y, si puede
# traer trabajo, pide a Cloud Run que ejecute el job de la pasada, sin esperar a
# que termine: GitHub da por fallida una entrega que tarda más de 10 segundos y
# no la reintenta.
#
# Interfaz CGI: cabeceras en `HTTP_*` (`HTTP_X_HUB_SIGNATURE_256`,
# `HTTP_X_GITHUB_EVENT`, `HTTP_X_NOTION_SIGNATURE`), cuerpo en la entrada
# estándar (`CONTENT_LENGTH` bytes) y respuesta en la salida estándar. El log,
# una línea por aviso, va a stderr. El webhook de GitHub se configura con
# `application/json`. Todo aviso sin la firma de GitHub se atiende como de
# Notion.
#
# Lanzan una pasada:
#   GitHub  un PR cerrado con merge, un comentario nuevo en un PR y una revisión
#           enviada
#   Notion  una card nueva o restaurada y un cambio de su propiedad Estado
#
# Alta de la suscripción de Notion: manda una vez, sin firma, un cuerpo con
# `verification_token`, que es la clave con la que firma sus avisos. La puerta
# la guarda como versión nueva del secreto solo si este no tiene versiones o la
# más reciente está destruida. Para renovarla, destruye antes la versión
# guardada; desactivarla no basta, porque se puede volver a activar. Para
# distinguir los dos casos, la identidad del servicio necesita, sobre ese
# secreto, el permiso `secretmanager.versions.get`, que no viene en
# `roles/secretmanager.secretAccessor`.
#
# Respuestas:
#   202  lanzó una pasada
#   200  aviso firmado que no trae trabajo, o token de Notion guardado
#   401  sin firma, mal formada o que no coincide
#   409  llegó un token de Notion y ya hay uno guardado
#   500  Cloud Run no aceptó el lanzamiento, Secret Manager no guardó el token,
#        falta configuración o falló el cálculo de la firma
#   503  sin clave: secreto sin valor o ilegible
#
# Entorno (todo obligatorio):
#   DEVKIT_GCP_PROJECT              proyecto de GCP
#   DEVKIT_GCP_REGION               región del job
#   DEVKIT_PUERTA_JOB               nombre del job de la pasada
#   DEVKIT_PUERTA_SECRETO_GITHUB    nombre del secreto con la clave de GitHub
#   DEVKIT_PUERTA_SECRETO_NOTION    nombre del secreto con la clave de Notion
#   DEVKIT_PUERTA_PROPIEDAD_ESTADO  id de la propiedad Estado de la base Tareas
#
# Necesita bash, curl, jq, base64 y perl con Digest::SHA.
set -u -o pipefail

proyecto="${DEVKIT_GCP_PROJECT:-}"
region="${DEVKIT_GCP_REGION:-}"
job="${DEVKIT_PUERTA_JOB:-}"
secreto_github="${DEVKIT_PUERTA_SECRETO_GITHUB:-}"
secreto_notion="${DEVKIT_PUERTA_SECRETO_NOTION:-}"
propiedad_estado="${DEVKIT_PUERTA_PROPIEDAD_ESTADO:-}"
# Segundos por llamada: son tres y GitHub espera 10.
limite=3

en_una_linea() { printf '%s' "$1" | tr '\r\n\t' '   '; }
# responder <estado> <línea de log>
responder() {
  printf 'devkit-puerta: %s\n' "$(en_una_linea "$2")" >&2
  printf 'Status: %s\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s\n' "$1" "$1"
  exit 0
}

# pedir <url> [opciones de curl]: deja la respuesta en $tmp/respuesta y el
# código HTTP en $codigo. Sale con 0 solo con un 200.
codigo=""
pedir() {
  rm -f "$tmp/respuesta"
  codigo="$(curl -sS --max-time "$limite" -o "$tmp/respuesta" -w '%{http_code}' \
    "${@:2}" "$1" 2>"$tmp/error")" && [ "$codigo" = 200 ]
}
# Por qué falló el último `pedir`. Del cuerpo solo toma el mensaje de error.
motivo() {
  printf 'código %s %s %s' "${codigo:-000}" "$(cat "$tmp/error" 2>/dev/null)" \
    "$(jq -r '.error.message // empty' "$tmp/respuesta" 2>/dev/null)"
}

# Deja en $tmp/auth la cabecera con el token de la identidad del servicio. El
# token y la clave viajan por archivos, no por argumentos.
pedir_token() {
  pedir http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token \
    -H 'Metadata-Flavor: Google' &&
    jq -er '.access_token | select(. != "") | "Authorization: Bearer " + .' \
      "$tmp/respuesta" >"$tmp/auth" 2>/dev/null
}

# leer_clave <secreto> <archivo>
leer_clave() {
  [ -n "$1" ] || responder "503 Service Unavailable" "sin clave: falta el nombre del secreto"
  [ -n "$proyecto" ] || responder "503 Service Unavailable" "sin clave: falta DEVKIT_GCP_PROJECT"
  pedir_token ||
    responder "503 Service Unavailable" "sin clave: no pude obtener el token: $(motivo)"
  pedir "https://secretmanager.googleapis.com/v1/projects/$proyecto/secrets/$1/versions/latest:access" \
    -H "@$tmp/auth" ||
    responder "503 Service Unavailable" "sin clave: no pude leer el secreto $1: $(motivo)"
  jq -er '.payload.data' "$tmp/respuesta" 2>/dev/null | base64 -d >"$2" 2>/dev/null ||
    responder "503 Service Unavailable" "sin clave: el secreto $1 no trae un valor"
  rm -f "$tmp/respuesta"
}

# comprobar_firma <archivo de la clave> <archivo del cuerpo> <firma>
# Compara en tiempo constante. Sale con 0 si coincide, 10 si no y 11 si la clave
# está vacía. Quita el salto de línea final de la clave: lo agrega `echo` al
# guardar el secreto y el campo de GitHub no admite saltos de línea.
comprobar_firma() {
  perl -MDigest::SHA=hmac_sha256_hex -e '
    my ($clave, $cuerpo, $firma) = @ARGV;
    sub leer {
      open(my $f, "<:raw", $_[0]) or exit 2;
      local $/;
      return scalar(<$f>) // "";
    }
    my $k = leer($clave);
    $k =~ s/[\r\n]+\z//;
    exit 11 unless length $k;
    my $esperada = "sha256=" . hmac_sha256_hex(leer($cuerpo), $k);
    exit 10 unless length($firma) == length($esperada);
    my $distinto = 0;
    $distinto |= ord(substr($firma, $_, 1)) ^ ord(substr($esperada, $_, 1))
      for 0 .. length($esperada) - 1;
    exit($distinto ? 10 : 0);
  ' "$@"
}

# lanzar <qué aviso fue>
lanzar() {
  [ -n "$region" ] && [ -n "$job" ] ||
    responder "500 Internal Server Error" "no lancé ($1): falta DEVKIT_GCP_REGION o DEVKIT_PUERTA_JOB"
  pedir "https://run.googleapis.com/v2/projects/$proyecto/locations/$region/jobs/${job}:run" \
    -H "@$tmp/auth" -H 'Content-Type: application/json' --data '{}' || {
    local verbo="aceptó"
    # Sin respuesta (000) no se sabe si Cloud Run recibió el pedido.
    [ "${codigo:-000}" != 000 ] || verbo="confirmó"
    responder "500 Internal Server Error" "no lancé ($1): Cloud Run no $verbo: $(motivo)"
  }
  responder "202 Accepted" "lancé una pasada ($1)"
}

# A un archivo: una variable pierde los saltos de línea finales y la firma se
# calcula sobre el cuerpo tal como llegó.
guardar_cuerpo() {
  if [[ "${CONTENT_LENGTH:-}" =~ ^[0-9]+$ ]]; then
    head -c "$CONTENT_LENGTH"
  else
    cat
  fi >"$tmp/cuerpo" || responder "500 Internal Server Error" "no pude guardar el cuerpo"
}

# exigir_formato <GitHub|Notion> <firma>
exigir_formato() {
  [[ "$2" =~ ^sha256=[0-9a-f]{64}$ ]] ||
    responder "401 Unauthorized" "firma de $1 mal formada"
}

# exigir_firma <GitHub|Notion> <secreto> <firma>: responde y sale si la firma no
# corresponde al cuerpo guardado.
exigir_firma() {
  local rc
  leer_clave "$2" "$tmp/clave"
  comprobar_firma "$tmp/clave" "$tmp/cuerpo" "$3"
  rc=$?
  case "$rc" in
    0) ;;
    10) responder "401 Unauthorized" "la firma de $1 no coincide" ;;
    11) responder "503 Service Unavailable" "sin clave: el secreto $2 está vacío" ;;
    *) responder "500 Internal Server Error" "no pude calcular la firma (perl salió con $rc)" ;;
  esac
}

atender_github() {
  local firma="$1" evento trabajo
  exigir_formato GitHub "$firma"
  guardar_cuerpo
  exigir_firma GitHub "$secreto_github" "$firma"

  # La cabecera no va firmada: al log solo pasan sus caracteres esperados.
  evento="${HTTP_X_GITHUB_EVENT:-}"
  evento="${evento//[^a-z_]/}"
  # Decide la salida de jq, no su código: con `-e`, jq 1.6 sale con 0 ante un
  # cuerpo vacío.
  trabajo="$(jq -r --arg evento "$evento" '
    ($evento == "pull_request" and .action == "closed" and .pull_request.merged == true)
    or ($evento == "issue_comment" and .action == "created" and .issue.pull_request != null)
    or ($evento == "pull_request_review" and .action == "submitted")
  ' "$tmp/cuerpo" 2>/dev/null)" || trabajo=ilegible
  case "$trabajo" in
    true) lanzar "$evento" ;;
    false | "") responder "200 OK" "aviso sin trabajo (${evento:-sin evento})" ;;
    *) responder "200 OK" "aviso sin trabajo (${evento:-sin evento}): el cuerpo no es el JSON esperado" ;;
  esac
}

# Guarda el token de verificación de Notion. El aviso que lo trae no va firmado:
# si reemplazara una clave vigente, cualquiera que conozca la URL podría dejar
# fuera los avisos reales. El token pasa del cuerpo a la petición por archivos y
# no sale en el log.
guardar_token() {
  local secreto="$secreto_notion" url estado no="no guardé el token de Notion"
  [ -n "$secreto" ] || responder "503 Service Unavailable" "$no: falta el nombre del secreto"
  [ -n "$proyecto" ] || responder "503 Service Unavailable" "$no: falta DEVKIT_GCP_PROJECT"
  pedir_token ||
    responder "503 Service Unavailable" "$no: no pude obtener el token de acceso: $(motivo)"
  url="https://secretmanager.googleapis.com/v1/projects/$proyecto/secrets/$secreto"
  if pedir "$url/versions/latest:access" -H "@$tmp/auth"; then
    responder "409 Conflict" "$no: el secreto $secreto ya tiene uno"
  fi
  # Se escribe solo si no hay valor y no puede volver: 404 (sin versiones) o la
  # versión más reciente, que es `latest`, destruida. FAILED_PRECONDITION también
  # llega con una versión desactivada, que se puede reactivar, así que se
  # consulta su estado. Con cualquier otra respuesta no se sabe.
  estado="$(jq -r '.error.status // empty' "$tmp/respuesta" 2>/dev/null)"
  if [ "$codigo $estado" = "400 FAILED_PRECONDITION" ]; then
    pedir "$url/versions/latest" -H "@$tmp/auth" ||
      responder "503 Service Unavailable" "$no: no pude consultar el estado del secreto $secreto: $(motivo)"
    estado="$(jq -r '.state // empty' "$tmp/respuesta" 2>/dev/null)"
    [ "$estado" = DESTROYED ] ||
      responder "503 Service Unavailable" "$no: la última versión del secreto $secreto no está destruida (estado ${estado:-desconocido})"
  elif [ "$codigo" != 404 ]; then
    responder "503 Service Unavailable" "$no: no pude leer el secreto $secreto: $(motivo)"
  fi
  jq -c '{payload: {data: (.verification_token | @base64)}}' "$tmp/cuerpo" >"$tmp/version" ||
    responder "500 Internal Server Error" "$no: no pude armar la petición"
  # Sin `motivo`: el mensaje de error de esta llamada podría citar el valor
  # enviado.
  pedir "$url:addVersion" -H "@$tmp/auth" -H 'Content-Type: application/json' \
    --data "@$tmp/version" ||
    responder "500 Internal Server Error" "$no: Secret Manager no agregó la versión a $secreto: código ${codigo:-000} $(jq -r '.error.status // empty' "$tmp/respuesta" 2>/dev/null)"
  responder "200 OK" "guardé el token de verificación de Notion en el secreto $secreto"
}

# El aviso trae ids de propiedad y no se sabe si codificados para URL: compara
# contra las dos formas del id de Estado.
cambia_estado() {
  local escapado plano
  [ -n "$propiedad_estado" ] ||
    responder "500 Internal Server Error" "no lancé (page.properties_updated): falta DEVKIT_PUERTA_PROPIEDAD_ESTADO"
  escapado="${propiedad_estado//\\/\\\\}"
  plano="$(printf '%b' "${escapado//%/\\x}")"
  [ "$(jq -r --arg dado "$propiedad_estado" --arg plano "$plano" '
    any(.data.updated_properties[]?; . == $dado or . == $plano or . == ($plano | @uri))
  ' "$tmp/cuerpo" 2>/dev/null)" = true ]
}

atender_notion() {
  local firma="$1" tipo
  guardar_cuerpo
  # Decide la salida de jq, no su código (ver `atender_github`).
  [ "$(jq -r 'type == "object" and (.verification_token | type == "string" and . != "")' \
    "$tmp/cuerpo" 2>/dev/null)" != true ] || guardar_token

  [ -n "$firma" ] || responder "401 Unauthorized" "aviso sin firma"
  exigir_formato Notion "$firma"
  exigir_firma Notion "$secreto_notion" "$firma"

  tipo="$(jq -r '.type | strings' "$tmp/cuerpo" 2>/dev/null)"
  case "$tipo" in
    page.created | page.undeleted) lanzar "$tipo" ;;
    page.properties_updated) ! cambia_estado || lanzar "$tipo" ;;
  esac
  tipo="${tipo//[^a-z_.]/}"
  responder "200 OK" "aviso de Notion sin trabajo (${tipo:-sin tipo})"
}

tmp="$(mktemp -d)" || responder "500 Internal Server Error" "no pude crear un directorio temporal"
trap 'rm -rf "$tmp"' EXIT

# El reparto es por la cabecera de la firma. El de Notion atiende también los
# avisos sin firma, porque el alta de la suscripción llega así.
if [ -n "${HTTP_X_HUB_SIGNATURE_256:-}" ]; then
  atender_github "$HTTP_X_HUB_SIGNATURE_256"
else
  atender_notion "${HTTP_X_NOTION_SIGNATURE:-}"
fi
