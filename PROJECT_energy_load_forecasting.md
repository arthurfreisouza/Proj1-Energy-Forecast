# Project 1: Real-Time European Energy Load Forecasting (Azure MLOps)

**Timeline:** Weeks 1–5 (Mon 30 Nov 2026 → Sun 3 Jan 2027). This is "month 1" of the AI-300 plan.
- Weeks 4–5 fall on Christmas/New Year, so they are planned as **5 study days each** instead of 7.

**Exam:** AI-300, *Operationalizing Machine Learning and Generative AI Solutions*. Your spec called it "Azure Machine Learning Specialty", which is not the official name.

**Exam domains covered:** D1 MLOps infrastructure (15–20%) and most of D2 ML lifecycle & operations (25–30%).

**Budget:** about 64 h (2 h/day).

---

## 1. Problem statement

Build a production-grade MLOps system on Azure that forecasts **next-hour electricity load (MW) for Germany (DE)**. Spain (ES) is the stretch goal, using the same code with `country=ES`.

**Core pattern:**
- **Weekly batch retraining** (Sunday 06:00 UTC) with a champion/challenger gate.
- **Real-time REST inference** on an Azure ML Managed Online Endpoint, with automated blue/green rollout.
- **Drift monitoring** feeding back into retraining.

### Changes I made to your spec (and why)

| # | Spec said | Changed to | Why |
|---|-----------|-----------|-----|
| 1 | Compare challenger RMSE with the champion's *stored* validation RMSE | **Re-score the champion on this week's holdout** and compare both on the same data | RMSEs from different weeks come from different holdouts and aren't comparable. Winter weeks naturally have larger errors, so the comparison would be wrong. |
| 2 | Real weekly cadence | **Time-warp replay.** The real cron stays configured for "production", but a manual `advance_week` trigger lets you replay several weeks per study session | On a real calendar you'd get only 4 retrains in the month. You need about 10+ cycles to actually see seasonal drift and champion changes. |
| 3 | Endpoint live all week, with a client simulating telemetry | Endpoint **up only during study sessions**. The client replays a week of hourly requests in about 3 minutes | A managed online endpoint bills per VM-hour, whether or not it gets traffic. 24/7 is roughly $150–200/month on a DS3_v2. |
| 4 | Event Grid `ModelRegistered` deploys the model | Event Grid → **Azure Function → GitHub `repository_dispatch`** → `deploy.yml` workflow | Event Grid only routes events and can't run a deployment itself. GitHub Actions also gives you approval gates and an audit log. |
| 5 | Terraform or Bicep | **Bicep** | The exam skills name Bicep + Azure CLI explicitly. |
| 6 | Target `load_actual_entsoe_transparency` | `DE_load_actual_entsoe_transparency`, keyed on `utc_timestamp` | OPSD columns carry a country prefix. The final OPSD release covers **2015 → Sep 2020**, so you replay 2017–2019 history. |
| 7 | Weather as a feature | Historical **actuals from Open-Meteo**, used as a stand-in for weather forecasts | A real system would use *forecasted* weather. Using actuals leaks a little future information, so write that down as a known limitation. For t+1h it's minor. |
| 8 | (not covered) | **One shared `features.py`** used by training *and* the inference client | This prevents training/serving skew, which is a classic exam scenario. |
| 9 | Raw Parquet only | Raw Parquet + a **silver Delta table** (MERGE upserts, time travel), with the Delta version logged to MLflow | Replays become idempotent and you get data lineage. You also wanted Delta Lake in the plan. |
| 10 | (not covered) | **A DevSecOps layer:** CodeQL, Dependabot, secret scanning + push protection, IaC scanning (PSRule for Azure), Python SAST + dependency audit, container image scanning, hardened workflows, branch rulesets, and a model-artifact scan before registration | These are standard in production MLOps. See §7. |

---

## 2. Dataset & features

**Sources:**
- **OPSD Time Series**, `time_series_60min_singleindex.csv`: https://data.open-power-system-data.org/time_series/
  - Columns used: `utc_timestamp`, `DE_load_actual_entsoe_transparency`, `DE_solar_generation_actual`, `DE_wind_generation_actual`.
- **Open-Meteo Historical API** (free, no API key): `https://archive-api.open-meteo.com/v1/archive`
  - Hourly `temperature_2m`, `shortwave_radiation` and `wind_speed_100m` for 5 large German cities (Berlin, Hamburg, Munich, Cologne, Frankfurt).
  - Combine them into a **population-weighted** national average.
- **`holidays`** Python package for German public holiday flags.

**Replay windows:**
- Baseline training window: **2016-W01 → 2016-W52**.
- Replay: **2017-W01 onward**, one ISO week at a time, into `raw/year=YYYY/week=WW/`.

**Features** (all at time *t*, predicting y = load at *t+1h*):

| Group | Features |
|-------|----------|
| Calendar | `hour`, `dow`, `is_weekend`, `month`, `is_holiday`, `sin/cos(hour)`, `sin/cos(day_of_year)` |
| Lags | `load_lag_1h`, `load_lag_24h`, `load_lag_168h` |
| Rolling | `load_roll24_mean` and `load_roll24_std`, both computed on `load.shift(1)`. The shift is required to avoid leakage. |
| Exogenous | weighted temperature, irradiance, wind speed. Optional: solar and wind generation. |

