# service-mesh-lab

**Live site:** [https://gerardrecinto.github.io/service-mesh/](https://gerardrecinto.github.io/service-mesh/)

Istio on a local kind cluster, with a tool that checks a traffic spec before it is applied, a small web page for changing canary weights, and Gherkin scenarios that test real traffic.

It is for engineers who run or are learning a service mesh and want to see config changes tested against a cluster, not just linted. It runs one namespace with two echo services, and includes a Jenkinsfile.

## Run it

Needs Docker, kind, kubectl, Python 3.10 or later. The first run downloads `istioctl` 1.24.2 and checks its checksum. About 6 minutes.

```bash
git clone https://github.com/gerardrecinto/service-mesh-lab.git && cd service-mesh-lab
python3 -m venv .venv && .venv/bin/pip install -r requirements.txt
bash scripts/e2e.sh        # ends with: 6 scenarios passed, ALL PASS
```

If kind cannot create the cluster, check `docker info`. The cluster needs about 2 GB of Docker memory; stop other kind clusters first. Remove the lab with `kind delete cluster --name mesh-lab`.

## What the scenarios check

1. A 90/10 spec sends a small share of 200 requests to v2.
2. `meshctl set-weights v1=50 v2=50` and apply moves the real split.
3. Weights that do not add up to 100 are refused and nothing changes.
4. A pod without a sidecar cannot call a service under STRICT mTLS; a pod in the mesh can.
5. A replica that always returns 500 is ejected by outlier detection, and the last 20 responses succeed.
6. Scaling a deployment to 3 replicas, sending 300 requests with no errors, and scaling back.

## The tool

`mesh/traffic.yaml` is the source of truth. `python -m meshctl validate|render|apply|set-weights|ui FILE`.

- Validation rejects weights that do not sum to 100, retries above 5 attempts, bad durations, and unknown mTLS modes.
- `render` prints a DestinationRule (subsets, outlier detection, mutual TLS), a VirtualService (weights, retries) and a PeerAuthentication.
- `ui` serves a one-page form on localhost that validates before it writes the file and applies it.

## Layout

```
meshctl/    spec validation and rendering, CLI, web page
mesh/       sample app, traffic specs, kind config
mesh/rollout/  Rollout, AnalysisTemplate, services and VirtualService for the canary
features/   Gherkin scenarios and steps (behave)
scripts/    e2e.sh, rollout.sh
Jenkinsfile validate, analyze, staging with the scenarios, then promote behind an approval
```

## Progressive delivery with Argo Rollouts

A `VirtualService` only holds the current weights, for example 90/10. It has no schedule and no memory of the last step. Argo Rollouts supplies the steps, Prometheus supplies the verdict, and Istio's Envoy sidecars enforce the split.

```mermaid
flowchart LR
  subgraph cp[Control plane]
    AR[Argo Rollouts controller]
    ID[istiod]
  end
  AR -- "1. patches weights" --> VS[(VirtualService web-r)]
  VS -- "2. watched" --> ID
  ID -- "3. xDS push" --> EC
  subgraph dp[Data plane, namespace shop-rollout]
    C[client pod] --> EC[Envoy sidecar]
    EC -- "90%" --> S[web-stable pods]
    EC -- "10%" --> K[web-canary pods]
    S --- ES[Envoy]
    K --- EK[Envoy]
  end
  EK -- "istio_requests_total" --> P[(Prometheus)]
  P -- "4. success rate query" --> AR
```

The split is decided in the caller's Envoy, per request. No load balancer in the middle changes, and no pod needs a restart to move traffic.

```mermaid
sequenceDiagram
  participant D as Developer
  participant R as Rollout controller
  participant V as VirtualService
  participant P as Prometheus
  D->>R: change the pod template (v1 to v2)
  R->>V: setWeight 10 (stable 90, canary 10)
  loop every 10s, 6 times
    R->>P: canary success rate over 30s
    P-->>R: 0.95 or higher passes, lower counts as a failure
  end
  R->>V: setWeight 50
  R->>V: finish, v2 becomes stable (100 / 0)
  Note over R,V: Second failed measurement: abort, weights back to 100 / 0
```

```mermaid
stateDiagram-v2
  [*] --> Healthy
  Healthy --> Progressing: template changed
  Progressing --> Progressing: step done, analysis passing
  Progressing --> Healthy: last step done
  Progressing --> Degraded: analysis failed, abort to 100/0
  Degraded --> Progressing: new template or retry
```

Run it (about 4 minutes, needs Docker, kind, kubectl; downloads `istioctl` 1.24.2, Argo Rollouts v1.10.2 and the Istio Prometheus add-on):

```bash
bash scripts/rollout.sh    # ends with: ROLLOUT PASS
```

It starts a second kind cluster named `rollout-lab` (remove it with `kind delete cluster --name rollout-lab`), then:

1. Starts steady traffic from a client pod.
2. Ships v2. Mid-rollout the weights read `90 10`, then the rollout finishes at `100 0` with v2 as stable.
3. Ships a build that always returns 500. The AnalysisRun fails, the rollout goes Degraded, and the weights are back at `100 0`.

Things that trip people up, all in `mesh/rollout/rollout.yaml`:

- `stableService` and `canaryService` are required with Istio routing. The controller adds a pod-template-hash to each selector, which is how the two sets of pods stay apart.
- `pause: {duration: 30s}` only waits. It does not look at metrics. The check is the `analysis` block, and `startingStep: 1` starts it after the first weight change.
- The success-rate query reads the destination side (`reporter="destination"`), so it measures what the canary served, not what the client saw.
- Do not hand-edit the weights in `web-r` during a rollout. The controller overwrites them.
- The CRDs are too large for a client-side apply, so the script uses `kubectl apply --server-side`.

## Limits

- The share checks use wide bounds (3 to 20 percent for a 10 percent weight) because 200 requests is a small sample.
- The web page has no authentication and binds to 127.0.0.1 only.
- No Argo CD. The spec lab rolls back by reverting the spec and rerunning. The rollout lab aborts on its own.
- The rollout lab is not in CI yet: it needs a second cluster and takes about 4 minutes. It was run locally and passed.

MIT license.
