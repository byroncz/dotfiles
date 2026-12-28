# VM de devkit en GCP

Terraform de la máquina donde corre devkit: una red propia, una subred, una
regla de firewall para IAP y una VM ARM64 (`c4a-standard-2`, Debian 13, disco
`hyperdisk-balanced` de 50 GB), más un bucket para respaldar las credenciales de
Claude y la cuenta de servicio de la VM, que solo alcanza ese bucket. También
declara la identidad con la que GitHub [enciende la VM al mergear un
PR](#encender-la-vm-al-mergear-un-pr). Los valores
están en `variables.tf`; por defecto describen el proyecto `devkit-dcz`.

Los comandos se corren en Cloud Shell (trae `terraform` y `gcloud`), desde
`infra/gcp/`. Antes de cualquier `plan`, `apply` o `destroy`, define estas tres
variables:

```sh
export TF_VAR_devkit_user=<usuario>
export TF_VAR_devkit_version=dev
export TF_VAR_devkit_repo=https://github.com/byroncz/dotfiles.git
```

- `devkit_user`: el usuario de la VM dueño de `~/.devkit` (lo dice `id -un`
  dentro de la VM).
- `devkit_version`: la versión del devkit, `X.Y.Z` o `dev` (el template es el
  propio repositorio).
- `devkit_repo`: la URL `https://` del repositorio que clona el proyecto.

Los valores de `devkit_version` y `devkit_repo` del ejemplo son los de
`devkit-dcz`; otro despliegue pone los suyos. No tienen valor por defecto para
que ningún proyecto clone este repositorio por olvido. El script de arranque los
recibe como `DEVKIT_VERSION` y `DEVKIT_REPO`.

El proyecto devkit que se levanta al arrancar es `devkit`; otro se indica con
`TF_VAR_devkit_project`.

Fuera de este Terraform, porque deben sobrevivir a `terraform destroy`: el
proyecto, su vínculo de facturación y la alerta de presupuesto (vive en la
cuenta de facturación).

## Desplegar desde cero

Requisito: el proyecto existe y tiene facturación vinculada.

```sh
PROJECT=devkit-dcz
gcloud config set project "$PROJECT"
gcloud services enable compute.googleapis.com storage.googleapis.com iap.googleapis.com \
  iam.googleapis.com sts.googleapis.com cloudresourcemanager.googleapis.com
```

Un proyecto nuevo trae la red `default`, con SSH y RDP abiertos a
`0.0.0.0/0`. Terraform no la gestiona; bórrala a mano (primero sus reglas):

```sh
gcloud compute firewall-rules list --filter="network:default" --format="value(name)" |
  xargs -r gcloud compute firewall-rules delete --quiet
gcloud compute networks delete default --quiet
```

Crea, una sola vez, el bucket que guarda el estado y despliega:

```sh
gcloud storage buckets create "gs://$PROJECT-tfstate" \
  --location=northamerica-south1 \
  --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update "gs://$PROJECT-tfstate" --versioning

terraform init -backend-config="bucket=$PROJECT-tfstate"
terraform plan -var="project_id=$PROJECT"
terraform apply -var="project_id=$PROJECT"
```

Después, [configura la variable de GitHub](#ponerlo-en-marcha-una-sola-vez).
En un segundo proyecto, ajusta también los valores del workflow y
`TF_VAR_github_repository` y `TF_VAR_github_repository_id`.

Con la VM creada, el orden es: primer arranque (solo), entrar por SSH, escribir
el token y reiniciar el proyecto con `devkit stop` y `devkit up`.

### El primer arranque

Al terminar `apply`, la VM enciende y `startup.sh` corre solo, como root. No
instales nada a mano. Además de instalar el [apagado
automático](#cómo-se-apaga):

1. Instala Docker desde su repositorio oficial, con el [tope de la caché de
   build](#ciclo-de-ahorro-apagar-y-encender) ya puesto.
2. Agrega a `devkit_user` al grupo `docker`.
3. Instala el proyecto devkit con lo que declaraste: `TF_VAR_devkit_version`
   (con `dev`, la rama `main`) y `TF_VAR_devkit_repo`, que queda como
   `DEVKIT_REPO` en `~/.devkit/<proyecto>/devkit.env`.
4. Levanta los contenedores, todavía sin secretos.

Tarda unos minutos. Para seguirlo, [entra por SSH](#entrar-por-iap):

```sh
sudo journalctl -f -u google-startup-scripts.service
```

Se sale con Ctrl-C. Si algo falla, el motivo está en ese log, en una línea
`devkit-startup:`, y el siguiente arranque reintenta.

El log sigue abierto aunque el arranque haya terminado. Como levantar los
contenedores es su último paso, acabó cuando este comando muestra los dos,
`devkit-<proyecto>` y `devkit-<proyecto>-proxy` (con el proyecto por defecto,
`devkit-devkit` y `devkit-devkit-proxy`):

```sh
sudo docker ps --format '{{.Names}}'
```

No sigas antes: `~/.devkit` puede no existir todavía, y tu `stop` y `up` se
cruzarían con el `up` del arranque.

### El paso manual: el token de Bitwarden

El arranque deja `~/.devkit/bws-token` vacío. Dentro de la VM, escribe ahí el
token (el comando lo pide y no lo muestra ni lo guarda en el historial):

```sh
read -rsp 'Token: ' token && printf '%s' "$token" > ~/.devkit/bws-token; unset token
```

Después, detén el proyecto y vuelve a levantarlo para que el contenedor lea los
secretos (`devkit` es el valor de `TF_VAR_devkit_project`). Si abriste la sesión
SSH mientras corría el primer arranque, antes sal y vuelve a entrar: la sesión
vieja no tiene el grupo `docker` y `devkit` falla con `permission denied`.

```sh
chmod 600 ~/.devkit/bws-token
~/.devkit/bin/devkit stop devkit
~/.devkit/bin/devkit up devkit
```

No uses `recreate` en este paso, aunque el aviso del log lo sugiera: antes de
recrear lee `.devkit/devkit.toml` del repositorio clonado, y un repositorio
privado aún no está clonado porque el primer arranque corrió sin secretos.

`up` no aplica `apt` ni `domains`. Si el `.devkit/devkit.toml` de tu repositorio
declara alguno, entra con `~/.devkit/bin/devkit shell devkit`, que espera a que
el arranque termine, sal con `exit` y corre `~/.devkit/bin/devkit recreate
devkit`.

La identidad de git nace con los valores de ejemplo. Para usar otra, cambia
`GIT_USER_NAME` y `GIT_USER_EMAIL` en `~/.devkit/<proyecto>/devkit.env` antes del
`up`.

### Si la cuenta aún no existe

La VM crea la cuenta `devkit_user` cuando recibe tu llave SSH, y eso puede pasar
después del primer arranque. En ese caso el script instala Docker, se detiene con
`no existe el usuario <usuario>` en el log y no instala el proyecto. Entra por SSH
con ese usuario y escribe el token:

```sh
mkdir -p -m 700 ~/.devkit && touch ~/.devkit/bws-token && chmod 600 ~/.devkit/bws-token
read -rsp 'Token: ' token && printf '%s' "$token" > ~/.devkit/bws-token; unset token
```

Luego repite el arranque:

```sh
sudo google_metadata_script_runner startup
```

Ahora instala el proyecto y lo levanta ya con secretos: no hace falta `stop` ni
`up`. Antes de usar `devkit`, o `docker` sin `sudo`, sal y vuelve a entrar.

La identidad de git queda con los valores de ejemplo. Para usar otra, cambia
`GIT_USER_NAME` y `GIT_USER_EMAIL` en `~/.devkit/<proyecto>/devkit.env` y corre
`~/.devkit/bin/devkit up <proyecto>`. Si tu repositorio declara `apt` o
`domains`, aplícalos con `recreate`, como arriba.

### Un proyecto ya instalado

Con el proyecto instalado, los arranques no lo descargan ni lo cambian, aunque
Terraform declare otra versión u otro repositorio. Si lo instalas a mano después
de un arranque fallido, pon tu `DEVKIT_REPO` en `devkit.env`: mientras tenga el
valor de ejemplo y difiera del declarado, el arranque lo da por incompleto y
escribe el de Terraform.

### Un segundo proyecto

No copies archivos: cambia `project_id` (y lo que difiera) con `-var`, y apunta
el backend a su propio bucket con
`terraform init -reconfigure -backend-config="bucket=<proyecto>-tfstate"`.

El bucket y `project_id` deben ser **del mismo proyecto**. Si no coinciden,
`plan` propone destruir una VM y crear otra: no apliques un plan con
destrucciones que no esperabas.

## Entrar por IAP

El puerto 22 solo acepta conexiones desde el rango de IAP
(`35.235.240.0/20`). Tu usuario necesita el rol
`roles/iap.tunnelResourceAccessor` y permiso para entrar a la VM
(`roles/compute.instanceAdmin.v1` alcanza).

```sh
gcloud compute ssh devkit --project=devkit-dcz \
  --zone=northamerica-south1-a --tunnel-through-iap
```

## Ciclo de ahorro: apagar y encender

Apagada, la VM no cobra cómputo; el disco sigue cobrando y conserva todo.

```sh
# Apagar
gcloud compute instances stop devkit --project=devkit-dcz \
  --zone=northamerica-south1-a

# Encender
gcloud compute instances start devkit --project=devkit-dcz \
  --zone=northamerica-south1-a
```

No hace falta nada más. En cada encendido, el script de arranque (`startup.sh`)
repasa esto, en orden. Lo que ya está instalado no se vuelve a instalar:

1. Instala el temporizador de [apagado automático](#cómo-se-apaga).
2. Pone el tope de 512 MB a la caché de build en `/etc/docker/daemon.json`. En
   una VM ya desplegada que no tenía el archivo, lo crea y reinicia el demonio de
   Docker **una sola vez**, lo que detiene los contenedores hasta el paso 7: si
   disparas ese arranque a mano, hazlo sin agentes en curso. Un `daemon.json` tuyo
   sin `defaultKeepStorage` no se toca; el log muestra el bloque que le falta.
3. Instala Docker si falta y agrega al usuario al grupo `docker`.
4. Si `~/.devkit/bws-token` falta o está vacío, lo avisa en el log y sigue:
   devkit arranca sin secretos.
5. [Instala el proyecto devkit](#el-primer-arranque) si falta.
6. Borra las imágenes de Docker sin etiqueta que dejan las reconstrucciones
   (`docker image prune -f`). Las etiquetadas y las que usa un contenedor se
   quedan.
7. Levanta los contenedores. Cómo lo hace depende de si `dev` ya existe:

| Al arrancar | Qué hace |
|---|---|
| `dev` existe | `docker start` de `proxy` y `dev`. No reconstruye ni recrea `dev`: `/workspace` queda como estaba. |
| `dev` existe y falta `proxy`, o quedó en `net-open` | Recrea solo `proxy`, con la lista blanca, y arranca `dev`. |
| `dev` no existe | `devkit up`, como el dueño de `~/.devkit`. |

El arranque no aplica cambios del template ni de `apt`. Para eso corre `devkit
up` o `devkit recreate` a mano. `/workspace` es un volumen y sobrevive aunque
`dev` se recree, pero `apt` y `domains` salen de `origin/<rama>`: commitea y
pushea antes los cambios que quieras aplicar.

El script que corre la VM está en sus metadatos, no en el disco: un cambio en
`startup.sh` o `apagado.sh` llega con `terraform apply`, que actualiza la VM sin
recrearla, y se instala en el siguiente arranque.

Si tras unos minutos los contenedores no aparecen, mira el log desde la VM:

```sh
sudo journalctl -u google-startup-scripts.service
```

Para repetir el arranque sin reiniciar: `sudo google_metadata_script_runner startup`.

## Se apaga sola y se vuelve a encender

El ciclo: la VM vive mientras hay trabajo, se apaga cuando se acaba y se
enciende cuando llega más.

### Cómo se apaga

El script de arranque instala en el host el temporizador
`devkit-apagado.timer`, que cada 5 minutos corre `apagado.sh`. Con 2 lecturas
ociosas seguidas, la VM ejecuta `shutdown -h now` y queda en `TERMINATED`, igual
que con `instances stop`. No necesita credenciales de GCP. El plazo es de 5 a
10 minutos desde que se acaba el trabajo, y de unos 10 desde que la VM enciende.

Una lectura es ociosa solo si se cumple todo esto. Cualquier otro resultado
vuelve la cuenta a cero:

- El proyecto configurado, y todo otro contenedor `dev` en marcha, responde `0`
  a `devkit-run --ocioso`: sin agentes, sin cards `En progreso` ni en `Revisión
  automática`, cola vacía y ningún PR con una acción pendiente del bucle
  (cerrar, corregir, revisar). Una Épica `En progreso` no cuenta: cuentan sus
  hijas.

Si Notion, GitHub o Docker no responden, el contenedor está caído o un proyecto
tiene una versión sin `--ocioso`, la VM **no** se apaga. El motivo queda en el
log:

```sh
sudo journalctl -u devkit-apagado.service
```

Las conexiones SSH (sesión, `scp` o reenvío de puertos) no cuentan: **la VM
puede apagarse con alguien conectado**. Es deliberado, porque una terminal
olvidada la mantendría encendida y cobrando. Lo que corras a mano en la VM
(`tmux`, `nohup`, un `claude` interactivo) no cuenta como trabajo, ni siquiera
con la sesión abierta. Si necesitas la VM encendida, [desactiva antes el
apagado](#configurarlo-o-desactivarlo) o, si ya se apagó, [vuelve a
encenderla](#ciclo-de-ahorro-apagar-y-encender).

### Configurarlo o desactivarlo

Se configura en la VM, sin tocar Terraform, en `/etc/default/devkit-apagado`.
El primer arranque lo crea sin fijar valores: trae los de fábrica comentados, así
un cambio de fábrica llega solo. Para fijar uno, quita el `#` de su línea; los
arranques lo conservan.

| Variable | Por defecto | Qué hace |
|---|---|---|
| `DEVKIT_APAGADO` | `on` | Cualquier otro valor (`off`) lo desactiva. |
| `DEVKIT_APAGADO_LECTURAS` | `2` | Lecturas ociosas seguidas antes de apagar (mínimo 2). |
| `DEVKIT_APAGADO_MINUTOS` | `5` | Minutos entre lecturas. |

```sh
# Desactivar. Vale desde la siguiente lectura.
sudo sed -i 's/^#\?DEVKIT_APAGADO=.*/DEVKIT_APAGADO=off/' /etc/default/devkit-apagado
```

`DEVKIT_APAGADO` y `DEVKIT_APAGADO_LECTURAS` valen desde la siguiente lectura.
Un cambio de `DEVKIT_APAGADO_MINUTOS` se aplica con `sudo
google_metadata_script_runner startup` o en el siguiente arranque.

### En una VM ya desplegada

El temporizador y los cambios de sus valores de fábrica llegan con dos pasos:

1. En Cloud Shell, desde `infra/gcp/`, con un clon al día:
   `terraform apply -var="project_id=devkit-dcz"`.
2. Un arranque de la VM: reiníciala o, dentro de ella, corre
   `sudo google_metadata_script_runner startup`.

Ese arranque pone al día `/etc/default/devkit-apagado` **solo si está byte a byte
como lo escribió la versión que fijaba 3 lecturas**: lo reemplaza por el archivo
sin valores fijos y pasan a regir 2 lecturas. Lo compara una sola vez (la marca
es `/var/lib/devkit-apagado.conf-revisada`); después no vuelve a tocarlo, aunque
vuelvas a poner 3.

Si lo habías editado, queda igual. Para que las lecturas vuelvan a seguir el
valor de fábrica, comenta esa línea (vale desde la siguiente lectura):

```sh
sudo sed -i 's/^DEVKIT_APAGADO_LECTURAS=/#&/' /etc/default/devkit-apagado
```

Límite: si querías 3 lecturas y nunca editaste el archivo, recibes 2, porque no
hay forma de distinguirlo. Para fijar 3, escríbelo:

```sh
echo DEVKIT_APAGADO_LECTURAS=3 | sudo tee -a /etc/default/devkit-apagado
```

### Quién la vuelve a encender

| Qué pasa con la VM apagada | ¿La enciende? |
|---|---|
| Se mergea un PR a `main` | Sí: [la Action de GitHub](#encender-la-vm-al-mergear-un-pr). |
| Mueves una card a `Lista` en Notion | No. |
| Comentas una card en `Lista para merge` | No. |

En los casos sin disparador, enciéndela a mano con [`gcloud compute instances
start`](#ciclo-de-ahorro-apagar-y-encender).

Si la Action no está configurada o falla, el PR mergeado no corre su
`task-close.sh` hasta el siguiente encendido y la card se queda en `Lista para
merge`. No se pierde nada; si pasaron más de 48 horas desde el merge, corre
`/project-status` para cerrarla.

## Encender la VM al mergear un PR

Con la VM apagada nadie corre `task-close.sh`: la card no pasa a `Hecha` y la
cola no avanza. La Action `.github/workflows/encender-vm.yml` se dispara al
mergear un PR a `main` y hace una sola cosa: `gcloud compute instances start`.
Con la VM encendida no pasa nada. Encendida la VM, el script de arranque levanta
devkit y el bucle cierra los PRs mergeados en las últimas 48 horas. Entre el
merge y el retome pasan minutos.

No cubre mover una card a `Lista` en Notion con la VM apagada: eso no abre
ningún PR.

### Qué permisos pide

La Action no usa llaves. Con Workload Identity Federation, GitHub firma un token
por ejecución y GCP lo cambia por uno de acceso de corta vida (`encender.tf`).

| Permiso | Dónde | Para qué |
|---|---|---|
| `compute.instances.start`, `compute.instances.get` | solo la instancia `devkit` | Arrancarla. |
| `compute.zoneOperations.get` | proyecto, solo lectura | Saber si el arranque falló (no se puede dar sobre la instancia). |

No puede crear, borrar, apagar ni modificar nada. En GitHub pide solo
`id-token: write`.

GCP solo entrega el token si la ejecución viene del repositorio
`byroncz/dotfiles` (nombre e id numérico) **y** del archivo `encender-vm.yml` en
su versión de `main`. Renombrar el archivo o la rama principal exige cambiar la
condición en `encender.tf`.

El workflow usa `pull_request_target`, que corre la versión de `main`. No le
agregues `checkout` ni ejecutes nada del PR.

### Ponerlo en marcha (una sola vez)

En Cloud Shell, desde `infra/gcp/`, con un clon al día:

```sh
PROJECT=devkit-dcz
gcloud services enable iam.googleapis.com sts.googleapis.com \
  cloudresourcemanager.googleapis.com --project="$PROJECT"
terraform init -backend-config="bucket=$PROJECT-tfstate"
terraform apply -var="project_id=$PROJECT"
terraform output -raw wif_provider
```

Copia ese último valor en una **variable** del repositorio (no es un secreto),
llamada `GCP_WIF_PROVIDER`: en GitHub, *Settings → Secrets and variables →
Actions → Variables*, o con `gh`:

```sh
gh variable set GCP_WIF_PROVIDER -R byroncz/dotfiles \
  --body "$(terraform output -raw wif_provider)"
```

Mientras la variable no exista, la Action sale como omitida (`skipped`).

Para comprobarlo: apaga la VM, mergea un PR y mira la ejecución en la pestaña
*Actions*. Si falla, el error está en su log; enciende la VM a mano (ver
[Ciclo de ahorro](#ciclo-de-ahorro-apagar-y-encender)). Si pasaron más de 48
horas desde el merge, corre `/project-status` para cerrar la card.

### Comprobar que no hay llaves

```sh
# En GitHub: ningún secreto de GCP (hoy no hay ninguno).
gh secret list -R byroncz/dotfiles
# En el repo: ninguna llave commiteada (sin resultados).
git grep -nE 'BEGIN [A-Z ]*PRIVATE KEY|private_key"[[:space:]]*:'
# En GCP: ninguna llave creada por un usuario en ninguna cuenta (sin resultados).
for sa in $(gcloud iam service-accounts list --project=devkit-dcz --format="value(email)"); do
  gcloud iam service-accounts keys list --iam-account="$sa" \
    --project=devkit-dcz --managed-by=user
done
```

Para ver qué tiene dado la identidad federada:

```sh
gcloud compute instances get-iam-policy devkit --project=devkit-dcz \
  --zone=northamerica-south1-a
gcloud projects get-iam-policy devkit-dcz --flatten="bindings[].members" \
  --filter="bindings.members:principalSet" \
  --format="table(bindings.role,bindings.members)"
```

### Revocar el acceso

Para cortarlo ya, desactiva el pool: no entrega tokens nuevos y los que ya
entregó dejan de servir.

```sh
gcloud iam workload-identity-pools update devkit-github \
  --project=devkit-dcz --location=global --disabled
```

Para reactivarlo, el mismo comando con `--no-disabled`. Para quitarlo del todo,
borra `encender.tf` y el workflow en un PR, corre `terraform apply` y borra la
variable (`gh variable delete GCP_WIF_PROVIDER -R byroncz/dotfiles`).

GCP retiene 30 días el nombre de un pool o de un rol borrado: si los vuelves a
crear antes en el mismo proyecto, recupéralos (`undelete`) e impórtalos.

## Respaldo de las credenciales de Claude

El bucket `<proyecto>-devkit-respaldo` guarda, por proyecto devkit, los dos
archivos del volumen que no se regeneran solos: `claude/<nombre>/.credentials.json`
y `claude/<nombre>/.claude.json`.

| Cuándo | Qué pasa |
|---|---|
| Se cierra una card | `task-close.sh` sube los dos archivos. Si falla, lo anota en `/run/devkit/watch.log` y el cierre sigue. |
| Arranca el contenedor | El arranque baja solo los archivos que falten (volumen nuevo). Si existen, no los toca. |
| Quieres volver al respaldo | `dk --restaurar-claude` dentro del contenedor: pide confirmación y sobrescribe. |

Si en un volumen nuevo el arranque no pudo bajar el respaldo, Claude crea un
`.claude.json` vacío y los siguientes arranques ya no lo reponen: usa
`dk --restaurar-claude` **antes del siguiente cierre de card**. Si ya se cerró
alguna, ese cierre subió el archivo nuevo encima del respaldo bueno: primero
[recupera una versión anterior](#recuperar-una-versión-anterior) de cada archivo
afectado.

El primer respaldo lo crea el primer cierre de card en la VM. Un equipo que no es
esta VM (el portátil, por ejemplo) no tiene cuenta de servicio: ni sube ni baja,
avisa y sigue.

**Qué puede hacer la VM.** Leer, escribir y borrar objetos de ese bucket
(`roles/storage.objectUser` sobre el bucket) y nada más: la cuenta no tiene roles
sobre el proyecto. Todo proceso de cualquier contenedor devkit de esta VM puede
pedir ese token, así que un proyecto puede leer las credenciales respaldadas de
otro. No crees en esta VM un proyecto en el que no confíes, ni des más roles a
esta cuenta.

### Aplicarlo a una VM que ya existe

`terraform apply` **apaga la VM** para ponerle la cuenta de servicio y la vuelve a
encender (el disco no se toca): hazlo sin agentes en curso. Habilita antes la API
(`gcloud services enable iam.googleapis.com`). Después, dentro de la VM,
reconstruye los contenedores para que el proxy y la imagen traigan el cambio:
`devkit recreate devkit`.

### Recuperar una versión anterior

Si el último respaldo quedó mal, las versiones de los últimos 30 días siguen en el
bucket. En Cloud Shell:

```sh
OBJ="gs://devkit-dcz-devkit-respaldo/claude/devkit/.credentials.json"
gcloud storage ls -a "$OBJ"              # lista las versiones, con #<generación>
gcloud storage cp "$OBJ#<generación>" "$OBJ"   # la vuelve la vigente
```

Luego, dentro del contenedor, `dk --restaurar-claude`.

## Desmontar

El orden importa. Antes, copia fuera de la VM lo que quieras conservar: el
disco se borra con ella. `destroy` borra también el bucket de respaldo con todas
sus versiones: si quieres conservar las credenciales, cópialas antes fuera del
proyecto de GCP y fuera de cualquier clon de git.

```sh
PROJECT=devkit-dcz
# En un Cloud Shell o un clon nuevo, `destroy` necesita antes el backend.
terraform init -backend-config="bucket=$PROJECT-tfstate"

# 1. Borra la VM, la regla, la subred, la red, la cuenta de servicio, la
#    identidad de GitHub con sus roles y el bucket de respaldo con las
#    credenciales guardadas.
terraform destroy -var="project_id=$PROJECT"

# 2. Desvincula la facturación: desde aquí el proyecto no puede generar cargos.
gcloud billing projects unlink "$PROJECT"

# 3. Apaga el proyecto. Se borra 30 días después, con el bucket del estado.
gcloud projects delete "$PROJECT"
```

## Dónde vive el estado

**Decisión: en un bucket de GCS del mismo proyecto (`<proyecto>-tfstate`), con
versionado.**

- El estado local vive en la carpeta personal de Cloud Shell, que Google borra
  tras 120 días sin uso. Sin estado no hay `terraform destroy`: habría que
  importar los recursos uno por uno.
- En el bucket sobrevive a Cloud Shell, se puede usar desde cualquier máquina,
  tiene bloqueo (dos `apply` a la vez no lo corrompen) y el versionado permite
  volver a una copia anterior.
- El bucket muere con el proyecto, y está bien: el estado solo sirve para
  gestionar recursos de ese proyecto.
- El bucket se crea con `gcloud`, no con este Terraform: un `destroy` borraría
  el lugar donde guarda su propio estado.
- Costo: un archivo de pocos KB, despreciable.

Un estado nunca se commitea (`.gitignore` excluye `*.tfstate`).

### Conciliar `devkit-dcz` con este código (una sola vez)

La VM de `devkit-dcz` se desplegó desde `~/devkit-infra`, en Cloud Shell, con
estado local. Son dos pasos, en este orden.

**1. Comprobar que el código describe lo desplegado.** Se hace sobre un clon
desechable y con una copia del estado: no cambia la infraestructura ni el
estado original, y no necesita el bucket.

```sh
tmp=$(mktemp -d)
git clone --depth 1 https://github.com/byroncz/dotfiles "$tmp/repo"
cd "$tmp/repo/infra/gcp"
cp ~/devkit-infra/terraform.tfstate .
# Reemplaza el backend "gcs" por uno local, solo en este clon.
printf 'terraform {\n  backend "local" {}\n}\n' > backend_override.tf
terraform init
terraform plan   # ver abajo qué debe decir
cd ~ && rm -rf "$tmp"
```

`plan` debe decir `0 to destroy`. Lo único que puede proponer es lo que la VM
aún no tenga: el bucket, la cuenta de servicio y su rol (3 recursos), los de
`encender.tf` (6 recursos), y sobre la
instancia, `service_account`, `allow_stopping_for_update` y
`metadata.startup-script`.

Si `plan` propone crear y destruir los mismos recursos, sus direcciones no
coinciden: compara `terraform state list` con los `resource` de `main.tf`. Con
cualquier otro cambio en el plan, no sigas.

La restricción del proveedor (`~> 8.0`) no se copió del despliegue original:
este paso es el que confirma que sirve para ese estado.

**2. Mover el estado al bucket.** Desde `infra/gcp/`, en un clon sin
`backend_override.tf`:

```sh
PROJECT=devkit-dcz
gcloud services enable storage.googleapis.com --project="$PROJECT"
gcloud storage buckets create "gs://$PROJECT-tfstate" --project="$PROJECT" \
  --location=northamerica-south1 \
  --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update "gs://$PROJECT-tfstate" --versioning

cp ~/devkit-infra/terraform.tfstate .
terraform init -migrate-state -backend-config="bucket=$PROJECT-tfstate"
terraform plan   # lo mismo que en el paso 1
```

Responde `yes` a la pregunta de copiar el estado. Después borra la copia local
(`rm terraform.tfstate*`) y no vuelvas a aplicar desde `~/devkit-infra`: su
estado queda viejo.