**Leakage rules** (enforced by `tests/test_features.py`):
- Every lag and rolling feature must only use data from times ≤ *t*.
- Splits are chronological: the last 7 days are the holdout, and CV uses `TimeSeriesSplit`.
- Shuffled splits are not allowed anywhere.

> To do day-ahead forecasting (*t+24h*), every lag must be ≥ 24h. That would make a good stretch variant (a second model and endpoint).

---

## 3. Architecture

```mermaid
flowchart LR
  subgraph DP["① Data Plane"]
    SRC[("source/ OPSD + Open-Meteo<br/>(uploaded once)")] --> FN["Azure Function (UAMI)<br/>Timer: Sat 23:00 UTC<br/>HTTP: advance_week"]
    FN --> RAW[("ADLS Gen2<br/>raw/year=/week=/")]
  end

  subgraph TP["② Training Control Plane"]
    SCH["JobSchedule<br/>cron 0 6 * * 0 UTC"] --> PIPE["Pipeline v2<br/>prep → train → evaluate → register"]
    RAW --> PIPE
    PIPE --> SILVER[("processed/ Delta silver<br/>+ versioned data asset")]
    PIPE --> REG[("Model Registry<br/>MLflow models + tags")]
  end

  subgraph IP["③ Real-Time Inference Plane"]
    EG["Event Grid<br/>ModelRegistered"] --> DFN["Function → GitHub<br/>repository_dispatch"]
    DFN --> GHA["deploy.yml<br/>green → smoke → mirror → 10% → 100%"]
    GHA --> EP["Managed Online Endpoint<br/>blue | green"]
    CLIENT["Telemetry replay client<br/>(shared features.py)"] --> EP
  end

  subgraph MF["④ Monitoring Feedback Loop"]
    EP --> DC[("Data collector<br/>inference-logs/")]
    DC --> MON["Model Monitor (daily)<br/>data drift · prediction drift · quality"]
    MON --> ALERT["Email + Azure Monitor alert<br/>→ Function → trigger retrain"]
    ALERT --> PIPE
  end

  REG --> EG
  EP --> AI["Application Insights<br/>latency · 4xx/5xx · RPS"]
```

**Azure resource stack:**

| Resource | Configuration |
|----------|---------------|
| Storage (ADLS Gen2, HNS on) | Containers: `source`, `raw`, `processed`, `inference-logs` |
| User-Assigned Managed Identity `id-energy` | Storage Blob Data Contributor (storage), AzureML Data Scientist (workspace), Key Vault Secrets User |
| Azure ML workspace | Plus Key Vault, ACR, App Insights + Log Analytics |
| Compute cluster `cpu-cluster` | `Standard_DS3_v2`, min 0 / max 2, `idle_time_before_scale_down: 120`, identity `id-energy` |
| Datastore `energy_adls` | ADLS Gen2, **identity-based** (no stored credentials) |
| Function App (Flex Consumption, Python) | `ingest_weekly` (timer), `advance_week` (HTTP), `on_model_registered` (Event Grid) |
| Event Grid system topic | On the workspace, filtered to `Microsoft.MachineLearningServices.ModelRegistered` |
| Managed Online Endpoint `energy-load-de` | `auth_mode: aad_token`, deployments `blue` / `green` |

---

## 4. Repository structure

```
energy-mlops/
├── infra/
│   ├── main.bicep
│   ├── modules/            # storage, identity, aml, compute, function, monitoring, eventgrid
│   └── params/             # dev.bicepparam, prod.bicepparam
├── src/                    # ← component `code:` points HERE so components can import energy/
│   ├── energy/             # shared library: features.py, schema.py, metrics.py
│   ├── components/
│   │   ├── prep/           # prep.py + prep.yml
│   │   ├── train/          # train.py + train.yml
│   │   ├── evaluate/       # evaluate.py + evaluate.yml
│   │   └── register/       # register.py + register.yml
│   ├── functions/          # function_app.py (ingest_weekly, advance_week, on_model_registered)
│   └── inference/          # client.py (replays a week of requests), payload builder
├── environments/           # Dockerfile + requirements.txt (pinned) + environment.yml
│                           #   (a Docker build context, so Dependabot + Trivy can see the deps)
├── pipelines/              # retrain_pipeline.yml, retrain_pipeline.py, schedule_weekly.yml
├── endpoints/              # endpoint.yml, deployment.yml, rollout.sh
├── monitoring/             # monitor.yml
├── notebooks/              # 01_eda.ipynb, 02_compare_runs.ipynb, 03_drift_analysis.ipynb
├── scripts/                # prepare_source.py, up.sh, down.sh, nuke.sh
├── tests/
│   ├── test_features.py    # leakage + correctness
│   ├── test_schema.py      # schema, missing timestamps, load > 0
│   └── smoke/sample.json   # endpoint smoke payload
├── .pre-commit-config.yaml # ruff (incl. bandit "S" rules), gitleaks, end-of-file fixers
├── ps-rule.yaml            # PSRule for Azure config (Bicep expansion)
├── SECURITY.md             # how to report vulnerabilities
└── .github/
    ├── dependabot.yml      # pip, docker, github-actions updates
    └── workflows/
        ├── ci.yml          # PR: ruff, pytest, bicep lint, what-if
        ├── codeql.yml      # CodeQL: python + actions (PR, push, weekly)
        ├── security.yml    # PSRule (IaC), bandit, pip-audit, Trivy, zizmor, SARIF upload
        ├── infra.yml       # main: deploy Bicep (OIDC)
        └── deploy.yml      # repository_dispatch: blue/green rollout
```

