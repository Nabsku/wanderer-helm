#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
chart="$root/charts/wanderer"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

pb_key=$(printf '%032d' 0)
meili_key=$(printf '%048d' 0)

helm lint --strict "$chart" -f "$root/examples/values-minimal.yaml"
helm lint --strict "$chart" -f "$root/examples/values-production.yaml"

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-minimal.yaml" \
  --set "secret.pocketbaseEncryptionKey=$pb_key" \
  --set "secret.meiliMasterKey=$meili_key" > "$out/minimal.yaml"
python3 "$root/tests/assert_render.py" "$out/minimal.yaml" --mode minimal

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-production.yaml" > "$out/production.yaml"
python3 "$root/tests/assert_render.py" "$out/production.yaml" --mode production

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-networkpolicy.yaml" \
  --set "secret.pocketbaseEncryptionKey=$pb_key" \
  --set "secret.meiliMasterKey=$meili_key" > "$out/network.yaml"
python3 "$root/tests/assert_render.py" "$out/network.yaml" --mode network

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" > "$out/garmin.yaml"
python3 "$root/tests/assert_render.py" "$out/garmin.yaml" --mode garmin

curl_repository=registry.example.invalid/tools/curl
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-minimal.yaml" \
  --set-string tools.curl.image.repository="$curl_repository" \
  --set-string tools.curl.image.tag=8.18.0-mirror \
  --set tools.curl.image.pullPolicy=Always > "$out/curl-tag.yaml"
python3 "$root/tests/assert_render.py" "$out/curl-tag.yaml" --mode minimal \
  --curl-image "$curl_repository:8.18.0-mirror" --curl-pull-policy Always

# The Garmin example renders every workload and helper. Pin all their default
# tags with a synthetic digest; no image is fetched.
image_digest="sha256:$(printf '%064d' 0)"
image_pins=()
for image in web.image database.image search.image garminSync.image tools.curl.image; do
  image_pins+=(--set-string "$image.digest=$image_digest")
done
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  "${image_pins[@]}" > "$out/garmin-pinned.yaml"
python3 - "$root/tests" "$out/garmin.yaml" "$out/garmin-pinned.yaml" "$image_digest" <<'PY'
import re
import sys
sys.path.insert(0, sys.argv[1])
from assert_render import load

def images(path):
    for doc in load(path):
        if doc["kind"] in ("Deployment", "StatefulSet"):
            pod = doc["spec"]["template"]["spec"]
        elif doc["kind"] == "CronJob":
            pod = doc["spec"]["jobTemplate"]["spec"]["template"]["spec"]
        elif doc["kind"] == "Pod":
            pod = doc["spec"]
        else:
            continue
        for field in ("initContainers", "containers"):
            for container in pod.get(field, []):
                yield container["image"]

tagged = list(images(sys.argv[2]))
assert len(tagged) == 7, tagged
assert all(re.fullmatch(r"[^@\s]+:[^/:@\s]+", image) for image in tagged), tagged
expected = [f"{image}@{sys.argv[4]}" for image in tagged]
actual = list(images(sys.argv[3]))
assert actual == expected, f"expected {expected}, got {actual}"
PY

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-minimal.yaml" \
  --set-string tools.curl.image.repository="$curl_repository" \
  --set-string tools.curl.image.tag= \
  --set-string tools.curl.image.digest="$image_digest" \
  --set tools.curl.image.pullPolicy=Never > "$out/curl-digest.yaml"
python3 "$root/tests/assert_render.py" "$out/curl-digest.yaml" --mode minimal \
  --curl-image "$curl_repository@$image_digest" --curl-pull-policy Never

if helm lint "$chart" >/dev/null 2>&1; then
  echo "expected default values to fail because web.origin and publicPocketbaseURL are required" >&2
  exit 1
fi

if helm lint "$chart" -f "$root/examples/values-minimal.yaml" --set secret.pocketbaseEncryptionKey=short >/dev/null 2>&1; then
  echo "expected a short PocketBase key to fail schema validation" >&2
  exit 1
fi

if helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set garminSync.wanderer.existingSecret= >/dev/null 2>&1; then
  echo "expected Garmin sync to require a Wanderer API-token Secret" >&2
  exit 1
