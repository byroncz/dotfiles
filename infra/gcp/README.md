# VM de devkit en GCP

Terraform de la máquina donde corre devkit: una red propia, una subred, una
regla de firewall para IAP y una VM Spot ARM64 (`c4a-standard-2`, Debian 13, disco
`hyperdisk-balanced` de 15 GB), más un bucket para respaldar las credenciales de
Claude y la cuenta de servicio de la VM, que solo alcanza ese bucket. También
declara lo que [enciende la VM cuando hay
trabajo](#el-vigilante-que-la-enciende): un sondeo de Cloud Scheduler que lanza
un job de Cloud Run, y la identidad con la que GitHub la enciende tras un merge.
En `devkit-dcz` el sondeo [está pausado a propósito](#pausar-y-reanudar-el-sondeo):
lo único que la enciende solo es un `push` a `main`. Los valores están en
`variables.tf`; por defecto describen el proyecto `devkit-dcz`.

Los comandos se corren en Cloud Shell (trae `terraform` y `gcloud`), desde
`infra/gcp/`. Antes de cualquier `plan`, `apply` o `destroy`, define estas tres
variables:

```sh
export TF_VAR_devkit_user="<usuario>"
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

El sondeo de Cloud Scheduler va en `us-south1`, no en la región del resto. Otra
región se indica con `TF_VAR_region_sondeo` ([cuándo](#el-vigilante-que-la-enciende)).

Fuera de este Terraform, porque deben sobrevivir a `terraform destroy`: el
proyecto, su vínculo de facturación y la alerta de presupuesto (vive en la
cuenta de facturación).

## `devkit` o la ruta completa

[El arranque](#ciclo-de-ahorro-apagar-y-encender) pone `devkit` en el `PATH` de
`devkit_user`. En una sesión SSH interactiva basta `devkit`.

Fuera de una sesión interactiva (`gcloud compute ssh ... --command='...'`, un
cron o una unidad de systemd), la forma correcta es la ruta completa,
`~/.devkit/bin/devkit`: el `.bashrc` de Debian sale antes de llegar a esa línea
si el shell no es interactivo, y cron y systemd no lo leen. Una unidad de systemd
no expande `~`: ahí escribe `/home/<usuario>/.devkit/bin/devkit`.

Los comandos de esta página usan la ruta completa porque funciona en los dos
casos.

## Antes de un `apply` sobre una VM que ya existe

La VM de `devkit-dcz` ya es Spot con 15 GB (se recreó el 2026-12-29). **Un
`apply` que reemplaza la instancia borra su disco.** Los dos casos conocidos:

- Una VM desplegada desde este módulo antes de DEVKIT-541 y no recreada: un
  `apply` con los valores por defecto la pasa a Spot, y eso la reemplaza.
- Cualquier VM, si el `apply` cambia `provisioning_model`, también por olvidar el
  `-var` con el que se creó.

Puede haber otros, así que decide el `plan`. Antes de aplicar, corre `terraform
plan`: si propone reemplazar la instancia (`must be replaced`), no apliques y
sigue [Recrear la VM](#recrear-la-vm).

Además, **un `apply` reanuda el sondeo pausado**: si estaba pausado, [vuelve a
pausarlo](#pausar-y-reanudar-el-sondeo) al terminar.

## Recrear la VM

Con este procedimiento se recreó `devkit-dcz` el 2026-12-29, salvo el respaldo
de `/workspace`, que hubo que hacer aparte. Sirve igual para otra VM anterior a
DEVKIT-541 o para [volver a estándar](#volver-a-estándar).

El plan real (2026-12-28, `main` en `8a27b51`) reemplaza la instancia, con su
disco de arranque, y el permiso del vigilante (`arrancar_vm`); nada más. Sigue
los pasos en orden, en una sola pasada. En Cloud Shell, define:

```sh
VM='--project=devkit-dcz --zone=northamerica-south1-a'
```

### Qué vive solo en el disco de arranque

| Qué y dónde | Lo crea | Al recrear |
|---|---|---|
| `/workspace` (volumen `workspace-devkit` desde DEVKIT-478, devkit 2.0.0): cambios sin commit, ramas sin push, stashes, `sandbox.local/`, `*.local`, `.devkit/costos.log` | `compose.yaml`, `entrypoint.sh` | **Respaldar**; solo lo pusheado se regenera |
| `~/.claude` (volumen `claude-devkit`): `.credentials.json`, `.claude.json` | Claude Code | **Ya respaldados** en el [bucket](#respaldo-de-las-credenciales-de-claude) |
| Resto de ese volumen: memoria de los agentes y transcripciones (`projects/`), `history.jsonl` | Claude Code | **Respaldar** |
| `/commandhistory` (volumen `history-devkit`): historial de la shell | `Dockerfile` | **Respaldar** |
| `~/.devkit/devkit/devkit.env`: identidad de git | `new-project.sh` | **Respaldar**: nace con valores de ejemplo |
| `~/.devkit/bws-token` | tú | No se copia: ten el token o genera otro en Bitwarden |
| `/etc/default/devkit-apagado`, `/etc/docker/daemon.json` | `startup.sh` | Se regeneran; **respaldar** lo que hayas editado |
| Otros proyectos de `~/.devkit/` y sus volúmenes | `new-project.sh` | **Respaldar**: el arranque solo instala `devkit` |
| Lo que dejaste a mano en tu carpeta del host | tú | **Respaldar** |
| Resto de `~/.devkit/`, temporizador, Docker, imágenes, logs | `new-project.sh`, `startup.sh` | Se regeneran (los logs, vacíos) |

Un contenedor creado antes de DEVKIT-478 y nunca recreado no tiene ese volumen:
`/workspace` vive dentro del contenedor, y el [paso 2](#2-respaldar) lo respalda
igual, con `docker cp`.

### 1. Comprobar

```sh
# ¿El sondeo está PAUSED o ENABLED? Anótalo: al terminar lo dejas igual.
gcloud scheduler jobs describe devkit-sondeo --project=devkit-dcz \
  --location=us-south1 --format='value(state)'
# Solo si está ENABLED: busca una ejecución de los últimos 10 minutos (hora UTC).
date -u
gcloud run jobs executions list --job=devkit-pasada \
  --project=devkit-dcz --region=northamerica-south1 \
  --sort-by=~metadata.creationTimestamp --limit=3
# Expulsiones de Spot: cada preemptionRate debe ser 0.0.
gcloud beta compute advice capacity-history $VM --machine-type=c4a-standard-2 \
  --provisioning-model=SPOT --types=PREEMPTION,PRICE
```

Si `capacity-history` falla, no sigas. Un sondeo pausado o sin ejecuciones
recientes, en cambio, no detiene el procedimiento, ni hacia Spot ni de vuelta a
estándar. Mientras siga así, una Spot expulsada no vuelve hasta el siguiente
merge o un encendido a mano.

Ten a mano el token de Bitwarden y [desactiva el
vigilante](#desactivarlo-y-reactivarlo) por los dos caminos; si no llegas al
`apply`, [deshaz los preparativos](#si-abandonas-antes-del-apply). En Cloud
Shell:

```sh
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
gh workflow disable encender-vm -R byroncz/dotfiles
```

Si la VM está en `TERMINATED` no hay nada corriendo:
[enciéndela](#ciclo-de-ahorro-apagar-y-encender) para respaldar y [entra por
SSH](#entrar-por-iap):

```sh
sudo systemctl stop devkit-apagado.timer   # vuelve en el siguiente arranque
dr() { docker exec devkit-devkit sh -c '. /run/devkit/env 2>/dev/null; "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" "$@"' sh "$@"; }
dr --pausa                      # termina lo que está en curso; no toma cards nuevas
dr --agentes-vivos              # esperado: sin agentes vivos (si hay, espera y repite)
~/.devkit/bin/devkit ls         # esperado: solo devkit
```

En Notion no debe quedar ninguna Tarea en `En progreso` ni en `Revisión
automática`, salvo la de esta recreación. Si `ls` muestra más proyectos, repite
`--pausa` y `--agentes-vivos` en el contenedor de cada uno (`devkit-<proyecto>`);
los pasos 2 y 4 los respaldan y restauran.

### 2. Respaldar

En la VM. El primer comando pone al día el bucket: debe decir `subido` dos veces.

El bloque se detiene en el primer comando que falla y termina con `respaldo:
FALLÓ`; sigue solo si termina con `respaldo: todos los comandos terminaron
bien`. Para repetirlo tras un fallo, arranca cada proyecto que haya quedado
detenido (`docker start devkit-<p>-proxy devkit-<p>`), espera a que esté listo y
vuelve a pausarlo como en el [paso 1](#1-comprobar).

```sh
(   # en una subshell: un fallo corta el respaldo sin cerrar tu sesión SSH
  set -e
  trap '[ $? = 0 ] && echo "respaldo: todos los comandos terminaron bien" || echo "respaldo: FALLÓ; el error está arriba. No sigas."' EXIT
  docker exec devkit-devkit sh -c '. /run/devkit/env 2>/dev/null; bash "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/claude-respaldo.sh" subir'
  ~/.devkit/bin/devkit stop devkit
  mkdir -p -m 700 ~/respaldo
  cd ~/respaldo
  v=/var/lib/docker/volumes
  if docker volume inspect workspace-devkit >/dev/null 2>&1; then
    sudo tar --numeric-owner -C $v/workspace-devkit/_data -czf workspace.tgz .
  else   # sin volumen, /workspace vive dentro del contenedor
    docker cp devkit-devkit:/workspace - >workspace-capa.tar
    gzip -nc workspace-capa.tar >workspace-capa.tgz
    rm workspace-capa.tar
  fi
  sudo tar --numeric-owner -C $v/claude-devkit/_data -czf claude.tgz .
  sudo tar --numeric-owner -C $v/history-devkit/_data -czf history.tgz .
  cp ~/.devkit/devkit/devkit.env devkit.env
  cp /etc/default/devkit-apagado apagado.conf
  if [ -e /etc/docker/daemon.json ]; then cp /etc/docker/daemon.json daemon.json; fi
  sudo tar -C "$HOME" --exclude=./respaldo --exclude=./.devkit -czf home.tgz .
  # Los demás proyectos (si solo está devkit, no hace nada)
  proyectos=$(~/.devkit/bin/devkit ls)   # en la línea del `for`, su fallo no cortaría
  for p in $proyectos; do
    [ "$p" != devkit ] || continue
    ~/.devkit/bin/devkit stop "$p"
    for n in claude history; do
      sudo tar --numeric-owner -C "$v/$n-$p/_data" -czf "$n-$p.tgz" .
    done
    if docker volume inspect "workspace-$p" >/dev/null 2>&1; then
      sudo tar --numeric-owner -C "$v/workspace-$p/_data" -czf "workspace-$p.tgz" .
    else   # sin volumen (hasta la 1.2.0), /workspace vive dentro del contenedor
      docker cp "devkit-$p:/workspace" - >"capa-$p.tar"
      gzip -nc "capa-$p.tar" >"capa-$p.tgz"
      rm "capa-$p.tar"
    fi
    cp ~/.devkit/"$p"/devkit.env "$p.devkit.env"
    cp ~/.devkit/"$p"/.env "$p.compose.env"      # versión y puerto, para reinstalar
  done
  sudo chown "$USER" ./*.tgz
  chmod 600 ./*
)
```

La copia de `/workspace` de `devkit` se llama `workspace.tgz` si salió del
volumen y `workspace-capa.tgz` si salió del contenedor con `docker cp`. La de
cada otro proyecto, `workspace-<p>.tgz` o `capa-<p>.tgz`.

En Cloud Shell, saca la copia y revisa cada `.tgz`. Debe salir un `ok` por copia:
cuatro, más tres por cada otro proyecto.

```sh
gcloud compute scp --recurse devkit:respaldo ~/ $VM --tunnel-through-iap
for f in ~/respaldo/*.tgz; do
  n=$(stat -c %s "$f")
  if [ "$n" -ge 120 ] && tar -tzf "$f" >/dev/null; then echo "ok $f ($n bytes)"
  else echo "SOSPECHOSA $f ($n bytes)"; fi
done
```

Una copia sale `SOSPECHOSA` si pesa menos de 120 bytes o si `tar` no la puede
leer. El tamaño se mira aparte porque `tar -tzf` sale bien, sin listar nada, ante
una copia de 0 o de 20 bytes. El umbral sale de medidas con GNU tar 1.35: un
`tar` que falla puede dejar 0 o 20 bytes; uno sin entradas pesa 45 y el de un
directorio vacío, unos 100. Con un solo archivo dentro, aunque esté vacío, ya
pasa de 130.

**Con una copia `SOSPECHOSA`, o si falta alguna, no sigas hasta rehacerla:**
repite en la VM el bloque de arriba, como tras un fallo, y vuelve a correr este.

Con todas en `ok`, detén la VM y, como red de seguridad para lo que el inventario
no vea, toma una instantánea del disco:

```sh
gcloud compute instances stop devkit $VM
gcloud compute disks snapshot devkit $VM --snapshot-names=devkit-antes-de-recrear
gcloud compute snapshots describe devkit-antes-de-recrear --project=devkit-dcz \
  --format='value(status,storageBytes)'     # esperado: READY y su tamaño
```

La instantánea cobra por `storageBytes`, no por el tamaño del disco: como referencia, 0,05
a 0,065 USD por GB al mes (menos de 1 USD con 10 GB); confírmalo en la [página de
precios](https://cloud.google.com/compute/disks-image-pricing).

#### Si abandonas antes del `apply`

Reactiva el workflow, en Cloud Shell:

```sh
gh workflow enable encender-vm -R byroncz/dotfiles
```

El sondeo queda como estaba: solo si en el paso 1 decía `ENABLED`,
[reanúdalo](#pausar-y-reanudar-el-sondeo).

Si la VM quedó detenida,
[enciéndela](#ciclo-de-ahorro-apagar-y-encender). En la VM:

- `sudo systemctl start devkit-apagado.timer`: sin él no se apaga sola y sigue
  cobrando.
- Si no corriste el paso 2, `dr --reanudar` en cada contenedor que pausaste.
- Si lo corriste, arranca cada proyecto detenido con
  `docker start devkit-<p>-proxy devkit-<p>`; la pausa se borró al detenerlo. No
  uses `devkit up`: puede recrear el contenedor y, sin volumen, borrar
  `/workspace`.
- Con todos los proyectos arriba, borra lo que hayas creado en el paso 2:
  `rm -rf ~/respaldo` en la VM y en Cloud Shell (incluye credenciales) y, en
  Cloud Shell, `gcloud compute snapshots delete devkit-antes-de-recrear
  --project=devkit-dcz`. Si la instantánea se queda, sigue cobrando y, al
  reintentar, la nueva no se crea porque el nombre ya existe: el `READY` que
  verías sería el de la vieja.

### 3. Un solo `apply`: Spot y 15 GB juntos

Desde `infra/gcp/`, con `main` al día, las [tres variables](#vm-de-devkit-en-gcp)
definidas y `terraform init` hecho:

```sh
terraform plan -out=/tmp/recrear.tfplan -var="project_id=devkit-dcz"
terraform show -no-color /tmp/recrear.tfplan |
  grep -E '^  # |forces replacement|~ size |~ paused |^Plan:'
```

Debe decir esto (salvo el espaciado), sin más recursos:

```text
# google_cloud_scheduler_job.sondeo will be updated in-place
~ paused = true -> false
# google_compute_instance.devkit must be replaced
~ preemptible = false -> true # forces replacement
~ provisioning_model = "STANDARD" -> "SPOT" # forces replacement
~ size = 50 -> 15
# google_compute_instance_iam_member.arrancar_vm will be replaced due to changes in replace_triggered_by
# google_compute_instance_iam_member.pasada_arrancar_vm will be replaced due to changes in replace_triggered_by
Plan: 3 to add, 1 to change, 3 to destroy.
```

Con la instancia se borran sus dos permisos, el del workflow (`arrancar_vm`) y
el de la pasada (`pasada_arrancar_vm`), y se vuelven a dar. El cambio del sondeo
sale de que está pausado: **`terraform apply` reanuda un sondeo pausado**, porque
el Terraform no declara `paused`.

**Si dice otra cosa, no apliques.** Si coincide, aplica y vuelve a pausarlo:

```sh
terraform apply /tmp/recrear.tfplan
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
```

**Si borra la VM y no puede crear la Spot** por falta de capacidad en la zona,
repítelo en estándar; debe proponer `3 to add, 1 to change, 0 to destroy`:

```sh
terraform apply -var="project_id=devkit-dcz" -var="provisioning_model=STANDARD"
```

Al terminar, vuelve a pausar el sondeo con el mismo comando `gcloud scheduler
jobs pause`. Desde ahí **todo `apply` lleva ese `-var`**: sin él, vuelve a borrar
el disco.

### 4. Restaurar y poner el token

Espera a que termine [el primer arranque](#el-primer-arranque). Si [la cuenta
aún no existe](#si-la-cuenta-aún-no-existe), repite el arranque como dice ahí,
pero **sin escribir todavía el token**, para que el bucle no corra antes de
restaurar. Luego, en Cloud Shell:

```sh
gcloud compute scp --recurse ~/respaldo devkit:. $VM --tunnel-through-iap
```

En la VM (entra de nuevo si la sesión es anterior al fin del arranque):

```sh
~/.devkit/bin/devkit stop devkit
cd ~/respaldo; v=/var/lib/docker/volumes
# /workspace: la copia del volumen (rutas ./) va tal cual; la de docker cp
# (rutas workspace/) pierde ese primer directorio. Sin copia, no borra nada.
if [ -f workspace.tgz ]; then copia=workspace.tgz; recorte=0
elif [ -f workspace-capa.tgz ]; then copia=workspace-capa.tgz; recorte=1
else copia=; echo "Falta la copia de /workspace en ~/respaldo: no sigas."
fi
[ -n "$copia" ] &&
  sudo find $v/workspace-devkit/_data -mindepth 1 -delete &&   # borra el clon recién hecho
  sudo tar --numeric-owner -C $v/workspace-devkit/_data -xzpf "$copia" --strip-components=$recorte
sudo tar --numeric-owner -C $v/claude-devkit/_data -xzpf claude.tgz
sudo tar --numeric-owner -C $v/history-devkit/_data -xzpf history.tgz
cp devkit.env ~/.devkit/devkit/devkit.env
sudo cp apagado.conf /etc/default/devkit-apagado
mkdir -p ~/anterior && tar -C ~/anterior -xzf home.tgz    # copia de ahí lo que falte
# Solo si habías editado daemon.json:
# sudo cp daemon.json /etc/docker/daemon.json && sudo systemctl restart docker
# Los demás proyectos: instalar, crear sus volúmenes y restaurar
for e in *.compose.env; do
  [ -f "$e" ] || continue
  p=${e%.compose.env}
  ver=$(sed -n 's/^DEVKIT_VERSION=//p' "$e")
  puerto=$(sed -n 's/^DEVKIT_OAUTH_PORT=//p' "$e")
  if [ "$ver" = dev ]; then origen='--ref main'; else origen="--version $ver"; fi
  curl -fsSL https://raw.githubusercontent.com/byroncz/dotfiles/main/new-project.sh |
    sh -s -- "$p" $origen --oauth-port "$puerto"
  cp "$p.devkit.env" ~/.devkit/"$p"/devkit.env
  ~/.devkit/bin/devkit up "$p" && ~/.devkit/bin/devkit stop "$p" || continue
  for n in claude history; do
    sudo tar --numeric-owner -C "$v/$n-$p/_data" -xzpf "$n-$p.tgz"
  done
  [ -f "workspace-$p.tgz" ] || continue   # capa-<p>.tgz se devuelve tras el token
  sudo find "$v/workspace-$p/_data" -mindepth 1 -delete &&
    sudo tar --numeric-owner -C "$v/workspace-$p/_data" -xzpf "workspace-$p.tgz"
done
```

Sigue [el paso manual del token](#el-paso-manual-el-token-de-bitwarden),
incluido el `recreate`: este repositorio declara `domains`. Repite para cada otro
proyecto su `up` y, si declara `apt` o `domains`, su `recreate`.

Al final, con esos `up` y `recreate` hechos, devuelve `/workspace` a los proyectos
respaldados como `capa-<p>.tgz`. Va al final porque, sin volumen, un `recreate`
lo borra:

```sh
cd ~/respaldo
for f in capa-*.tgz; do
  [ -f "$f" ] || continue
  p=${f#capa-}; p=${p%.tgz}
  en() { docker exec "devkit-$p" sh -c '. /run/devkit/env 2>/dev/null; "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" "$@"' sh "$@"; }
  until docker exec "devkit-$p" test -f /run/devkit/ready; do sleep 5; done
  en --pausa
  en --agentes-vivos | grep -qx 'sin agentes vivos' ||
    { echo "$p: tiene agentes vivos; repite este bloque cuando terminen"; continue; }
  docker exec "devkit-$p" find /workspace -mindepth 1 -delete &&   # borra el clon recién hecho
    gunzip -c "$f" | docker exec -i "devkit-$p" tar -C / -xpf - &&
    mv "$f" "restaurada-$f" &&   # así, repetir el bloque no lo vuelve a borrar
    en --reanudar && echo "ok $p"
done
```

Puedes repetir el bloque: solo toma los proyectos que aún no se restauraron.

### 5. Comprobar

```sh
# En Cloud Shell
gcloud compute instances describe devkit $VM \
  --format='value(scheduling.provisioningModel)'                    # SPOT
gcloud compute disks describe devkit $VM --format='value(sizeGb)'   # 15
gcloud compute instances get-iam-policy devkit $VM \
  --format='value(bindings.role)'   # projects/devkit-dcz/roles/devkitArrancarVm
# El sondeo queda como en el paso 1. Si decía ENABLED, reanúdalo (ver abajo)
gcloud scheduler jobs describe devkit-sondeo --project=devkit-dcz \
  --location=us-south1 --format='value(state)'
# Prueba la pasada y reactiva el workflow
gcloud run jobs execute devkit-pasada --project=devkit-dcz \
  --region=northamerica-south1 --wait   # sin error: la pasada puede leer la VM
gh workflow enable encender-vm -R byroncz/dotfiles
gh workflow run encender-vm -R byroncz/dotfiles
# En su log: no enciendo: devkit está en RUNNING

# En la VM
systemctl is-active devkit-apagado.timer                  # active
docker exec devkit-devkit git config --global user.name   # tu identidad
docker exec devkit-devkit git -C /workspace status -sb    # tu rama y tus cambios
docker exec devkit-devkit ls /home/dev/.claude/projects/-workspace/memory   # MEMORY.md
```

Si en el paso 1 el sondeo decía `ENABLED`,
[reanúdalo](#pausar-y-reanudar-el-sondeo).

Si falta un archivo, sácalo de la instantánea: `gcloud compute disks create
rescate $VM --type=hyperdisk-balanced --source-snapshot=devkit-antes-de-recrear`,
`gcloud compute instances attach-disk devkit $VM --disk=rescate
--device-name=rescate` y, en la VM, `sudo mount -o ro
/dev/disk/by-id/google-rescate-part1 /mnt`. Después desmóntalo, `detach-disk` y
`disks delete`.

Tras una semana de uso normal, borra las copias, que incluyen credenciales:
`gcloud compute snapshots delete devkit-antes-de-recrear --project=devkit-dcz`
y `rm -rf ~/respaldo ~/anterior` donde existan.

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

La región del sondeo no hace falta pasarla: la variable `region_sondeo` vale
`us-south1`. Para ponerlo en otra, defínela antes del `plan` como dice [El
vigilante que la enciende](#el-vigilante-que-la-enciende).

Después, [pon en marcha el vigilante](#ponerlo-en-marcha-una-sola-vez).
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

El aviso del log pide estos mismos `stop` y `up`. No uses `recreate` en este
paso: antes de recrear lee `.devkit/devkit.toml` del repositorio clonado, y un
repositorio privado aún no está clonado porque el primer arranque corrió sin
secretos.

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

Apagada, la VM no cobra cómputo; el disco sigue cobrando y conserva todo. Si la
apagas a mano con trabajo pendiente, el [vigilante](#el-vigilante-que-la-enciende)
puede volver a encenderla: en minutos si el sondeo está activo, o con el siguiente
merge si está [pausado](#pausar-y-reanudar-el-sondeo). Antes,
[desactívalo](#desactivarlo-y-reactivarlo) por los dos caminos:

```sh
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
gh workflow disable encender-vm -R byroncz/dotfiles
```

Para apagarla o encenderla:

```sh
# Apagar
gcloud compute instances stop devkit --project=devkit-dcz \
  --zone=northamerica-south1-a

# Encender
gcloud compute instances start devkit --project=devkit-dcz \
  --zone=northamerica-south1-a
```

Cuando quieras que vuelva a encenderse tras un merge, reactiva el workflow:

```sh
gh workflow enable encender-vm -R byroncz/dotfiles
```

El sondeo se reanuda aparte, solo si quieres que [revise cada 10
minutos](#pausar-y-reanudar-el-sondeo).

Para encenderla no hace falta nada más. En cada encendido, el script de arranque
(`startup.sh`) repasa esto, en orden. Lo que ya está instalado no se vuelve a
instalar:

1. Instala el temporizador de [apagado automático](#cómo-se-apaga).
2. Pone el tope de 512 MB a la caché de build en `/etc/docker/daemon.json`. En
   una VM ya desplegada que no tenía el archivo, lo crea y reinicia el demonio de
   Docker **una sola vez**, lo que detiene los contenedores hasta el paso 8: si
   disparas ese arranque a mano, hazlo sin agentes en curso. Un `daemon.json` tuyo
   sin `defaultKeepStorage` no se toca; el log muestra el bloque que le falta.
3. Instala Docker si falta y agrega al usuario al grupo `docker`.
4. Si `~/.devkit/bws-token` falta o está vacío, lo avisa en el log y sigue:
   devkit arranca sin secretos.
5. Si el `~/.bashrc` del usuario no nombra `.devkit/bin`, le agrega al final la
   línea que pone `devkit` en el `PATH`. Si no puede, avisa en el log con el
   comando para hacerlo a mano y sigue.
6. [Instala el proyecto devkit](#el-primer-arranque) si falta.
7. Borra las imágenes de Docker sin etiqueta que dejan las reconstrucciones
   (`docker image prune -f`). Las etiquetadas y las que usa un contenedor se
   quedan.
8. Levanta los contenedores. Cómo lo hace depende de si `dev` ya existe:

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
`startup.sh` o `apagado.sh` llega con `terraform apply` y se instala en el
siguiente arranque. Antes, revisa [si ese `apply` borra el
disco](#antes-de-un-apply-sobre-una-vm-que-ya-existe).

Si tras unos minutos los contenedores no aparecen, mira el log desde la VM:

```sh
sudo journalctl -u google-startup-scripts.service
```

Para repetir el arranque sin reiniciar: `sudo google_metadata_script_runner startup`.

## Se apaga sola y se vuelve a encender

El ciclo: la VM vive mientras hay trabajo, se apaga cuando se acaba y se
enciende cuando llega más. La apaga un temporizador dentro de la VM; la enciende
un [vigilante](#el-vigilante-que-la-enciende) fuera de ella. Los dos hacen la
misma pregunta sobre el trabajo pendiente (`watch.sh --pendiente`), así lo que
la enciende no la deja apagarse.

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
  hijas. Una card en `En progreso` sin agente (atascada) sí cuenta: la VM sigue
  encendida y cobrando mientras el bucle [la retoma](#la-card-que-quedó-en-progreso)
  o, si es de las que no retoma, hasta que la saques de ese estado.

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

El temporizador y los cambios de sus valores de fábrica llegan con dos pasos.
**Antes del primero:** revisa [si ese `apply` borra el disco de la
VM](#antes-de-un-apply-sobre-una-vm-que-ya-existe).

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

El vigilante no interpreta eventos: pregunta si hay trabajo. Por eso una sola
pregunta cubre todos los casos. Lo que cambia es cuándo se hace: cada `push` a
`main` la hace (tras un merge la VM enciende en alrededor de 1 minuto) y el
[sondeo](#pausar-y-reanudar-el-sondeo), solo si está activo, cada 10 minutos. Con
el sondeo pausado, lo que no trae un `push` espera al siguiente merge o a que la
[enciendas a mano](#ciclo-de-ahorro-apagar-y-encender).

| Qué pasa con la VM apagada | Sondeo activo | Sondeo pausado | Qué ve el vigilante |
|---|---|---|---|
| Se mergea un PR y queda trabajo | La enciende | La enciende | El PR mergeado sin cerrar (últimas 48 h) o una card en cola. |
| Apruebas un PR que esperaba | La enciende | La enciende, al mergearse | Auto-merge lo mergea y queda por cerrar. |
| Comentas un PR que esperaba | La enciende | No | El PR por corregir. |
| Mueves una Tarea a `Lista` | La enciende | No | Una card en cola. |
| Desbloqueas una card | La enciende | No | La card en cola (`Lista`) o en vuelo (`En progreso`). |
| Hay que arrastrar una hija de `Backlog` a `Lista` | La enciende | No | La hija en cola. |
| Google expulsa una Spot VM a mitad de trabajo | La enciende | No | La card en vuelo. |

- El comentario que cuenta es el del **PR en GitHub**. Un comentario en la card
  de Notion no cuenta como trabajo.
- Con la VM encendida, el bucle [retoma solo la card que quedó `En
  progreso`](#la-card-que-quedó-en-progreso), también la que cortó una expulsión
  de Spot.

### Cuando Google expulsa la VM Spot

Google puede expulsar una VM Spot en cualquier momento para recuperar esa
capacidad. Con lo que declara `main.tf`:

- La VM queda en `TERMINATED` y GCP no la vuelve a encender.
- El disco se conserva, con `/workspace` incluido, porque la acción de expulsión
  es `STOP`. Lo que estaba corriendo, como un agente, se corta.
- El aviso previo es de 120 segundos. Nada en la VM reacciona todavía a él: no
  cuentes con ese plazo para guardar trabajo.

Con el [sondeo](#pausar-y-reanudar-el-sondeo) activo, la enciende su siguiente
pasada (como mucho 10 minutos después), si hay trabajo. Con él pausado, sigue
apagada hasta el siguiente merge. Si la zona no tiene capacidad Spot, el arranque
falla, la ejecución queda fallida y lo reintenta la siguiente pasada o el
siguiente merge. Para no esperar, o con el vigilante desactivado o fallando,
[enciéndela a mano](#ciclo-de-ahorro-apagar-y-encender).

#### La card que quedó `En progreso`

Con la VM encendida, el bucle la retoma solo: no hace falta entrar por SSH. Vale
para toda Tarea `En progreso` sin PR y sin nadie trabajándola, la haya cortado
Google u otra cosa.

1. Espera 10 minutos (`DEVKIT_WATCH_RETOMAR_ESPERA`, 600 segundos por defecto) y
   relanza `task-start` sobre su rama. Los cambios sin commit de esa rama, que
   siguen en `/workspace`, quedan en un commit `wip(<Clave>)`.
2. Si vuelve a quedar sin nadie, repite, hasta 2 retomas
   (`DEVKIT_WATCH_RETOMAR_INTENTOS`, 2 por defecto). La cuenta sobrevive a un
   reinicio de la VM.
3. Si las agota sin abrir el PR, tras otra espera la deja `Bloqueada`, con el
   motivo en la card. Cuando la devuelvas a `En progreso`, la cuenta empieza de
   cero.

No retoma las cards con `Agente` `humano` ni las que ya tienen PR. Tampoco
mientras el workspace tenga cambios sin commit ajenos a la rama de la card, corra
otro agente, la sesión de Claude esté caducada o el bucle esté en `--pausa` o
`--alto`.

**Cuánto sigue encendida la VM.** Mientras la card espera o se retoma cuenta como
trabajo, así que la VM sigue encendida y cobrando. Si nunca llega a entregar, son
tres esperas de 10 minutos más lo que duren las dos retomas. Una vez
`Bloqueada` deja de contar: sin otro trabajo, el [apagado
automático](#cómo-se-apaga) puede apagarla.

**Trabajarla a mano.** Para que el bucle no la retome, haz una de estas dos cosas
antes de que venza la espera. Para ambas, [entra por SSH](#entrar-por-iap) y abre
`~/.devkit/bin/devkit shell devkit`.

- Abre una sesión interactiva sobre el workspace: `cd /workspace && claude`.
  Mientras siga abierta no hay retoma; al cerrarla, la espera empieza de cero.
- Corre `dk --pausa`. El bucle no retoma la card ni toma cards nuevas, pero sigue
  revisando y corrigiendo los PRs abiertos, hasta que corras `dk --reanudar`. La
  pausa se borra si el contenedor o la VM se reinician.

En los dos casos la card sigue `En progreso`, así que la VM no se apaga sola.

#### Volver a estándar

La variable `provisioning_model` de `variables.tf` vale `SPOT` por defecto; el
modelo estándar es `STANDARD`. **Cambiarla recrea la VM y borra su disco**, así
que sigue [Recrear la VM](#recrear-la-vm) completa. El plan real que cita esa
sección es el del sentido contrario (`STANDARD` a `SPOT`), donde esta variable
fuerza el reemplazo. La vuelta no se ha medido: se espera lo mismo al revés.
Cambia esto:

- Paso 1: salta `capacity-history`, que solo mide expulsiones de Spot. Anota
  igual el estado del sondeo; pausado tampoco te detienes.
- Paso 2: si aún existe la instantánea `devkit-antes-de-recrear` de una vez
  anterior, la nueva no se crea. Usa otro nombre en todos los comandos que la
  citan, o borra la vieja si ya no la necesitas.
- Paso 3: agrega `-var="provisioning_model=STANDARD"` al `plan`. Espera
  `3 to add, 1 to change, 3 to destroy`, con los mismos recursos (la instancia,
  `arrancar_vm`, `pasada_arrancar_vm` y el sondeo pausado),
  `preemptible = true -> false`, `provisioning_model = "SPOT" -> "STANDARD"` y
  sin cambio de `size`. Si dice otra cosa, no apliques. Tras el `apply`, vuelve a
  pausar el sondeo.
- Paso 5: `provisioningModel` debe decir `STANDARD`.

Desde ahí, todo `apply` lleva ese `-var`: sin él, vuelve a Spot y borra el disco
otra vez. Para no depender de recordarlo, cambia el `default` en `variables.tf`
con un PR.

## El vigilante que la enciende

El vigilante es el script `infra/gcp/vigilante.sh`. Corre fuera de la VM, así
que funciona con ella apagada. Lo lanzan dos disparadores, independientes entre
sí:

| Disparador | Dónde corre | Cuándo | Qué cubre |
|---|---|---|---|
| Sondeo: Cloud Scheduler (`devkit-sondeo`) lanza el job `devkit-pasada` | Cloud Run, dentro de GCP | **En `devkit-dcz`, nunca: [está pausado](#pausar-y-reanudar-el-sondeo).** Activo, cada 10 minutos (`cron_sondeo`) | Activo, todo el trabajo, incluido el que no deja un `push`: una card movida o desbloqueada, un comentario en un PR, una expulsión Spot. |
| Workflow `encender-vm` (`.github/workflows/encender-vm.yml`) | Runner de GitHub | Con cada `push` a `main` y a mano (`gh workflow run encender-vm -R byroncz/dotfiles`) | El merge. |

El sondeo, el job y sus cuentas los crea `terraform apply` (`pasada.tf`). Los
valores de sus dos secretos (`devkit-notion-token` y `devkit-github-token`) no
pasan por Terraform: sin ellos, cada ejecución del job falla. El job clona
`main` y corre el `vigilante.sh` de ese clon, así que un cambio mergeado vale
desde la pasada siguiente.

El sondeo es la excepción en la región del proyecto. Cloud Scheduler no existe en
`northamerica-south1` (Querétaro), así que `devkit-sondeo` vive en `us-south1`
(Dallas) y el job `devkit-pasada` sigue en `northamerica-south1`: el sondeo lo
llama por HTTPS con la URL completa y no necesitan compartir región. Por eso los
comandos `gcloud scheduler` llevan `--location=us-south1`. Para ver las regiones
donde existe Cloud Scheduler:

```sh
gcloud scheduler locations list --project=devkit-dcz
```

Esa región la fija la variable `region_sondeo`, que vale `us-south1` por defecto
y no sigue a `region` (el porqué está junto a ella, en `variables.tf`). En
`devkit-dcz` no la pases. Úsala solo en un despliegue que quiera el sondeo en
otra región:

- Define `TF_VAR_region_sondeo=<región de la lista>` con `export`, junto a las
  [tres variables](#vm-de-devkit-en-gcp) y en cada sesión: un `plan` sin ella
  vuelve a `us-south1`.
- Cambiar la región de un sondeo que ya existe lo reemplaza. Si el tuyo vive en
  otra, define esa antes del `plan`.
- En los comandos `gcloud scheduler`, cambia `--location=us-south1` por la tuya.

El workflow declara además un cron (`3-59/5 * * * *`), pero **no se cuenta con
él**: GitHub disparó 7 veces en 50 horas, el 1,2 % de lo pedido (medido en
DEVKIT-579). GitHub también [desactiva el
workflow](#desactivarlo-y-reactivarlo) tras 60 días sin actividad en un repo
público; el sondeo no depende de eso.

### Pausar y reanudar el sondeo

En `devkit-dcz` el sondeo **está pausado a propósito** (DEVKIT-548): lo único que
enciende la VM por sí solo es un `push` a `main`. El job, sus cuentas y el
workflow se conservan. La pausa se hace con `gcloud`, fuera de Terraform, y
puede cambiar sin que este archivo se entere. Para saber cómo está ahora:

```sh
gcloud scheduler jobs describe devkit-sondeo --project=devkit-dcz \
  --location=us-south1 --format='value(state)'
```

`PAUSED`: no lanza pasadas. `ENABLED`: lanza una cada 10 minutos (`cron_sondeo`).

Para **reanudarlo** basta este comando; no hace falta `apply` ni tocar el
workflow:

```sh
gcloud scheduler jobs resume devkit-sondeo --project=devkit-dcz \
  --location=us-south1
```

Para volver a **pausarlo**:

```sh
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
```

`resume` solo actúa sobre un job pausado y `pause` solo sobre uno activo:
repetirlos responde con un error y no cambia nada.

**Un `terraform apply` reanuda el sondeo.** `pasada.tf` no declara `paused`, y el
proveedor de Google fijado en `.terraform.lock.hcl` (8.12.0) trata eso como
«activo»: el `plan` muestra `~ paused = true -> false` en
`google_cloud_scheduler_job.sondeo` y `apply` lo ejecuta. Si debe seguir
pausado, vuelve a pausarlo después de cada `apply`.

### Qué pregunta

Cada ejecución, de cualquiera de los dos disparadores, es una pasada, sin
memoria entre ellas:

1. Lee el estado de la VM. Solo con `TERMINATED` sigue. En cualquier otro
   (`RUNNING`, `STAGING`, `STOPPING`, `SUSPENDED`…) no hace nada; si estaba
   apagándose, la pasada siguiente la encuentra `TERMINATED`.
2. Pregunta `watch.sh --pendiente`: ¿qué haría el bucle en su siguiente pasada?
   Hay trabajo si Notion tiene una card en `En progreso` o `Revisión automática`
   (las Épicas no cuentan), una Tarea en la cola o una Épica en `Lista` por
   planificar; o si no, si hay un PR por cerrar, corregir, revisar, mezclar con
   `main`, documentar o bloquear. Los PRs en borrador no cuentan.

   La **cola** son las Tareas de `Lista` **y también de `Backlog`** que el bucle
   puede tomar. Quedan fuera las de `Agente` `humano`, las que esperan una
   dependencia (`Depende de`) que no está `Hecha` y, solo en `Backlog`, las que no
   tienen Criterios de aceptación definidos. Una hija depende además de su Épica:
   en `Lista` cuenta con la Épica en `Lista` o `En progreso`; en `Backlog`, también
   con la Épica en `Backlog`. `Por refinar` nunca cuenta.
3. Con trabajo, corre `gcloud compute instances start`. No crea VMs. Con la VM ya
   encendida, la pasada siguiente sale en el paso 1.

Si no puede saberlo (Notion, GitHub o GCP no responden, o falta un token), **no**
enciende y la ejecución falla. El motivo está en el log de esa ejecución, en la
línea `devkit-vigilante:`:

| Disparador | Dónde está el log |
|---|---|
| Workflow `encender-vm` | La pestaña *Actions* del repositorio. |
| Sondeo | Las ejecuciones del job `devkit-pasada` en Cloud Run. |

Para el sondeo, desde Cloud Shell:

```sh
gcloud run jobs executions list --job=devkit-pasada \
  --project=devkit-dcz --region=northamerica-south1
gcloud logging read 'resource.type="cloud_run_job"
  AND resource.labels.job_name="devkit-pasada"
  AND textPayload:"devkit-vigilante:"' \
  --project=devkit-dcz --freshness=1h --format='value(timestamp,textPayload)'
```

Cloud Scheduler solo registra si GCP aceptó el lanzamiento: una pasada que falla
se ve en el job, no en el sondeo. Ni el job ni el sondeo reintentan: con el
sondeo activo, la pasada siguiente llega sola.

Límites:

- Mira solo el proyecto de este repositorio (`.devkit/devkit.toml`).
- No mira el modo (`--pausa`, `--alto`), la sesión de Claude ni la cuota. Con
  trabajo que el bucle no puede atender, la VM enciende y no se apaga:
  [desactiva el vigilante](#desactivarlo-y-reactivarlo) (sondeo y workflow).
- Con los dos disparadores desactivados o fallando, nadie enciende la VM: hazlo
  [a mano](#ciclo-de-ahorro-apagar-y-encender). Un PR mergeado hace más de 48
  horas ya no lo cierra el bucle; corre `/project-status`.

### Cuánto cuesta al mes

Lo que más cuesta es la VM mientras está encendida. El sondeo activo cuesta, como
referencia, **0,35 USD al mes** (pausado no lanza ejecuciones, así que no suma
esto):

| Concepto | Cuenta del sondeo |
|---|---|
| Ejecuciones | 6 por hora × 24 horas × 30 días = **4.320 al mes**. |
| Facturación de cada ejecución del job | Mínimo 1 minuto, aunque la pasada dure menos. Con 1 vCPU son 4.320 × 60 = 259.200 vCPU-s al mes. |
| Nivel gratuito de los jobs de Cloud Run | 240.000 vCPU-s al mes por cuenta de facturación: se paga el excedente, **0,35 USD**. |
| Cloud Scheduler | 3 jobs gratis por cuenta de facturación y no cobra por ejecución. El sondeo usa 1: 0. |

Son precios de referencia: confírmalos en las páginas de precios de [Cloud
Run](https://cloud.google.com/run/pricing) y de [Cloud
Scheduler](https://cloud.google.com/scheduler/pricing). La cuenta supone pasadas
de menos de un minuto, y el nivel gratuito se reparte con los demás proyectos de
la misma cuenta de facturación. No incluye el almacenamiento de las imágenes en
Artifact Registry ni las lecturas de Secret Manager (2 por ejecución): no se han
medido.

El workflow `encender-vm` no cuesta nada mientras el repo sea público: GitHub no
cobra los runners estándar (`ubuntu-latest`). Leer las cards en Notion tampoco.
En un repo privado GitHub cobra por minuto, redondeado hacia arriba. Con el plan
Free (2.000 minutos incluidos, compartidos con los demás workflows) y 0,006 USD
por minuto en Linux de 2 núcleos, si el cron se cumpliera serían 8.640
ejecuciones al mes: (8.640 − 2.000) × 0,006 = **unos 40 USD**. Son precios de
referencia: confírmalos en la [página de precios de
GitHub](https://docs.github.com/en/billing/concepts/product-billing/github-actions).

### Desactivarlo y reactivarlo

Cada disparador se apaga por separado. Para que ninguno encienda la VM, apaga
los dos. En Cloud Shell:

```sh
# Desactivar
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
gh workflow disable encender-vm -R byroncz/dotfiles
```

```sh
# Reactivar
gh workflow enable encender-vm -R byroncz/dotfiles
```

El sondeo se deja como estaba antes de desactivar: si estaba activo,
[reanúdalo](#pausar-y-reanudar-el-sondeo). Ahí mismo está el efecto de un
`terraform apply`, que lo reanuda.

| Si solo apagas | Sigue vivo |
|---|---|
| El workflow | El sondeo, si está activo: con trabajo, enciende la VM en la siguiente pasada, como mucho 10 minutos después. |
| El sondeo | El workflow: la enciende con un `push` a `main`, a mano y con su cron, cuando GitHub lo cumple. |

Pausado, el sondeo no lanza pasadas; el job y los secretos siguen intactos, así
que un `gcloud run jobs execute devkit-pasada` a mano todavía puede encender la
VM.

Para que las ejecuciones del workflow salgan omitidas en vez de desactivarlo,
borra la variable (`gh variable delete GCP_WIF_PROVIDER -R byroncz/dotfiles`) y
repónla con el `gh variable set` de [Ponerlo en
marcha](#ponerlo-en-marcha-una-sola-vez). Para quitarle el acceso a GCP, mira
[Revocar el acceso](#revocar-el-acceso).

GitHub desactiva por su cuenta el cron de un repo público tras 60 días sin
actividad. Se reactiva como el workflow, con el comando de arriba; el sondeo no
se ve afectado.

### Qué permisos pide

El vigilante no usa llaves de GCP. Intervienen tres identidades:

| Identidad | Quién la usa | Puede | No puede |
|---|---|---|---|
| Cuenta de servicio `devkit-pasada` (`pasada.tf`) | El job `devkit-pasada` | `compute.instances.get` y `compute.instances.start`, solo sobre la instancia `devkit`; `compute.zoneOperations.get` en el proyecto; leer los secretos `devkit-notion-token` y `devkit-github-token`. | Crear, borrar, apagar ni modificar VMs; leer otros secretos; lanzar el job; tocar el bucket de respaldo. |
| Cuenta de servicio `devkit-sondeo` (`pasada.tf`) | Cloud Scheduler | Lanzar el job `devkit-pasada` (`roles/run.invoker` sobre ese job, no sobre el proyecto). | Nada sobre la instancia, los secretos ni el bucket. |
| Identidad federada de GitHub, pool `devkit-github` (`encender.tf`) | El workflow `encender-vm` | Los mismos permisos sobre la VM que `devkit-pasada`: `get` y `start` sobre la instancia y leer las operaciones de zona. | Crear, borrar, apagar ni modificar VMs; leer secretos; lanzar el job; tocar el bucket de respaldo. |

El permiso `compute.zoneOperations.get` es de solo lectura, sirve para saber si
el arranque falló y no se puede dar sobre la instancia. Las otras dos cuentas
del Terraform no son del vigilante: la [de la
VM](#respaldo-de-las-credenciales-de-claude) y `devkit-construccion`, que
construye la imagen durante el `apply`.

El job toma su identidad del servidor de metadatos de GCP y Cloud Scheduler pide
un token OAuth para lanzarlo. En el caso de GitHub, con Workload Identity
Federation, GitHub firma un token por ejecución y GCP lo cambia por uno de acceso
de corta vida.

Fuera de GCP, la pasada usa los tokens guardados en sus dos secretos: pueden lo
que permitan al crearlos. El workflow pide en GitHub `id-token: write`,
`contents: read` y `pull-requests: read`, y en Notion usa el secreto
`NOTION_TOKEN_LECTURA`, de una integración que solo lee.

GCP solo entrega el token federado si la ejecución viene del repositorio
`byroncz/dotfiles` (nombre e id numérico) **y** del archivo `encender-vm.yml` en
su versión de `main`. Renombrar el archivo o la rama principal exige cambiar la
condición en `encender.tf`.

### Ponerlo en marcha (una sola vez)

Se ponen en marcha los dos disparadores, en este orden: el sondeo de GCP (pasos 2
a 5) y el workflow de GitHub (pasos 6 a 8). El paso 1 vale para ambos.

1. Comprueba, dentro de la VM, que su `--ocioso` ya mira los PRs. Debe imprimir
   `ok`. Con una versión anterior, el vigilante la encendería y ella se apagaría,
   en círculo.

   ```sh
   docker exec devkit-devkit sh -c '. /run/devkit/env 2>/dev/null; grep -q "watch.sh --pendiente" "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/devkit-run.sh" && echo ok'
   ```

2. En Cloud Shell, desde `infra/gcp/`, con `main` al día y las [tres
   variables](#vm-de-devkit-en-gcp) definidas. El sondeo se crea en `us-south1`;
   para otra región, define también [`TF_VAR_region_sondeo`, la variable
   `region_sondeo`](#el-vigilante-que-la-enciende). **Antes:** sobre una VM que ya
   existe, revisa [si este `apply` borra su
   disco](#antes-de-un-apply-sobre-una-vm-que-ya-existe).

   ```sh
   PROJECT=devkit-dcz
   gcloud services enable iam.googleapis.com sts.googleapis.com \
     cloudresourcemanager.googleapis.com --project="$PROJECT"
   terraform init -backend-config="bucket=$PROJECT-tfstate"
   terraform plan -var="project_id=$PROJECT"
   terraform apply -var="project_id=$PROJECT"
   ```

   El `apply` activa las APIs que faltan, construye la imagen del vigilante con
   `gcloud builds submit` (el primero tarda varios minutos) y crea el job
   `devkit-pasada`, el sondeo `devkit-sondeo` y los dos secretos, **todavía sin
   valor**. Si ya aplicaste al [desplegar desde cero](#desplegar-desde-cero), salta
   este paso.

   El `apply` deja el sondeo **activo**, también si lo tenías pausado: desde aquí
   lanza una pasada cada 10 minutos, y hasta el paso 4 todas fallan sin encender
   nada. Si lo quieres [pausado](#pausar-y-reanudar-el-sondeo), como en
   `devkit-dcz`, páusalo al terminar. El log de esas pasadas que fallan dice:

   ```text
   devkit-vigilante: no enciendo: no pude leer el secreto devkit-notion-token: …
   ```

3. Crea los dos tokens. Solo necesitan leer:

   | Token | Cómo se crea | Permisos mínimos |
   |---|---|---|
   | Notion | Una integración en Notion. Compártele las bases Tareas y Proyectos. | Solo **leer contenido**. |
   | GitHub | Con la sesión de la cuenta máquina (`byroncz-bot`, variable `watch_bot`): *Settings → Developer settings → Fine-grained tokens*. En *Repository access*, la opción de repositorios públicos. | **Ningún permiso adicional**: el token ya lee los repos públicos (código y PRs). |

   El de GitHub no se puede limitar a `byroncz/dotfiles`: un token *fine-grained*
   [no recibe permisos sobre un repo donde la cuenta es
   colaboradora](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens#fine-grained-personal-access-tokens-limitations).
   Si el repo fuera privado haría falta un token clásico con `repo`, que también
   escribe. No uses el `github_token` de los agentes: puede escribir. Anota cuándo
   vence.

4. En Cloud Shell, da valor a cada secreto. El comando pide el token sin mostrarlo
   y lo pasa por la entrada estándar: no queda en el historial de la shell ni en
   el repositorio. Pega cada bloque por separado.

   ```sh
   read -rsp 'Token de Notion: ' token && printf '%s' "$token" |
     gcloud secrets versions add devkit-notion-token \
       --project=devkit-dcz --data-file=-; unset token
   ```

   ```sh
   read -rsp 'Token de GitHub: ' token && printf '%s' "$token" |
     gcloud secrets versions add devkit-github-token \
       --project=devkit-dcz --data-file=-; unset token
   ```

   Para cambiar un token, repite su comando: la pasada siguiente lee la versión
   más reciente, sin otro `apply`.

5. Lanza una pasada a mano y lee su log:

   ```sh
   gcloud run jobs execute devkit-pasada --project=devkit-dcz \
     --region=northamerica-south1 --wait
   gcloud logging read 'resource.type="cloud_run_job"
     AND resource.labels.job_name="devkit-pasada"
     AND textPayload:"devkit-vigilante:"' \
     --project=devkit-dcz --freshness=15m --format='value(timestamp,textPayload)'
   ```

   Terminó bien si el primer comando no da error y la primera línea del log (la más
   reciente) es una de estas. El log puede tardar unos segundos: si no aparece,
   repite el segundo comando.

   | Línea, tras `devkit-vigilante:` | Qué prueba |
   |---|---|
   | `no enciendo: devkit está en RUNNING` | El job corre y los dos secretos tienen valor. **No prueba los tokens**: con la VM encendida no consulta Notion, y clonar un repo público no exige token. |
   | `no enciendo: no hay trabajo pendiente` | Además, los dos tokens sirven: consultó Notion y los PRs. |
   | `enciendo devkit, hay trabajo: …` y `devkit encendida` | Encontró trabajo y arrancó la VM. |

   Para probar los dos tokens, repite la pasada cuando la VM [se haya apagado
   sola](#cómo-se-apaga): sin trabajo pendiente, debe decir `no hay trabajo
   pendiente`.

6. Guarda el token de Notion del paso 3 también como **secreto** del repositorio,
   para el workflow (`gh` lo pide por teclado):

   ```sh
   gh secret set NOTION_TOKEN_LECTURA -R byroncz/dotfiles
   ```

7. Desde `infra/gcp/`, guarda el proveedor como **variable** (no es un secreto). Va
   al final: sin ella las ejecuciones salen omitidas (`skipped`), y con ella pero
   sin el secreto fallan.

   ```sh
   gh variable set GCP_WIF_PROVIDER -R byroncz/dotfiles \
     --body "$(terraform output -raw wif_provider)"
   ```

8. Prueba: `gh workflow run encender-vm -R byroncz/dotfiles`. Debe terminar en
   verde y su log decir el estado de la VM.

### Comprobar que no hay llaves

```sh
# En GitHub: un solo secreto, NOTION_TOKEN_LECTURA (solo lee Notion, no es de GCP).
gh secret list -R byroncz/dotfiles
# En el repo: ninguna llave commiteada (sin resultados).
git grep -nE 'BEGIN [A-Z ]*PRIVATE KEY|private_key"[[:space:]]*:'
# En GCP: ninguna llave creada por un usuario en ninguna cuenta (sin resultados).
for sa in $(gcloud iam service-accounts list --project=devkit-dcz --format="value(email)"); do
  gcloud iam service-accounts keys list --iam-account="$sa" \
    --project=devkit-dcz --managed-by=user
done
```

Y que el proyecto no tiene ninguna URL pública. El sondeo lanza el job con un
token, por la API de Google: no hace falta exponer nada.

```sh
# Ningún servicio de Cloud Run, que es lo que tendría una URL (`Listed 0 items.`).
gcloud run services list --project=devkit-dcz
# Ningún recurso del proyecto da acceso a `allUsers` ni a `allAuthenticatedUsers`
# (sin resultados). La primera línea habilita la API que hace la búsqueda.
gcloud services enable cloudasset.googleapis.com --project=devkit-dcz
gcloud asset search-all-iam-policies --scope=projects/devkit-dcz \
  --query='policy:(allUsers OR allAuthenticatedUsers)'
```

La búsqueda usa un índice que puede tardar unos minutos en reflejar un cambio
recién hecho.

Para ver qué tiene dado la identidad federada:

```sh
gcloud compute instances get-iam-policy devkit --project=devkit-dcz \
  --zone=northamerica-south1-a
gcloud projects get-iam-policy devkit-dcz --flatten="bindings[].members" \
  --filter="bindings.members:principalSet" \
  --format="table(bindings.role,bindings.members)"
```

### Revocar el acceso

Cada camino se corta aparte. Para cortar los dos ya:

```sh
# GCP: sin pasadas nuevas y con la cuenta que las ejecuta desactivada.
gcloud scheduler jobs pause devkit-sondeo --project=devkit-dcz \
  --location=us-south1
gcloud iam service-accounts disable \
  devkit-pasada@devkit-dcz.iam.gserviceaccount.com --project=devkit-dcz
# GitHub: el pool no entrega tokens nuevos y los ya entregados dejan de servir.
gcloud iam workload-identity-pools update devkit-github \
  --project=devkit-dcz --location=global --disabled
```

Las ejecuciones del workflow quedan en rojo hasta que además lo
[desactives](#desactivarlo-y-reactivarlo). **Un `terraform apply` deshace los
tres cortes** (reanuda el sondeo y reactiva la cuenta y el pool): no apliques
mientras deban seguir.

Para reactivarlos:

```sh
gcloud iam service-accounts enable \
  devkit-pasada@devkit-dcz.iam.gserviceaccount.com --project=devkit-dcz
gcloud iam workload-identity-pools update devkit-github \
  --project=devkit-dcz --location=global --no-disabled
```

Si el sondeo estaba activo antes del corte,
[reanúdalo](#pausar-y-reanudar-el-sondeo).

**Antes de quitarlo del todo:** revisa [si el `terraform apply` de ese paso borra
el disco de la VM](#antes-de-un-apply-sobre-una-vm-que-ya-existe).

Para quitar del todo el camino de GCP, borra en un PR `pasada.tf`, `vigilante/`,
el workflow `imagen-vigilante.yml` y las pruebas que los usan. Tras el merge,
`terraform apply` borra el sondeo, el job, la imagen, los secretos y sus cuentas.
Revoca además en GitHub el token de la pasada.

Para quitar el vigilante entero, borra en ese mismo PR `encender.tf`, el workflow
`encender-vm.yml` y `vigilante.sh` (con sus pruebas). `encender.tf` no se puede
borrar solo: `pasada.tf` usa sus roles. Tras el `apply`, borra la variable y el
secreto (`gh variable delete GCP_WIF_PROVIDER` y `gh secret delete
NOTION_TOKEN_LECTURA`, con `-R byroncz/dotfiles`) y elimina la integración en
Notion.

GCP retiene 30 días el nombre de un pool o de un rol borrado: si los vuelves a
crear antes en el mismo proyecto, recupéralos (`undelete`) e impórtalos.

## Comprobar que funciona

Seis mediciones sobre la VM real, después de [ponerlo en
marcha](#ponerlo-en-marcha-una-sola-vez). La primera conviene tomarla antes,
entre los pasos 2 y 4 de esa lista. Las mediciones 1, 2, 4 y 5 necesitan el
sondeo activo: si está [pausado](#pausar-y-reanudar-el-sondeo), reanúdalo antes y
vuelve a pausarlo al terminar. En Cloud Shell, define primero estos atajos:

```sh
estado() {
  gcloud compute instances describe devkit --project=devkit-dcz \
    --zone=northamerica-south1-a --format='value(status)'
}
# Los últimos arranques de la VM, con quién los pidió.
arranques() {
  gcloud compute operations list --project=devkit-dcz \
    --filter='operationType=start AND targetLink~/instances/devkit$' \
    --sort-by=~insertTime --limit=5 --format="table(insertTime,user,status)"
}
# Las últimas ejecuciones del job (6, o las que pidas), las del sondeo y las
# lanzadas a mano: hora de creación (UTC), resultado, duración y, debajo, lo que
# dijo el vigilante.
pasadas() {
  local id creada inicio fin bien resultado duracion
  gcloud run jobs executions list --job=devkit-pasada --project=devkit-dcz \
    --region=northamerica-south1 --sort-by=~metadata.creationTimestamp \
    --limit="${1:-6}" \
    --format='csv[no-heading](metadata.name,metadata.creationTimestamp,status.startTime,status.completionTime,status.succeededCount)' |
  while IFS=, read -r id creada inicio fin bien; do
    resultado=FALLIDA duracion='-'
    [ "$bien" = 1 ] && resultado=bien
    [ -n "$fin" ] || resultado='en curso'
    [ -n "$inicio" ] && [ -n "$fin" ] &&
      duracion="$(( $(date -d "$fin" +%s) - $(date -d "$inicio" +%s) )) s"
    echo "$creada  $resultado  $duracion  $id"
    gcloud logging read "resource.type=\"cloud_run_job\"
      AND labels.\"run.googleapis.com/execution_name\"=\"$id\"
      AND textPayload:\"devkit-vigilante:\"" \
      --project=devkit-dcz --freshness=7d --format='value(textPayload)' \
      </dev/null | tac | sed 's/^/    /'
  done
}
# Cronometra hasta que la VM esté en RUNNING y dice quién la arrancó.
esperar() {
  local inicio=$(date +%s)
  until [ "$(estado)" = RUNNING ]; do sleep 10; done
  echo "$(( $(date +%s) - inicio )) s"; arranques
}
```

El resultado y la duración salen de las ejecuciones del job, no de Cloud
Scheduler, que solo sabe si GCP aceptó el lanzamiento. El log puede tardar unos
segundos: si una ejecución sale sin líneas debajo, repite `pasadas`.

**1. Una pasada que falla se ve, y la siguiente llega sola.** Recién hecho el
`apply` y antes de dar valor a los secretos, toda pasada falla. Espera a que el
sondeo lance dos (hasta 20 minutos) y corre:

```sh
pasadas 2
```

Esperado: dos ejecuciones `FALLIDA`, creadas con 10 minutos de diferencia y sin
que lanzaras ninguna, cada una con `no enciendo: no pude leer el secreto
devkit-notion-token: …`.

Para repetirlo con los secretos ya cargados, desactiva la versión vigente de uno.
Se deshace con `enable` y no toca la VM, pero mientras dure ninguna pasada del
sondeo la enciende:

```sh
version=$(gcloud secrets versions describe latest --secret=devkit-notion-token \
  --project=devkit-dcz --format='value(name.basename())')
gcloud secrets versions disable "$version" --secret=devkit-notion-token \
  --project=devkit-dcz
```

Espera las dos ejecuciones, mira `pasadas 2` (mismo esperado) y **reactiva la
versión**, en la misma sesión de Cloud Shell:

```sh
gcloud secrets versions enable "$version" --secret=devkit-notion-token \
  --project=devkit-dcz
```

La pasada siguiente debe salir `bien`.

**2. Una card enciende la VM.** Con la VM apagada (`estado` dice `TERMINATED`),
mueve a `Lista` una Tarea que entre en la [cola](#qué-pregunta) y corre
enseguida:

```sh
esperar
```

Esperado: un arranque nuevo pedido por
`devkit-pasada@devkit-dcz.iam.gserviceaccount.com`, no por ti. El tiempo límite
es la suma de:

- hasta 600 s de espera al sondeo, si mueves la card justo después de una pasada;
- lo que tarda el job en iniciar desde que se crea la ejecución (`pasadas` no lo
  muestra);
- la duración que muestra `pasadas` para la pasada que enciende, que ya incluye el
  arranque de la VM porque el vigilante espera a que termine.

Para medir ese peor caso, espera a que `pasadas 1` muestre una ejecución nueva
terminada en `bien` y mueve la card enseguida. Con la ejecución `en curso` no
sirve: todavía puede consultar Notion, ver la card y encender la VM. La Épica
(DEVKIT-579) pide 10 minutos o menos y el peor caso los supera por lo que tarden
el job en iniciar y la pasada que enciende. Si tu medición pasa de 600 s,
anótalo y decide: acortar el periodo (`cron_sondeo`) cuesta, y cada 5 minutos son
unos 5 USD al mes.

Si `user` contiene `devkit-github`, la encendió el workflow (su cron o un merge)
y la medición no vale: repítela.

**3. Un merge a `main` la enciende sin esperar al sondeo.** Deja listo para
mergear un PR cuyo título empiece por una Clave `DEVKIT-<n>`: el vigilante no
cuenta los demás. La VM tiene que estar apagada. Solo si el sondeo está activo,
espera a que `pasadas 1` muestre una ejecución nueva terminada en `bien` (una
`en curso` todavía puede ver el PR mergeado), para tener casi 10 minutos sin
sondeo; [pausado](#pausar-y-reanudar-el-sondeo), no esperes: esa ejecución no va
a llegar. Mergea el PR (el PR mergeado sin cerrar es el trabajo pendiente) y
corre enseguida:

```sh
esperar
```

Esperado: cerca de 60 s y un arranque nuevo cuyo `user` contiene `devkit-github`,
la identidad federada de GitHub. Si lo pidió `devkit-pasada`, el sondeo llegó
antes: repite.

**4. Sin trabajo no la enciende.** Con la VM apagada y sin nada de lo que el
vigilante cuenta como [trabajo](#qué-pregunta) (ojo con `Backlog`: ninguna Tarea
de allí puede estar en la cola), anota la hora y lanza el job a mano:

```sh
date -u +%Y-%m-%dT%H:%M:%SZ
gcloud run jobs execute devkit-pasada --project=devkit-dcz \
  --region=northamerica-south1 --wait
```

Espera una hora y corre:

```sh
estado; arranques; pasadas 7
```

Esperado: `TERMINATED`, ningún arranque desde esa hora y 7 ejecuciones
posteriores a ella (6 del sondeo y la tuya), todas `bien` con `no enciendo: no hay
trabajo pendiente`. Si alguna es anterior a la hora anotada, el sondeo no está
lanzando 6 por hora y la medición no vale.

**5. Una Épica en `Lista` sin hijas.** Con la VM apagada y sin otro trabajo:

- Con Criterios de aceptación, `Agente` distinto de `humano` y sin dependencias
  pendientes, muévela a `Lista` y corre `esperar`. Esperado: un solo arranque
  nuevo, pedido por `devkit-pasada`, y el bucle la planifica (hijas o comentario
  en la card).
- Sin Criterios de aceptación (repite con la VM apagada), muévela a `Lista` y
  espera una hora. Esperado: `estado` dice `TERMINATED` y ningún arranque nuevo.

**6. No enciende dos veces.** Con trabajo pendiente y la VM en `RUNNING`, lanza el
job a mano tres veces seguidas:

```sh
for i in 1 2 3; do
  gcloud run jobs execute devkit-pasada --project=devkit-dcz \
    --region=northamerica-south1 --wait
done
pasadas 3; arranques
gcloud compute instances list --project=devkit-dcz
```

Esperado: las tres dicen `no enciendo: devkit está en RUNNING` (igual que las del
sondeo mientras tanto), ningún arranque nuevo y la lista muestra una sola
instancia.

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

**Cuidado:** antes, revisa [si el `apply` borra el disco de la
VM](#antes-de-un-apply-sobre-una-vm-que-ya-existe).

El `apply` le pone la cuenta de servicio a la VM: hazlo sin agentes en curso.
Habilita antes la API (`gcloud services enable iam.googleapis.com`). Después,
dentro de la VM, reconstruye los contenedores para que el proxy y la imagen
traigan el cambio: `devkit recreate devkit`.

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

# 1. Desactiva el vigilante por los dos caminos, para que nada encienda la VM
#    mientras se desmonta. El workflow vive en GitHub: `destroy` no lo borra y,
#    sin VM, fallaría en cada ejecución.
gcloud scheduler jobs pause devkit-sondeo --project="$PROJECT" \
  --location=us-south1
gh workflow disable encender-vm -R byroncz/dotfiles

# 2. Borra la VM, la regla, la subred, la red, la cuenta de servicio de la VM,
#    la identidad de GitHub con sus roles y el bucket de respaldo con las
#    credenciales guardadas. También el camino de GCP: el sondeo, el job, la
#    imagen, los dos secretos con sus valores, las cuentas devkit-pasada,
#    devkit-sondeo y devkit-construccion y el bucket de construcción.
terraform destroy -var="project_id=$PROJECT"

# 3. Desvincula la facturación: desde aquí el proyecto no puede generar cargos.
gcloud billing projects unlink "$PROJECT"

# 4. Apaga el proyecto. Se borra 30 días después, con el bucket del estado.
gcloud projects delete "$PROJECT"
```

Borrar los secretos no invalida los tokens: revoca el de GitHub y elimina la
integración en Notion.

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