---

## 5. Week-by-week plan (day by day)

Each day: **30 min** Microsoft Learn on the exam skill in the right-hand column, **75 min** building, **15 min** notes and flashcards.

### Week 1: Local prototype (30 Nov – 6 Dec) · all local, no Azure cost
| Day | Build | Exam skill |
|-----|-------|------------|
| Mon | Azure subscription + **budget alerts**. Install `az` + `ml` extension, `uv`/Python 3.11, `azure-ai-ml`, `mlflow`, `deltalake`, `lightgbm`, `holidays`. Create the repo skeleton. Download OPSD. EDA on the DE columns: gaps, DST hours, outliers. | Notebooks for exploration |
| Tue | `scripts/prepare_source.py`: fetch Open-Meteo for 5 cities, compute weighted weather, join on `utc_timestamp`. Write a local **bronze Delta** table partitioned by `year/week`. | — |
| Wed | `src/energy/features.py` + `tests/test_features.py`. Include a **leakage test**: perturb future values and assert the features don't change. | Source control for ML (Git) |
| Thu | Seasonal-naive baseline (`lag_168h`), then LightGBM with `TimeSeriesSplit`. Track with a local **MLflow** server: params, MAE/RMSE/MAPE, feature importance plot, `signature` + `input_example`, and the **Delta version as a tag**. | Experiment tracking with MLflow |
| Fri | `scripts/replay.py --as-of 2017-W05`: writes ISO-week partitions. **Silver Delta** with `MERGE` so re-running a week is idempotent. Practise time travel (`load_as_version`). | — |
| Sat | Champion/challenger locally: loop over 8 replay weeks → retrain → re-score the champion on the same holdout → promote using MLflow registry **aliases** (`@champion`). Plot weekly RMSE. | Compare model performance across jobs |
| Sun | **Security baseline (1 h):** make the repo **public** (see §7 for why), turn on Dependabot alerts + security updates, secret scanning + **push protection**, and CodeQL. Add `.pre-commit-config.yaml` (ruff with `S` rules, gitleaks), `dependabot.yml` and `SECURITY.md`. **Review (1 h):** AML workspace architecture, SDK v2 vs CLI v2. | Source control for ML |

✅ **Done when:** `python scripts/local_loop.py --weeks 8` prints the champion history, and the MLflow UI shows lineage (Delta version → run → model).

### Week 2: Platform as code (7 – 13 Dec) · D1
| Day | Build | Exam skill |
|-----|-------|------------|
| Mon | Bicep modules: storage (HNS + 4 containers), Log Analytics + App Insights, Key Vault, UAMI. Run `az deployment group what-if`. | Deploy AML resources with Bicep & CLI |
| Tue | Bicep: AML workspace, compute cluster (min 0 / max 2 / 120 s, UAMI), role assignments. Deploy to `rg-energy-dev`. | Workspaces, compute targets, IAM |
| Wed | GitHub OIDC (federated credential on an app registration or the UAMI). Scope the **subject to an environment** (`repo:<you>/energy-mlops:environment:prod`), not the whole repo. `ci.yml` (ruff, pytest, bicep lint, what-if on PR) and `infra.yml` (deploy on merge to `main`). Every workflow gets top-level `permissions: contents: read`, plus `id-token: write` only on the deploy jobs. | GitHub integration (secure access), Actions provisioning |
| Thu | Identity-based datastore `energy_adls`. Upload `source/`. **Environment from a Docker build context** (`environments/Dockerfile` + pinned `requirements.txt`, via `az ml environment create`). Data assets: `uri_folder` for `raw/`, and **MLTable from Delta** pinned to a version. | Datastores, data assets, environments |
| Fri | Azure Function app (Flex Consumption, UAMI): `ingest_weekly` timer **`0 0 23 * * 6`** (NCRONTAB has 6 fields, seconds first) and `advance_week` HTTP. The week cursor lives in `raw/_state/cursor.json`. Test locally with Azurite. | (Supporting infra) |
| Sat | **Registries:** create `energy-registry` and publish the environment. **Networking lab** in a *throwaway* RG: managed VNet (`allow_internet_outbound`), public network access disabled, private endpoint. Inspect it, then **delete the RG**. | Registries, restrict network access |
| Sun | **Security pipeline (1 h):** `security.yml` with PSRule for Azure on `infra/`, bandit, pip-audit, a Trivy scan of the environment image, and zizmor on the workflows. All results go to the **Security tab as SARIF**. Add a **branch ruleset** on `main`: PR required, required checks (ci, codeql, security), no force-push. Fix whatever PSRule flags in your Bicep (TLS min version, public blob access, soft-delete…). **Review (1 h):** draw the RBAC map from memory. | Network/identity hardening |

✅ **Done when:** a fresh clone + merge to `main` rebuilds the whole dev platform with no secrets in GitHub, and every PR shows green CodeQL, IaC, dependency and container checks.