fi

if helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set garminSync.sources.garminConnect.enabled=false \
  --set garminSync.sources.officialExport.enabled=false >/dev/null 2>&1; then
  echo "expected Garmin sync to require at least one source" >&2
  exit 1
fi

if helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set networkPolicy.enabled=true >/dev/null 2>&1; then
  echo "expected Garmin NetworkPolicy egress to be explicit" >&2
  exit 1
fi

if helm lint "$chart" -f "$root/examples/values-garmin-sync.yaml" \
  --set garminSync.wanderer.url=not-a-url >/dev/null 2>&1; then
  echo "expected Garmin sync URL schema validation to reject malformed URLs" >&2
  exit 1
fi

if helm lint "$chart" -f "$root/examples/values-minimal.yaml" \
  --set secret.pocketbaseProxySecret=short >"$out/short-proxy.log" 2>&1; then
  echo "expected a short proxy secret to fail schema validation" >&2
  exit 1
fi
grep -q pocketbaseProxySecret "$out/short-proxy.log"

if helm lint "$chart" -f "$root/examples/values-minimal.yaml" \
  --set-string tools.curl.image.digest=sha256:invalid >"$out/curl-digest.log" 2>&1; then
  echo "expected an invalid curl image digest to fail schema validation" >&2
  exit 1
fi
grep -q tools.curl.image.digest "$out/curl-digest.log"

if helm lint "$chart" -f "$root/examples/values-minimal.yaml" \
  --set-string tools.curl.image.tag= >"$out/curl-tag.log" 2>&1; then
  echo "expected a curl image without a tag or digest to fail schema validation" >&2
  exit 1
fi
grep -q tools.curl.image.tag "$out/curl-tag.log"

if helm lint "$chart" -f "$root/examples/values-minimal.yaml" \
  --set tools.curl.image.pullPolicy=Sometimes >"$out/curl-policy.log" 2>&1; then
  echo "expected an invalid curl image pull policy to fail schema validation" >&2
  exit 1
fi
grep -q tools.curl.image.pullPolicy "$out/curl-policy.log"

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-minimal.yaml" \
  --set secret.existingSecret=external-secrets \
  --set secret.keys.pocketbaseProxy=custom-proxy > "$out/external.yaml"
python3 - "$out/external.yaml" <<'PY'
import sys
import yaml

docs = list(yaml.safe_load_all(open(sys.argv[1])))
assert not any(doc and doc['kind'] == 'Secret' for doc in docs)
for doc in docs:
    if doc and doc['kind'] in ('Deployment', 'StatefulSet') and doc['metadata']['name'] in ('wanderer-web', 'wanderer-database'):
        env = doc['spec']['template']['spec']['containers'][0]['env']
        proxy = next(entry for entry in env if entry['name'] == 'POCKETBASE_PROXY_SECRET')
        assert proxy['valueFrom']['secretKeyRef'] == {'name': 'external-secrets', 'key': 'custom-proxy'}
PY

# Existing Secrets keep upgrade comparisons deterministic and preserve auth.
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets \
  --set-string 'commonLabels.helm\.sh/chart=preserved-chart-label' > "$out/labels.yaml"
python3 "$root/tests/assert_render.py" "$out/labels.yaml" --mode garmin
cp -R "$chart" "$out/next-chart"
python3 - "$out/next-chart/Chart.yaml" <<'PY'
from pathlib import Path
import sys
import yaml

path = Path(sys.argv[1])
chart = yaml.safe_load(path.read_text())
major, minor, patch = map(int, chart["version"].split("."))
chart["version"] = f"{major}.{minor}.{patch + 1}"
path.write_text(yaml.safe_dump(chart, sort_keys=False))
PY
helm template wanderer "$out/next-chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets \
  --set-string 'commonLabels.helm\.sh/chart=preserved-chart-label' > "$out/next-labels.yaml"

helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets > "$out/search-default.yaml"
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets \
  --set search.replicaCount=0 > "$out/search-maintenance.yaml"
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets \
  --set search.persistence.existingClaim=search-v2 > "$out/search-resume.yaml"
