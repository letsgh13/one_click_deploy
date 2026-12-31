# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Projekt

Infrastruktura kursu: Airflow (KubernetesExecutor), JupyterHub i monitoring na klastrze kubeadm w GCP (1 master + 2 workery, własne VM, nie GKE). Dokumentacja i komentarze są po polsku.

## Zasada: zmiany infrastruktury tylko przez GitHub Actions

Infrastrukturę zmienia wyłącznie pipeline w GitHub Actions, po przejściu przez pull request. Lokalnie nie uruchamiaj `terraform apply/destroy/import/state`, `scripts/deploy.sh`, `scripts/destroy.sh`, `green-blue-switch.sh deploy|switch|rollback` ani poleceń `gcloud`, `gsutil`, `kubectl`, `helm`, które zmieniają stan. Opisy takich poleceń w README.md są dokumentacją, nie instrukcją dla agenta.

Pipeline to `.github/workflows/deploy.yml` (ręczny `workflow_dispatch`: `lint` → `plan` → `apply` po zatwierdzeniu w `production` → `smoke-test`). State jest w GCS (`backend "gcs" {}`, bucket i prefix przy `init`); lokalnie do lintu używaj `init -backend=false`, a `output`/`show` wymagają `init` z `-backend-config`. Wymaganą konfigurację opisuje README.md. Plan zawiera hasła, a repozytorium jest publiczne, więc artefakt z planem musi pozostać zaszyfrowany.

### Blokada w Claude Code

`.claude/settings.json` (`permissions.deny`) odrzuca:

- zmieniające stan polecenia `terraform` (także z `-chdir=`), `gcloud`, `gsutil`, `kubectl` i `helm`,
- `deploy.sh`, `destroy.sh` i `setup_oidc.sh`, również przez `bash`/`sh`,
- `green-blue-switch.sh deploy|switch|rollback` (`status` działa),
- odczyt `.env`.

Odmowa jest zamierzona: nie obchodź jej inną formą wywołania, tylko przygotuj zmianę w PR. Reguły dopasowują tekst polecenia, więc to zabezpieczenie przed pomyłką, a nie granica bezpieczeństwa; właściwą granicą są uprawnienia w GCP i zatwierdzenie w GitHub.

## Commity: Conventional Commits

`<typ>(<zakres>): <opis>`, np. `fix(terraform): popraw port w output airflow_ui`.

- Typy: `feat`, `fix`, `docs`, `ci`, `build`, `refactor`, `test`, `chore`, `perf`, `style`, `revert`.
- Zakres opcjonalny: `terraform`, `helm`, `k8s`, `scripts`, `dags`, `ci`, `agent`.
- Zmiana łamiąca zgodność: `!` po typie/zakresie i stopka `BREAKING CHANGE:`.

## Lint (lokalnie, bez dostępu do chmury)

```bash
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false && terraform -chdir=terraform validate
(cd terraform && tflint --init && tflint)
ruff check .
shellcheck scripts/*.sh
```

Te same kroki uruchamia `.github/workflows/lint.yml` (PR do `main` i `workflow_call`); tam są przypięte wersje narzędzi. Konfiguracja: `ruff.toml`, `terraform/.tflint.hcl`.

Pojedynczy plik: `ruff check dags/hello_world.py`, `shellcheck scripts/deploy.sh`. Repozytorium nie ma testów automatycznych. `stress_test.py` to test obciążeniowy żywego klastra Spark (którego obecny stos już nie stawia), nie test jednostkowy.

## Odczyt stanu

```bash
terraform -chdir=terraform output
terraform -chdir=terraform show
./scripts/green-blue-switch.sh status
kubectl get pods -A
kubectl logs -n airflow -l component=scheduler --tail=100
helm list -A
gcloud compute instances list
gsutil ls gs://<project_id>-airflow-spark-course-dags/
```

## Architektura

**Przepływ wdrożenia.** `terraform/` tworzy sieć, buckety i VM-ki, a konfigurację klastra robią skrypty startowe: `scripts/master-init.sh` i `scripts/worker-join.sh`. Terraform przekazuje im dane przez metadata instancji (`tf_*`, w tym hasła). Master zapisuje join-command do bucketu `...-bootstrap`, a workery go stamtąd pobierają. `terraform apply` kończy się na długo przed gotowością klastra: koniec instalacji oznacza linia `SETUP ZAKOŃCZONY` w `/var/log/master-init.log`.

**`helm/` i `k8s/` nie są używane przy bootstrapie.** `master-init.sh` ma własne, wpisane w heredoc wartości Helm, manifest Service i reguły alertów. Pliki w `helm/airflow/` służą tylko `green-blue-switch.sh`. Zmiana konfiguracji świeżego klastra wymaga edycji `master-init.sh`, a często też odpowiadającego mu pliku w `helm/` lub `k8s/`. Skrypt startowy działa przy starcie VM, więc jego zmiana nie przebudowuje działającego klastra.

**Green-blue.** Service `airflow-active` (NodePort 30080) wybiera webserver po etykiecie `slot`. Scheduler działa tylko w aktywnym slocie.

**DAG-i.** Airflow czyta je z hostPath `/opt/airflow/dags` na masterze (dlatego pody Airflow są przypięte do mastera). DAG-i `run_script_analitykXX` generuje `master-init.sh`; katalog `dags/` z repozytorium nie jest nigdzie automatycznie kopiowany. Bucket `...-dags` przechowuje skrypty analityków, które DAG pobiera w czasie uruchomienia.

## Znane niespójności

- `notebooks/airflow_helper.py` wywołuje DAG `analityk_run_script`, a istnieją tylko `run_script_analitykXX` i `admin_run_script`.
- `master-init.sh` nie ustawia zmiennej Airflow `dag_bucket`, której oczekują DAG-i, i nie używa `JUPYTERHUB_ADMIN_PASSWORD` (admin loguje się hasłem analityków).
- Output `airflow_ui` wskazuje port 8080 (UI jest na 30080); `spark_master_ui` i porty Spark to pozostałość po usuniętym Sparku.
- README odwołuje się do `.env.example` i plików `*_presentation.md`, których nie ma.
- W kodzie są wpisane na sztywno hasła (`master-init.sh`, `airflow_helper.py`, `stress_test.py`). Nie kopiuj ich do nowych plików.

## Sekrety

Lokalnie hasła są w `.env` (czytanym przez `deploy.sh`), a Terraform przyjmuje je jako zmienne `sensitive`. `.gitignore` ignoruje wszystkie pliki `*.json` poza `helm/`, więc nowy potrzebny JSON wymaga jawnego wyjątku.