### Week 3: Training pipeline & schedule (14 – 20 Dec) · D2
| Day | Build | Exam skill |
|-----|-------|------------|
| Mon | Run `train.py` as a **command job** on `cpu-cluster`. MLflow tracks to the workspace automatically. Compare with the local run. | Run training scripts |
| Tue | Components: `prep.yml` (schema checks, missing-hour check, `load > 0`, features, chronological split, MERGE into silver Delta) and `train.yml` (output type `mlflow_model`). | Components |
| Wed | **Sweep job** over `train`: `learning_rate` loguniform, `num_leaves` choice, random sampling + **Bandit** early termination, then Bayesian (no early termination). Minimise `val_rmse`. | Automate hyperparameter tuning |
| Thu | `evaluate.py` (re-score the champion on the current holdout, plus an SLA gate on MAPE) and `register.py` (register only if promoted; tags `training_week`, `val_rmse`, `val_mape`, `delta_version`, `git_sha`). Before registering, run **`modelscan`** on the model artifact (pickle files can execute code when loaded). **Archive** stale versions. | Register MLflow model, lifecycle/archiving |
| Fri | Build the full pipeline (SDK `@pipeline` **and** YAML) and run it end to end. Use `02_compare_runs.ipynb` with `mlflow.search_runs()`. Merge this week's Dependabot PRs and check that the pipeline still passes. | Training pipelines, compare jobs |
| Sat | Create `schedule_weekly.yml` (`0 6 * * 0` UTC), then **disable** it for study. Time-warp: `advance_week` ×3 → run the pipeline ×3. **AutoML forecasting** benchmark (`forecast_horizon`, `time_column_name`) vs your LightGBM. | AutoML, pipelines on a schedule |
| Sun | Review. Flashcards: sweep policies, output types, schedule triggers. | — |

✅ **Done when:** three replayed weeks produce three pipeline runs, and the registry shows which ones were promoted and why (tags).

### Week 4: Real-time serving & automated rollout (21 – 27 Dec) · D2 · 🎄 5 study days
| Day | Build | Exam skill |
|-----|-------|------------|
| Mon | Endpoint `energy-load-de` (`aad_token`) + `blue` deployment: **no-code MLflow deployment** with the **data collector on**. `invoke`, `get-logs`. **Delete it at the end of the session.** | Real-time endpoints, managed inference |
| Tue | `src/inference/client.py`: rebuilds features from silver history with the *same* `features.py`, then sends 168 hourly requests at accelerated speed and logs latency. Check App Insights for latency and 4xx/5xx. | Test & troubleshoot endpoints |
| Wed | Manual blue/green: create `green` → smoke test → **mirror 10%** → live 10% → 100% → delete `blue`. Then a **rollback drill**. Move the `stage=production` tag to the new version. | Progressive rollout, safe rollback |
| Thu | Automate it: Event Grid (`ModelRegistered`, filtered by model name) → `on_model_registered` Function → `repository_dispatch` → `deploy.yml`, which runs `rollout.sh` behind the `prod` approval gate. The Function's GitHub credential is a **fine-grained PAT scoped to this one repo** with an expiry date, stored in **Key Vault**, and the Function reads it through its managed identity. Alternative: a GitHub App. | Automation/CI-CD for deployment |
| Fri | **Break-fix drills**, one per issue: wrong model version, environment missing `lightgbm`, wrong payload schema, UAMI missing a role, VM quota error. Read the logs for each. **Batch endpoint** variant: score a whole week to `processed/batch_scores/`. | Troubleshoot endpoints, batch endpoints |
| Sat–Sun | 🎄 Off |  |

✅ **Done when:** registering a better model gets it live at 100% after one approval click, and you can roll back in under 1 minute.

### Week 5: Monitoring & drift loop (28 Dec – 3 Jan) · D2 · 🎆 5 study days
| Day | Build | Exam skill |
|-----|-------|------------|
| Mon | Check the collected payloads in storage. Register `energy-train-baseline` as an **MLTable**, which monitor reference data requires. | Data assets for monitoring |
| Tue | `monitor.yml`: data drift (normalized Wasserstein / PSI), prediction drift and data quality. Run it on demand. **Create drift on purpose:** a winter-trained model gets July traffic. | Detect & analyse data drift |
| Wed | Alerts: monitor email + Azure Monitor alert. **Retraining trigger:** the monitoring job's Event Grid run-status event (or an alert action group) → Function → submit the retrain pipeline. | Retraining/alert triggers |
| Thu | Ground truth: actuals arrive with next week's ingestion. Join them to the logged predictions → realized MAE/MAPE per day into a **gold Delta** table. Alert on a performance regression. | Monitor performance metrics in production |
| Fri | Finish: README with the diagram, runbook (deploy, rollback, retrain, teardown), `down.sh` / `nuke.sh`. **Practice questions on D1+D2.** | — |
| Sat–Sun | 🎆 Off |  |

✅ **Project done when:** `advance_week` with summer data → drift alert → retrain → challenger wins → Event Grid → approval → 100% traffic on the new model, with every step visible in logs.

---

## 6. Code snippets (Azure ML SDK v2 / CLI v2)