for component in database web; do
  for replicas in 0 1; do
    helm template wanderer "$chart" -n wanderer \
      -f "$root/examples/values-garmin-sync.yaml" \
      --set secret.existingSecret=external-secrets \
      --set "$component.replicaCount=$replicas" > "$out/$component-$replicas.yaml"
  done
done
helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set secret.existingSecret=external-secrets \
  --set web.replicaCount=2 > "$out/web-2.yaml"
python3 - "$root/tests" "$out" <<'PY'
import copy
from pathlib import Path
import sys
sys.path.insert(0, sys.argv[1])
from assert_render import load

out = Path(sys.argv[2])
def resources(name):
    return {(o["kind"], o["metadata"]["name"]): o for o in load(str(out / name))}

assert resources("labels.yaml") == resources("next-labels.yaml"), "retained common labels must prevent unrelated upgrade changes"
baseline = resources("search-default.yaml")
for component, kind in (("database", "StatefulSet"), ("web", "Deployment")):
    key = (kind, f"wanderer-{component}")
    assert baseline[key]["spec"]["replicas"] == 1, f"{component} must default to one replica"
    assert resources(f"{component}-1.yaml") == baseline, f"explicit {component} replica one must preserve defaults"
    expected = copy.deepcopy(baseline)
    expected[key]["spec"]["replicas"] = 0
    assert resources(f"{component}-0.yaml") == expected, f"maintenance must change only {component} replica count and retain PVCs"
expected = copy.deepcopy(baseline)
expected[("Deployment", "wanderer-web")]["spec"]["replicas"] = 2
assert resources("web-2.yaml") == expected, "existing web replica counts above one must remain supported"
expected = copy.deepcopy(baseline)
expected[("StatefulSet", "wanderer-search")]["spec"]["replicas"] = 0
assert resources("search-maintenance.yaml") == expected, "maintenance must change only search replica count and retain its PVC"
expected = copy.deepcopy(baseline)
expected.pop(("PersistentVolumeClaim", "wanderer-search-data"))
volumes = expected[("StatefulSet", "wanderer-search")]["spec"]["template"]["spec"]["volumes"]
next(v for v in volumes if v["name"] == "search-data")["persistentVolumeClaim"]["claimName"] = "search-v2"
assert resources("search-resume.yaml") == expected, "existingClaim must change only the search mount and old chart PVC"
PY
for replicas in -1 2 0.5 false; do
  if helm template wanderer "$chart" -n wanderer \
    -f "$root/examples/values-garmin-sync.yaml" \
    --set "search.replicaCount=$replicas" >/dev/null 2>&1; then
    printf 'expected invalid search replica count to fail: %s\n' "$replicas" >&2
    exit 1
  fi
done
if helm template wanderer "$chart" -n wanderer \
  -f "$root/examples/values-garmin-sync.yaml" \
  --set-string search.replicaCount=0 >/dev/null 2>&1; then
  echo 'expected a string search replica count to fail' >&2
  exit 1
fi

for component in database web; do
  invalid_replicas=(-1 0.5 false)
  if [ "$component" = database ]; then invalid_replicas+=(2); fi
  for replicas in "${invalid_replicas[@]}"; do
    if helm template wanderer "$chart" -n wanderer \
      -f "$root/examples/values-garmin-sync.yaml" \
      --set "$component.replicaCount=$replicas" >"$out/invalid-replicas.log" 2>&1; then
      printf 'expected invalid %s replica count to fail: %s\n' "$component" "$replicas" >&2
      exit 1
    fi
    grep -Eq "$component[./]replicaCount" "$out/invalid-replicas.log"
  done
  if helm template wanderer "$chart" -n wanderer \
    -f "$root/examples/values-garmin-sync.yaml" \
    --set-string "$component.replicaCount=0" >"$out/invalid-replicas.log" 2>&1; then
    printf 'expected a string %s replica count to fail\n' "$component" >&2
    exit 1
  fi
  grep -Eq "$component[./]replicaCount" "$out/invalid-replicas.log"
done

helm package "$chart" --destination "$out"
chart_version=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["version"])' "$chart/Chart.yaml")
package="$out/wanderer-${chart_version}.tgz"
test -f "$package"
printf 'chart package: %s\n' "$package"
