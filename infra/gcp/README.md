# VM de devkit en GCP

Terraform de la máquina donde corre devkit: una red propia, una subred, una
regla de firewall para IAP y una VM ARM64 (`c4a-standard-2`, Debian 13, disco
`hyperdisk-balanced` de 50 GB, sin cuenta de servicio). Los valores están en
`variables.tf`; por defecto describen el proyecto `devkit-dcz`.

Los comandos se corren en Cloud Shell (trae `terraform` y `gcloud`), desde
`infra/gcp/`.

Fuera de este Terraform, porque deben sobrevivir a `terraform destroy`: el
proyecto, su vínculo de facturación y la alerta de presupuesto (vive en la
cuenta de facturación).

## Desplegar desde cero

Requisito: el proyecto existe y tiene facturación vinculada.

```sh
PROJECT=devkit-dcz
gcloud config set project "$PROJECT"
gcloud services enable compute.googleapis.com storage.googleapis.com iap.googleapis.com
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

## Desmontar

El orden importa. Antes, copia fuera de la VM lo que quieras conservar: el
disco se borra con ella.

```sh
# 1. Borra la VM, la regla, la subred y la red.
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
  importar los cuatro recursos uno por uno.
- En el bucket sobrevive a Cloud Shell, se puede usar desde cualquier máquina,
  tiene bloqueo (dos `apply` a la vez no lo corrompen) y el versionado permite
  volver a una copia anterior.
- El bucket muere con el proyecto, y está bien: el estado solo sirve para
  gestionar recursos de ese proyecto.
- El bucket se crea con `gcloud`, no con este Terraform: un `destroy` borraría
  el lugar donde guarda su propio estado.
- Costo: un archivo de pocos KB, despreciable.

Un estado nunca se commitea (`.gitignore` excluye `*.tfstate`).

### Mover el estado local actual al bucket (una sola vez)

Con el bucket ya creado y desde `infra/gcp/`:

```sh
cp ~/devkit-infra/terraform.tfstate ~/devkit-infra/terraform.tfstate.respaldo
cp ~/devkit-infra/terraform.tfstate .
terraform init -migrate-state -backend-config="bucket=devkit-dcz-tfstate"
terraform plan   # debe decir: 0 to add, 0 to change, 0 to destroy
```

Responde `yes` a la pregunta de copiar el estado. Si `plan` muestra cambios, no
apliques: el código no describe lo desplegado.