> These follow the current v2 schemas, but the monitoring YAML keys change between releases. Before relying on a snippet, check it against the docs (`learn.microsoft.com/azure/machine-learning`) and the `Azure/azureml-examples` repo.

### 6.1 Command component (`src/components/train/train.yml`)
```yaml
$schema: https://azuremlschemas.azureedge.net/latest/commandComponent.schema.json
name: energy_train
version: 1
type: command
display_name: Train LightGBM load forecaster
inputs:
  train_data: {type: uri_folder}
  n_splits: {type: integer, default: 5}
  learning_rate: {type: number, default: 0.05}
  num_leaves: {type: integer, default: 63}
outputs:
  model_output: {type: mlflow_model}
code: ../..                     # = src/, so `energy/` is importable
environment: azureml:energy-env@latest
command: >-
  python components/train/train.py
  --train_data ${{inputs.train_data}}
  --n_splits ${{inputs.n_splits}}
  --learning_rate ${{inputs.learning_rate}}
  --num_leaves ${{inputs.num_leaves}}
  --model_output ${{outputs.model_output}}
```

### 6.2 Champion/challenger gate (core of `evaluate.py`)
```python
import json, os
from pathlib import Path
import mlflow, pandas as pd
from azure.ai.ml import MLClient
from azure.identity import ManagedIdentityCredential
from sklearn.metrics import root_mean_squared_error, mean_absolute_percentage_error

ml = MLClient(
    ManagedIdentityCredential(client_id=os.environ["DEFAULT_IDENTITY_CLIENT_ID"]),  # cluster UAMI
    os.environ["AZUREML_ARM_SUBSCRIPTION"],
    os.environ["AZUREML_ARM_RESOURCEGROUP"],
    os.environ["AZUREML_ARM_WORKSPACE_NAME"],
)

holdout = pd.read_parquet(Path(args.holdout_data) / "holdout.parquet")
X, y = holdout.drop(columns=["y"]), holdout["y"]

challenger = mlflow.pyfunc.load_model(args.challenger_model)
ch_rmse = root_mean_squared_error(y, challenger.predict(X))
ch_mape = mean_absolute_percentage_error(y, challenger.predict(X))

champ = next((m for m in ml.models.list(name=args.model_name)
              if m.tags.get("stage") == "production"), None)

if champ is None:
    promote, cp_rmse = True, None
else:
    # Re-score the champion on THIS week's holdout. Never compare stored metrics.
    champion = mlflow.pyfunc.load_model(f"models:/{args.model_name}/{champ.version}")
    cp_rmse = root_mean_squared_error(y, champion.predict(X))
    promote = ch_rmse < cp_rmse * (1 - args.min_improvement) and ch_mape <= args.max_mape

mlflow.log_metrics({"challenger_rmse": ch_rmse, "challenger_mape": ch_mape,
                    **({"champion_rmse": cp_rmse} if cp_rmse else {})})
Path(args.decision, "decision.json").write_text(json.dumps(
    {"promote": promote, "val_rmse": ch_rmse, "val_mape": ch_mape}))
```

### 6.3 Pipeline: SDK v2 (`pipelines/retrain_pipeline.py`)
```python
from azure.ai.ml import MLClient, Input, load_component
from azure.ai.ml.dsl import pipeline
from azure.identity import DefaultAzureCredential

ml = MLClient.from_config(credential=DefaultAzureCredential())
prep     = load_component(source="src/components/prep/prep.yml")
train    = load_component(source="src/components/train/train.yml")
evaluate = load_component(source="src/components/evaluate/evaluate.yml")
register = load_component(source="src/components/register/register.yml")

@pipeline(name="energy_weekly_retrain", default_compute="cpu-cluster")
def energy_retrain(raw_data: Input, model_name: str = "energy-lgbm-de", holdout_days: int = 7):
    p = prep(raw_data=raw_data, holdout_days=holdout_days)
    t = train(train_data=p.outputs.train_data)
    e = evaluate(challenger_model=t.outputs.model_output,
                 holdout_data=p.outputs.holdout_data, model_name=model_name)
    register(model_output=t.outputs.model_output,
             decision=e.outputs.decision, model_name=model_name)

job = energy_retrain(raw_data=Input(type="uri_folder",
                     path="azureml://datastores/energy_adls/paths/raw/"))
job = ml.jobs.create_or_update(job, experiment_name="energy-retrain")
ml.jobs.stream(job.name)
```

### 6.4 Pipeline: YAML (`pipelines/retrain_pipeline.yml`, used by the schedule)
```yaml
$schema: https://azuremlschemas.azureedge.net/latest/pipelineJob.schema.json
type: pipeline
display_name: energy_weekly_retrain
experiment_name: energy-retrain
settings:
  default_compute: azureml:cpu-cluster
inputs:
  raw_data:
    type: uri_folder
    path: azureml://datastores/energy_adls/paths/raw/
  model_name: energy-lgbm-de
jobs:
  prep:
    type: command
    component: ../src/components/prep/prep.yml
    inputs:
      raw_data: ${{parent.inputs.raw_data}}
      holdout_days: 7
  train:
    type: command
    component: ../src/components/train/train.yml
    inputs:
      train_data: ${{parent.jobs.prep.outputs.train_data}}
  evaluate:
    type: command
    component: ../src/components/evaluate/evaluate.yml
    inputs:
      challenger_model: ${{parent.jobs.train.outputs.model_output}}
      holdout_data: ${{parent.jobs.prep.outputs.holdout_data}}
      model_name: ${{parent.inputs.model_name}}
  register:
    type: command
    component: ../src/components/register/register.yml
    inputs:
      model_output: ${{parent.jobs.train.outputs.model_output}}
      decision: ${{parent.jobs.evaluate.outputs.decision}}
      model_name: ${{parent.inputs.model_name}}
```

### 6.5 Cron JobSchedule (`pipelines/schedule_weekly.yml`)
```yaml
$schema: https://azuremlschemas.azureedge.net/latest/schedule.schema.json
name: energy-weekly-retrain
display_name: Weekly retrain (Sun 06:00 UTC)
trigger:
  type: cron
  expression: "0 6 * * 0"      # AML cron = 5 fields (Functions NCRONTAB = 6 fields!)
  time_zone: "UTC"
create_job: ./retrain_pipeline.yml
```
```bash
az ml schedule create  -f pipelines/schedule_weekly.yml
az ml schedule disable -n energy-weekly-retrain   # while studying in time-warp mode
```

### 6.6 Endpoint + deployment (`endpoints/`)
```yaml
# endpoint.yml
$schema: https://azuremlschemas.azureedge.net/latest/managedOnlineEndpoint.schema.json
name: energy-load-de
auth_mode: aad_token
```
```yaml
# deployment.yml  (no-code MLflow deployment: no score.py or environment needed)
$schema: https://azuremlschemas.azureedge.net/latest/managedOnlineDeployment.schema.json
name: green
endpoint_name: energy-load-de
model: azureml:energy-lgbm-de@latest
instance_type: Standard_DS3_v2
instance_count: 1
data_collector:
  collections:
    model_inputs:  {enabled: 'True'}
    model_outputs: {enabled: 'True'}
```

### 6.7 Blue/green rollout (`endpoints/rollout.sh`, called by `deploy.yml`)
```bash
#!/usr/bin/env bash
set -euo pipefail
EP=energy-load-de; VERSION=$1
LIVE=$(az ml online-endpoint show -n $EP --query "traffic" -o json \
        | python -c "import sys,json;t=json.load(sys.stdin);print(max(t,key=t.get) if t else '')")
NEW=$([ "$LIVE" = "blue" ] && echo green || echo blue)

az ml online-deployment create -f endpoints/deployment.yml --endpoint-name $EP \
  --set name=$NEW model=azureml:energy-lgbm-de:$VERSION

# 1) smoke test directly against the new deployment (0% public traffic)
az ml online-endpoint invoke -n $EP --deployment-name $NEW --request-file tests/smoke/sample.json

if [ -n "$LIVE" ]; then
  # 2) shadow: copy 10% of live traffic, responses discarded
  az ml online-endpoint update -n $EP --mirror-traffic "$NEW=10";  sleep 300
  az ml online-endpoint update -n $EP --mirror-traffic "$NEW=0"
  # 3) canary 10% → check App Insights error rate / latency → 100%
  az ml online-endpoint update -n $EP --traffic "$LIVE=90 $NEW=10"; sleep 300
  az ml online-endpoint update -n $EP --traffic "$NEW=100 $LIVE=0"
  az ml online-deployment delete -n $LIVE -e $EP --yes --no-wait
else
  az ml online-endpoint update -n $EP --traffic "$NEW=100"
fi
# ROLLBACK (while LIVE still exists): az ml online-endpoint update -n $EP --traffic "$LIVE=100 $NEW=0"
```
- Smoke payload (`tests/smoke/sample.json`) uses the MLflow format: `{"input_data": {"columns": [...], "index": [0], "data": [[...]]}}`.
- **Watch out:** the monitor targets one *deployment*. After a swap, `deploy.yml` must update `monitor.yml` to point at `$NEW`.

### 6.8 Model monitor (`monitoring/monitor.yml`)
```yaml
$schema: http://azureml/sdk-2-0/Schedule.json
name: energy-load-monitor
trigger:
  type: recurrence
  frequency: day
  interval: 1
  schedule: {hours: 3, minutes: 0}
create_monitor:
  compute:
    instance_type: standard_e4s_v3      # serverless Spark
    runtime_version: "3.4"
  monitoring_target:
    ml_task: regression
    endpoint_deployment_id: azureml:energy-load-de:green
  monitoring_signals:
    feature_drift:
      type: data_drift
      # production_data omitted → taken from the deployment's data collector
      reference_data:
        input_data: {path: azureml:energy-train-baseline:1, type: mltable}
        data_context: training
        target_column_name: y
      features:
        top_n_feature_importance: 10
      metric_thresholds:
        numerical:
          normalized_wasserstein_distance: 0.1
    prediction_drift:
      type: prediction_drift
      reference_data:
        input_data: {path: azureml:energy-train-baseline:1, type: mltable}
        data_context: training
        target_column_name: y
      metric_thresholds:
        numerical:
          normalized_wasserstein_distance: 0.1
    data_quality:
      type: data_quality
      reference_data:
        input_data: {path: azureml:energy-train-baseline:1, type: mltable}
        data_context: training
      metric_thresholds:
        numerical:
          null_value_rate: 0.01
          out_of_bounds_rate: 0.02
  alert_notification:
    emails: [you@example.com]
```
```bash
az ml schedule create -f monitoring/monitor.yml
```
- Numerical drift metrics are Jensen-Shannon, normalized Wasserstein, PSI and two-sample KS. Categorical metrics are JS, PSI and chi-squared. **Know which applies to which: this is exam material.**

---

## 7. Security & supply-chain pipeline (DevSecOps)

### 7.1 What runs where
| Layer | Tool | When | Blocks merge? |
|-------|------|------|---------------|
| Secrets | GitHub **secret scanning + push protection**, **gitleaks** (pre-commit) | every push / commit | ✅ the push is rejected |
| Code (SAST) | **CodeQL** (`python` + `actions`, `security-extended` queries), **bandit** / ruff `S` rules | PR, push to main, weekly | ✅ on high severity |
| Dependencies | **Dependabot** alerts + security updates + version updates; **pip-audit** in CI | weekly + PR | ✅ pip-audit on known CVEs |
| IaC | **PSRule for Azure** (Microsoft's rules based on the Azure Well-Architected Framework) on Bicep. Checkov is an alternative. | PR | ✅ |
| Containers | **Trivy** on the AML environment image (`CRITICAL,HIGH`, `--ignore-unfixed`) | PR touching `environments/` | ✅ |
| CI/CD itself | **zizmor** (workflow security linter), actions pinned to commit SHAs, least-privilege `permissions:`, environment-scoped OIDC | PR | ✅ |
| ML artifacts | **modelscan** on the MLflow model before registration | pipeline `register` step | ✅ (no registration) |
| Cloud posture | **Defender for Cloud** foundational CSPM (free) recommendations for Storage / Key Vault / AML | weekly glance | — |
| GenAI (W9) | Foundry **AI Red Teaming Agent** / PyRIT, plus prompt-injection (XPIA) evaluations | eval workflow | ✅ via thresholds |

> **Why the repo should be public:**
> - Public repos get CodeQL code scanning, secret scanning and push protection **for free**. On private repos these need paid GitHub Advanced Security (Code Security / Secret Protection). Dependabot is free either way.
> - Because you use OIDC, the repo holds **no secrets**.
> - Keep subscription/tenant IDs in repo *variables* anyway, and never commit `.env` files. Push protection backs that up.

### 7.2 `.github/dependabot.yml`
```yaml
version: 2
updates:
  - package-ecosystem: pip
    directory: "/environments"          # training/serving image deps
    schedule: {interval: weekly, day: monday}
    groups:
      azure-sdk: {patterns: ["azure-*", "azureml-*"]}
      ml-stack:  {patterns: ["mlflow*", "lightgbm", "scikit-learn", "pandas", "deltalake"]}
    open-pull-requests-limit: 5
  - package-ecosystem: pip
    directory: "/src/functions"
    schedule: {interval: weekly}
  - package-ecosystem: docker           # base image in environments/Dockerfile
    directory: "/environments"
    schedule: {interval: weekly}
  - package-ecosystem: github-actions   # keeps SHA-pinned actions up to date
    directory: "/"
    schedule: {interval: weekly}
```
> Dependabot can't read AML `conda.yml` files. That's why the environment uses a Docker build context with a plain `requirements.txt`.

### 7.3 `.github/workflows/codeql.yml`
```yaml
name: codeql
on:
  push: {branches: [main]}
  pull_request: {branches: [main]}
  schedule: [{cron: "0 5 * * 1"}]
permissions:
  contents: read
jobs:
  analyze:
    runs-on: ubuntu-latest
    permissions: {contents: read, security-events: write, actions: read}
    strategy:
      fail-fast: false
      matrix:
        language: [python, actions]     # "actions" scans your workflow files too
    steps:
      - uses: actions/checkout@v4       # pin to a full commit SHA; Dependabot keeps it updated
      - uses: github/codeql-action/init@v3      # use the latest major
        with:
          languages: ${{ matrix.language }}
          queries: security-extended
      - uses: github/codeql-action/analyze@v3
        with: {category: "/language:${{ matrix.language }}"}
```

### 7.4 `.github/workflows/security.yml`
```yaml
name: security
on:
  pull_request: {branches: [main]}
  schedule: [{cron: "0 6 * * 1"}]
permissions:
  contents: read
jobs:
  iac:
    runs-on: ubuntu-latest
    permissions: {contents: read, security-events: write}
    steps:
      - uses: actions/checkout@v4
      - uses: microsoft/ps-rule@v2
        with:
          modules: PSRule.Rules.Azure
          inputPath: infra/
          outputFormat: Sarif
          outputPath: reports/ps-rule.sarif
      - uses: github/codeql-action/upload-sarif@v3
        if: always()
        with: {sarif_file: reports/ps-rule.sarif, category: psrule}

  python:
    runs-on: ubuntu-latest
    permissions: {contents: read, security-events: write}
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: {python-version: "3.11"}
      - run: pip install "bandit[sarif]" pip-audit
      - run: bandit -r src -ll -f sarif -o bandit.sarif
      - uses: github/codeql-action/upload-sarif@v3
        if: always()
        with: {sarif_file: bandit.sarif, category: bandit}
      - run: pip-audit -r environments/requirements.txt -r src/functions/requirements.txt --strict

  container:
    runs-on: ubuntu-latest
    permissions: {contents: read, security-events: write}
    steps:
      - uses: actions/checkout@v4
      - run: docker build -t energy-env:ci environments/
      - uses: aquasecurity/trivy-action@master   # pin to a release SHA
        with:
          image-ref: energy-env:ci
          severity: CRITICAL,HIGH
          ignore-unfixed: true
          exit-code: "1"
          format: sarif
          output: trivy.sarif
      - uses: github/codeql-action/upload-sarif@v3
        if: always()
        with: {sarif_file: trivy.sarif, category: trivy}

  workflows:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: pipx run zizmor .github/workflows
```
```yaml
# ps-rule.yaml (repo root)
configuration:
  AZURE_BICEP_FILE_EXPANSION: true
input:
  pathIgnore: ["**", "!infra/**/*.bicep", "!infra/**/*.bicepparam"]
```

### 7.5 Hardening checklist
- [ ] Repo public, with secret scanning + **push protection** on, Dependabot alerts + security updates on, and CodeQL running.
- [ ] Branch ruleset on `main`: PR required, required checks (`ci`, `codeql`, `security`), linear history, no force-push or deletion.
- [ ] Every workflow has top-level `permissions: contents: read`. `id-token: write` only on deploy jobs.
- [ ] Third-party actions pinned to **full commit SHAs**.
- [ ] Federated credential subjects scoped to `environment:dev` / `environment:prod`. Never use `ref:refs/heads/*` wildcards.
- [ ] `prod` environment with required reviewers. Deploy jobs reference `environment: prod`.
- [ ] Storage: `allowBlobPublicAccess: false`, `minimumTlsVersion: TLS1_2`, shared-key access disabled where possible (identity-based only).
- [ ] Key Vault: RBAC authorization mode, soft-delete + purge protection.
- [ ] Endpoint `auth_mode: aad_token`. Callers need the AzureML Data Scientist role or a custom role with the invoke action.
- [ ] `modelscan` gate before model registration. Only load models from **your** registry.
- [ ] `SECURITY.md` present. Review Dependabot PRs weekly (merge grouped minor/patch updates once CI is green).

---

## 8. Cost optimization & cleanup checklist

**Setup (once):**
- [ ] Cost Management **budget** on the subscription, with alerts at 50/80/100%.
- [ ] Log Analytics **daily cap** (e.g. 0.5 GB/day). App Insights sampling on.
- [ ] Compute cluster `min_instances: 0`, `idle_time_before_scale_down: 120`. No compute instance needed: VS Code locally is enough. If you do create one, turn on idle shutdown after 30 min.
- [ ] Function App on **Flex Consumption** (pay per execution).
- [ ] Everything in **`rg-energy-dev`**, with throwaway labs in separate RGs.

**Every study session, before you stop:**
- [ ] `az ml online-endpoint delete -n energy-load-de --yes`. **This is the #1 cost.** A DS3_v2 is about $0.25/h, so check the pricing calculator.
- [ ] `az ml schedule disable` for the retrain *and* monitor schedules. Each monitor run starts serverless Spark.
- [ ] `az ml job list --query "[?status=='Running']"` shows nothing running.
- [ ] Check the cluster has scaled to 0 nodes.

**Weekly:**
- [ ] Look at Cost Analysis grouped by resource. Anything unexpected → investigate.
- [ ] Archive unused model versions. Keep `raw/` small (only replayed weeks).

**Lab-specific traps:**
- [ ] Managed VNet with *approved outbound only* creates an **Azure Firewall**, which is expensive. Use `allow_internet_outbound` and delete the lab RG the same day.
- [ ] Private endpoints bill hourly. Delete the lab RG.
- [ ] Batch endpoints cost nothing when idle; only the job compute bills.

**End of project (W5, or before the exam):**
- [ ] `scripts/nuke.sh`: `az group delete -n rg-energy-dev --yes`.
- [ ] Purge soft-deleted resources so names can be reused: `az ml workspace delete --permanently-delete` (or purge from the portal), `az keyvault purge`.
- [ ] Remove the GitHub federated credential and the app registration.

---

## 9. Exam-skill coverage (check off as you go)
| Skill (from the AI-300 study guide) | Where |
|---|---|
| GitHub integration with secure access (OIDC, scoped identities, rulesets, scanning) | W1 Sun, W2 Wed + Sun |
| Workspace, datastores, compute, IAM | W2 Mon–Thu |
| Data assets, environments, components, registries | W2 Thu–Sat, W3 Tue |
| Bicep + CLI, GitHub integration/Actions, network restriction, Git | W2 |
| MLflow tracking, notebooks, training scripts | W1, W3 Mon |
| AutoML, hyperparameter tuning | W3 Wed, Sat |
| Training pipelines, comparing jobs | W3 Fri |
| Register MLflow model, lifecycle/archiving | W3 Thu |
| Real-time + batch endpoints, testing/troubleshooting | W4 |
| Progressive rollout & rollback | W4 Wed–Thu |
| Data drift, performance monitoring, retrain/alert triggers | W5 |
| *Not covered here → W6:* distributed training, feature store + retrieval spec, Responsible AI | W6 in STUDY_PLAN.md |
