#!/usr/bin/env bash
# Invariants of the RENDERED overlay (what Argo applies), beyond schema
# validity. Each guards a homelab#1935 decision; a change that breaks one
# should be argued in review, not slip through.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(kubectl kustomize overlays 2>/dev/null || kustomize build overlays)
fail() { echo "FAIL: $*"; exit 1; }
doc() { awk -v k="kind: $1" 'BEGIN{RS="\n---\n"} index($0, k) {print}' <<<"$out"; }
# One doc per Job template, by name. Every template gets the common checks;
# a check on the concatenation of all of them would pass on either one.
cron() { awk -v n="  name: $1" 'BEGIN{RS="\n---\n"} /(^|\n)kind: CronJob\n/ && index($0, "\n" n "\n") {print}' <<<"$out"; }
# The resources.limits block of the (single) container, up to the next key at its indent.
limits() { awk '/^ *limits:$/{f=1; i=index($0,"l"); next} f{ if (index($0,$1)<=i) exit; print }' <<<"$1"; }
names=$(awk 'BEGIN{RS="\n---\n"} /(^|\n)kind: CronJob\n/ {if (match($0, /\n  name: [a-z0-9-]+\n/)) print substr($0, RSTART+9, RLENGTH-10)}' <<<"$out")
[ "$(sort <<<"$names" | tr '\n' ' ')" = "blender-render cad-replay freecad-run freecad-sweep " ] \
  || fail "templates must be exactly blender-render, cad-replay, freecad-run and freecad-sweep (got: $(tr '\n' ' ' <<<"$names")); add the new one's checks below"

# Per container: cad-replay has an init container in another image, and each
# runner must report its own (ctr prints one container's block, by name).
ctr() { awk -v want="$2" '
  function flush() { if (hit) printf "%s", item; item = ""; hit = 0 }
  /^ *(containers|initContainers):$/ { flush(); sec = 1; ind = index($0, $1); next }
  sec && /[^ ]/ {
    col = index($0, $1)
    if (col < ind || (col == ind && $0 !~ /^ *- /)) { flush(); sec = 0; next }
    if (col == ind) flush()
    if ((col == ind && $0 ~ ("^ *- name: " want "$")) || (col == ind + 2 && $0 ~ ("^ *name: " want "$"))) hit = 1
    item = item $0 "\n"; next }
  END { flush() }' <<<"$1"; }
common() {
  local t=$1 cj; cj=$(cron "$1")
  [ -n "$cj" ] || fail "$t: template missing"
  # The template must never run by itself.
  grep -q '^  suspend: true$' <<<"$cj" || fail "$t: CronJob must be suspend: true (it is a template)"
  grep -q "schedule: 0 0 31 2 \*" <<<"$cj" || fail "$t: schedule must be the never-firing Feb 31"
  grep -q 'backoffLimit: 0' <<<"$cj" || fail "$t: backoffLimit must be 0: a refusal must not be retried"
  grep -q 'ttlSecondsAfterFinished:' <<<"$cj" || fail "$t: ttlSecondsAfterFinished required"
  # Two deadlines (gpu-batch#52). The POD's (jobTemplate.spec.template.spec,
  # indent 10) is the run limit: the kubelet counts it from the pod's
  # startTime, so time spent Pending does not use it up. The JOB's
  # (jobTemplate.spec, indent 6) counts from Job creation, Pending included:
  # it is run + the wait bound. The writers (homelab bin/gpu-batch-submit.py,
  # n8n-nodes-k8s createJobFromCronJob) read the wait bound as Job - pod, so
  # it lives only here.
  local dl pdl env_dl
  dl=$(sed -n 's/^      activeDeadlineSeconds: \([0-9]*\)$/\1/p' <<<"$cj")
  pdl=$(sed -n 's/^          activeDeadlineSeconds: \([0-9]*\)$/\1/p' <<<"$cj")
  [ -n "$dl" ] || fail "$t: Job activeDeadlineSeconds required (the batch-trigger VAP refuses a Job without one)"
  [ -n "$pdl" ] || fail "$t: pod activeDeadlineSeconds required: it is the run limit, which Pending time must not use up (gpu-batch#52)"
  [ "$((dl - pdl))" = 7200 ] \
    || fail "$t: Job deadline ($dl) must be the pod's ($pdl) + 7200 s: the wait bound in Pending, 2 h (gpu-batch#52, user 2026-11-20)"
  # The MAIN container's (run): its runner reports the pod's result. An init
  # container's runner (cad-replay) must stop earlier; checked below.
  env_dl=$(grep -A1 'name: GPU_BATCH_DEADLINE_S' <<<"$(ctr "$cj" run)" | sed -n 's/.*value: "\([0-9]*\)"/\1/p')
  [ "$pdl" = "$env_dl" ] || fail "$t: GPU_BATCH_DEADLINE_S ($env_dl) must equal the pod's activeDeadlineSeconds ($pdl): the runner reports a timeout only if it knows the real deadline"
  limits "$cj" | grep -q 'memory:' || fail "$t: memory limit required"
  limits "$cj" | grep -q 'cpu:' && fail "$t: no cpu limit (D-022)"
  # The guard and the completion channel are wired.
  for v in MOONRAKER_URL OBICO_PG_SECRET GPU_BATCH_NOTIFY_URL; do
    grep -q "name: $v" <<<"$cj" || fail "$t: $v must be set on the template"
  done
  grep -q 'istio.io/dataplane-mode: none' <<<"$cj" \
    || fail "$t: Job pods must be off the ambient mesh: ztunnel turns a powered-off printer into a connection RESET, which the guard (correctly) reads as reachable/unknown and refuses"
  grep -q 'claimName: gpu-batch-work' <<<"$cj" || fail "$t: the work volume must be mounted"
  grep -q 'runAsUser: 1000' <<<"$cj" || fail "$t: uid 1000 = the laptop user that writes the job dirs"
  grep -q "image: harbor.sirddail.net/ai/gpu-batch-" <<<"$cj" || fail "$t: image must be a gpu-batch-* Harbor image (the trigger VAP allows only those)"
}
common blender-render
common freecad-sweep
common freecad-run
common cad-replay

# Each runner proves to n8n who it is with a projected ServiceAccount token
# (homelab#2767): only for n8n's audience, 10 minutes, at the path the env names.
notify_token() {
  local t=$1 cj c vol; cj=$(cron "$1"); shift
  vol=$(sed -n '/^          volumes:$/,$p' <<<"$cj" | grep -A8 'name: notify-token' || true)
  [ -n "$vol" ] || vol=$(sed -n '/^          volumes:$/,$p' <<<"$cj" | grep -B8 'name: notify-token' || true)
  grep -q 'audience: n8n-gpu-batch-complete$' <<<"$vol" || fail "$t: the notify-token volume must have the audience n8n-gpu-batch-complete"
  grep -q 'expirationSeconds: 600$' <<<"$vol" || fail "$t: the notify token must expire in 600 s"
  for c in "$@"; do
    c=$(ctr "$cj" "$c")
    grep -A1 'name: GPU_BATCH_NOTIFY_TOKEN_FILE$' <<<"$c" | grep -q 'value: /var/run/secrets/n8n-gpu-batch-complete/token$' \
      || fail "$t: every runner needs GPU_BATCH_NOTIFY_TOKEN_FILE"
    grep -A2 'mountPath: /var/run/secrets/n8n-gpu-batch-complete$' <<<"$c" | grep -q 'name: notify-token$' \
      || fail "$t: every runner must mount notify-token where GPU_BATCH_NOTIFY_TOKEN_FILE points"
  done
}
notify_token blender-render run
notify_token freecad-sweep run
notify_token freecad-run run
notify_token cad-replay run freecad

# The runner records its image in status.json from GPU_BATCH_IMAGE, and a pod
# cannot read its own image (the Downward API has no image fieldRef). n8n's
# "Create Job from CronJob" copies the jobTemplate as-is, so the value must be
# IN the template, equal to the image Argo applies, tag included (gpu-batch#16).
image_env() {
  local t=$1 c=${2:-run} cj img env_img; cj=$(ctr "$(cron "$1")" "${2:-run}")
  img=$(sed -n 's/^ *image: //p' <<<"$cj")
  env_img=$(grep -A1 'name: GPU_BATCH_IMAGE$' <<<"$cj" | sed -n 's/^ *value: //p' || true)
  [ -n "$img" ] || fail "$t/$c: no container image rendered"
  [[ "$img" == *:* ]] || fail "$t/$c: image $img has no tag: the overlay's images: entry did not apply"
  [ "$env_img" = "$img" ] \
    || fail "$t/$c: GPU_BATCH_IMAGE (${env_img:-unset}) must equal the container image ($img); see overlays/ replacements"
}
image_env blender-render
image_env freecad-sweep
image_env freecad-run
image_env cad-replay run
image_env cad-replay freecad
# And it follows a tag bump (the docker-release bot edits only newTag lines):
# replacements must run on the tag the images: transformer set, not before it.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp -r base cluster overlays "$tmp"/
sed -i 's/^  newTag: .*/  newTag: 9.9.9-render-test/' "$tmp/overlays/kustomization.yaml"
bumped=$(kubectl kustomize "$tmp/overlays" 2>/dev/null || kustomize build "$tmp/overlays")
for tc in blender-render/run freecad-sweep/run freecad-run/run cad-replay/run cad-replay/freecad; do
  grep -A1 'name: GPU_BATCH_IMAGE$' <<<"$(ctr "$(out=$bumped cron "${tc%/*}")" "${tc#*/}")" \
    | grep -q "value: .*:9.9.9-render-test$" || fail "$tc: GPU_BATCH_IMAGE did not follow a newTag bump"
done

# Blender: the GTX 970 (homelab#1935 AC2).
b=$(cron blender-render)
grep -q 'homelab/role: small-model-gpu' <<<"$b" || fail "blender-render: must select homelab/role=small-model-gpu (the node holding the GTX 970; k8s-node-01 since homelab#2119)"
grep -q 'kubernetes.io/hostname' <<<"$b" && fail "blender-render: must not pin a hostname; the GPU moves with the label (homelab#2119)"
grep -A3 'requests:' <<<"$b" | grep -q 'cpu: 500m' || fail "blender-render: cpu request must be 500m"
limits "$b" | grep -q 'nvidia.com/gpu: 5' || fail "blender-render: VRAM budget: 5 time-slice units (architecture/gpu-batch-lane.md); change both together"
grep -q 'priorityClassName: gpu-batch' <<<"$b" || fail "blender-render: priorityClassName gpu-batch, so the render can preempt default-priority pods on the one GPU node instead of staying Pending"
grep -q 'GPU_BATCH_PRINT_GUARD' <<<"$b" && fail "blender-render: never set GPU_BATCH_PRINT_GUARD on the GPU template (the runner ignores it there anyway)"

# FreeCAD: CPU-only on max-01 (homelab#1974).
f=$(cron freecad-sweep)
grep -q 'kubernetes.io/hostname: k8s-node-max-01' <<<"$f" || fail "freecad-sweep: must pin to k8s-node-max-01 (node-03 cannot fit 10 workers)"
grep -A3 'tolerations:' <<<"$f" | grep -q 'key: ollama' || fail "freecad-sweep: must tolerate max-01's ollama taint"
grep -q 'nvidia.com/gpu' <<<"$f" && fail "freecad-sweep: CPU-only; a GPU would also re-enable the print guard"
grep -A1 'name: GPU_BATCH_PRINT_GUARD' <<<"$f" | grep -q 'value: "off"' || fail "freecad-sweep: GPU_BATCH_PRINT_GUARD must be \"off\" (no GPU to protect)"
grep -A3 'requests:' <<<"$f" | grep -q 'memory: 26Gi' || fail "freecad-sweep: memory request 26Gi (homelab#2267: workers are sized to fill the limit)"
limits "$f" | grep -q 'memory: 30Gi' || fail "freecad-sweep: memory limit 30Gi (10 sweep workers at 2800 MB; lite-35 OOMKilled at 12Gi with 10)"

# FreeCAD one-off scripts (homelab#2012): same node and guard as the sweep,
# but a SMALL default request. bin/gpu-batch-submit.py freecad sets each
# Job's memory (--memory) and cpu (--cpu); the template's numbers are only the
# default, so several runs fit on max-01 at once.
r=$(cron freecad-run)
grep -q 'kubernetes.io/hostname: k8s-node-max-01' <<<"$r" || fail "freecad-run: must pin to k8s-node-max-01, as freecad-sweep"
grep -A3 'tolerations:' <<<"$r" | grep -q 'key: ollama' || fail "freecad-run: must tolerate max-01's ollama taint"
grep -q 'nvidia.com/gpu' <<<"$r" && fail "freecad-run: CPU-only; a GPU would also re-enable the print guard"
grep -A1 'name: GPU_BATCH_PRINT_GUARD' <<<"$r" | grep -q 'value: "off"' || fail "freecad-run: GPU_BATCH_PRINT_GUARD must be \"off\" (no GPU to protect)"
grep -q 'image: harbor.sirddail.net/ai/gpu-batch-freecad:' <<<"$r" || fail "freecad-run: image must be gpu-batch-freecad"
grep -A3 'requests:' <<<"$r" | grep -q 'memory: 8Gi' || fail "freecad-run: default memory request 8Gi (homelab#2012: small, so 3+ fit on max-01)"
limits "$r" | grep -q 'memory: 8Gi' || fail "freecad-run: default memory limit 8Gi = the request (the submitter sets both from --memory)"
grep -A3 'requests:' <<<"$r" | grep -q 'cpu: "4"' || fail "freecad-run: default cpu request 4"

# cad-replay (homelab#2815): one replayed FreeCAD part script, then an Orca
# slice of the STLs it wrote, in ONE Job on max-01. FreeCAD and Orca are two
# images, so the FreeCAD runner is an init container and the Orca runner the
# main one. The init container must always exit 0: the main runner reads its
# status.json and writes the Job's one result, failure included.
c=$(cron cad-replay)
cr=$(ctr "$c" run); ci=$(ctr "$c" freecad)
grep -q 'kubernetes.io/hostname: k8s-node-max-01' <<<"$c" || fail "cad-replay: must pin to k8s-node-max-01, as freecad-run"
grep -A3 'tolerations:' <<<"$c" | grep -q 'key: ollama' || fail "cad-replay: must tolerate max-01's ollama taint"
grep -q 'nvidia.com/gpu' <<<"$c" && fail "cad-replay: CPU-only"
grep -q 'image: harbor.sirddail.net/ai/gpu-batch-orcaslicer:' <<<"$cr" || fail "cad-replay: the main container (run) must be gpu-batch-orcaslicer"
grep -q 'image: harbor.sirddail.net/ai/gpu-batch-freecad:' <<<"$ci" || fail "cad-replay: the init container (freecad) must be gpu-batch-freecad"
grep -q 'initContainers:' <<<"$c" || fail "cad-replay: freecad must be an INIT container: it has to finish before the slice starts"
tr -d '\n' <<<"$ci" | grep -q 'command:.*- /bin/sh.*- -c' || fail "cad-replay: the init container must run the runner under /bin/sh -c"
grep -q 'gpu_batch.runner "\$0" || true' <<<"$ci" \
  || fail "cad-replay: the init container must exit 0 whatever the FreeCAD runner says, so the main runner reports it"
grep -q '/work/TEMPLATE/freecad/spec.json' <<<"$ci" || fail "cad-replay: the init container's spec placeholder must be /work/TEMPLATE/freecad/spec.json"
grep -q '/work/TEMPLATE/spec.json' <<<"$cr" || fail "cad-replay: the main container's spec placeholder must be /work/TEMPLATE/spec.json"
for x in "$cr" "$ci"; do
  limits "$x" | grep -q 'memory:' || fail "cad-replay: every container needs a memory limit"
  limits "$x" | grep -q 'cpu:' && fail "cad-replay: no cpu limit (D-022)"
  grep -A1 'name: GPU_BATCH_PRINT_GUARD' <<<"$x" | grep -q 'value: "off"' || fail "cad-replay: GPU_BATCH_PRINT_GUARD must be \"off\" in both containers"
  grep -q 'name: GPU_BATCH_NOTIFY_URL' <<<"$x" || fail "cad-replay: both runners need GPU_BATCH_NOTIFY_URL (without it the runner exits as unreported)"
  # vt350 at the pinned commit, read-only, at /vt350: the submitter sets subPath to <job>/vt350.
  grep -B1 -A3 'mountPath: /vt350' <<<"$x" | grep -q 'readOnly: true' || fail "cad-replay: /vt350 must be mounted read-only in both containers"
done
grep -A3 'requests:' <<<"$ci" | grep -q 'memory: 8Gi' || fail "cad-replay: freecad default memory 8Gi, as freecad-run (the submitter's --memory sets it)"
pdl=$(sed -n 's/^          activeDeadlineSeconds: \([0-9]*\)$/\1/p' <<<"$c")
idl=$(grep -A1 'name: GPU_BATCH_DEADLINE_S' <<<"$ci" | sed -n 's/.*value: "\([0-9]*\)"/\1/p')
[ -n "$idl" ] && [ "$idl" -lt "$pdl" ] || fail "cad-replay: the freecad runner's deadline ($idl) must be under the pod's ($pdl), or the slice never gets to report"

# The work volume is the share the laptop mounts.
pv=$(doc PersistentVolume)
grep -q 'path: /mnt/pool/media/gpu-batch' <<<"$pv" || fail "PV must point at /mnt/pool/media/gpu-batch"
grep -q -- '- soft' <<<"$pv" || fail "NFS must be soft-mounted: hard hangs unkillably in a scrub stall and nothing reports"

grep -q '^kind: Secret$' <<<"$out" && fail "a literal Secret is rendered; use InfisicalSecret"

# n8n's batch trigger (homelab#1961 AC2). Exact-kind match: `kind: Role`
# is also a substring of RoleBinding docs and their roleRef.
kdoc() { awk -v k="$1" 'BEGIN{RS="\n---\n"} $0 ~ ("(^|\n)kind: " k "\n") {print}' <<<"$out"; }
# One doc of a kind BY NAME: two Roles live here since gpu-batch#33, and a check
# on both concatenated would pass on either one.
kname() { awk -v k="$1" -v n="  name: $2" 'BEGIN{RS="\n---\n"} $0 ~ ("(^|\n)kind: " k "\n") && index($0, "\n" n "\n") {print}' <<<"$out"; }
role=$(kname Role n8n-batch-trigger)
[ -n "$role" ] || fail "Role n8n-batch-trigger missing"
rules=$(sed -n '/^rules:/,$p' <<<"$role" | tr -d ' \n')
want='rules:-apiGroups:-batchresources:-cronjobsverbs:-get-apiGroups:-batchresources:-jobsverbs:-create-get-apiGroups:-""resources:-podsverbs:-list-apiGroups:-""resources:-pods/logverbs:-get'
[ "$rules" = "$want" ] || fail "n8n-batch-trigger Role must be exactly: get cronjobs; create,get jobs; list pods; get pods/log (got: $rules)"
rb=$(kname RoleBinding n8n-batch-trigger)
grep -q 'name: n8n-batch-trigger' <<<"$rb" && grep -q 'namespace: n8n-workflow' <<<"$rb" \
  || fail "RoleBinding must bind the SA n8n-workflow/n8n-batch-trigger"

# The watchdog (gpu-batch#33): REPORTS, never cancels. Read-only, exactly this.
wrole=$(kname Role gpu-batch-watchdog)
[ -n "$wrole" ] || fail "Role gpu-batch-watchdog missing (base/watchdog-rbac.yaml)"
wrules=$(sed -n '/^rules:/,$p' <<<"$wrole" | tr -d ' \n')
wwant='rules:-apiGroups:-batchresources:-jobsverbs:-get-list-apiGroups:-""resources:-podsverbs:-get-list-apiGroups:-""resources:-eventsverbs:-list'
[ "$wrules" = "$wwant" ] || fail "gpu-batch-watchdog Role must be exactly: get,list jobs; get,list pods; list events, read-only, never delete/patch (got: $wrules)"
wsub=$(sed -n '/^subjects:/,$p' <<<"$(kname RoleBinding gpu-batch-watchdog)" | tr -d ' \n')
[ "$wsub" = "subjects:-kind:ServiceAccountname:gpu-batch-watchdognamespace:gpu-batch" ] \
  || fail "RoleBinding gpu-batch-watchdog must bind the SA gpu-batch/gpu-batch-watchdog"
[ -n "$(kname ServiceAccount gpu-batch-watchdog)" ] || fail "ServiceAccount gpu-batch-watchdog missing"

# The lane canary (homelab#2012): a daily CronJob, deployed from cluster-ops,
# that submits two freecad-run Jobs and reads how they ended. Exactly this.
crole=$(kname Role gpu-batch-canary)
[ -n "$crole" ] || fail "Role gpu-batch-canary missing (base/canary-rbac.yaml)"
crules=$(sed -n '/^rules:/,$p' <<<"$crole" | tr -d ' \n')
cwant='rules:-apiGroups:-batchresourceNames:-freecad-runresources:-cronjobsverbs:-get-apiGroups:-batchresources:-jobsverbs:-create-get-list-apiGroups:-""resources:-podsverbs:-get-list-apiGroups:-""resources:-eventsverbs:-list'
[ "$crules" = "$cwant" ] || fail "gpu-batch-canary Role must be exactly: get cronjob freecad-run; create,get,list jobs; get,list pods; list events; no delete (got: $crules)"
csub=$(sed -n '/^subjects:/,$p' <<<"$(kname RoleBinding gpu-batch-canary)" | tr -d ' \n')
[ "$csub" = "subjects:-kind:ServiceAccountname:gpu-batch-canarynamespace:gpu-batch" ] \
  || fail "RoleBinding gpu-batch-canary must bind the SA gpu-batch/gpu-batch-canary"
[ -n "$(kname ServiceAccount gpu-batch-canary)" ] || fail "ServiceAccount gpu-batch-canary missing"

vap=$(kdoc ValidatingAdmissionPolicy)
grep -q 'failurePolicy: Fail' <<<"$vap" || fail "the job guard is a safety gate: failurePolicy must be Fail"
# kustomize reflows long expressions: match on the policy with whitespace collapsed.
vap1=$(tr '\n' ' ' <<<"$vap" | tr -s ' ')
grep -q "request.userInfo.username in \['system:serviceaccount:n8n-workflow:n8n-batch-trigger', 'system:serviceaccount:gpu-batch:gpu-batch-canary'\]" <<<"$vap1" \
  || fail "the job guard must match exactly the n8n-batch-trigger and gpu-batch-canary SAs"
# The canary's own bounds (homelab#2012): freecad-run Jobs only, each container
# with a memory limit of at most 2Gi, so its create-jobs grant cannot start a
# big or arbitrary Job.
grep -q "annotations\['gpu-batch.homelab/template'\] == 'freecad-run'" <<<"$vap1" \
  || fail "the job guard must hold gpu-batch-canary to freecad-run Jobs"
grep -q "quantity(c.resources.limits.memory).compareTo(quantity('2Gi')) <= 0" <<<"$vap1" \
  || fail "the job guard must cap gpu-batch-canary Jobs at a 2Gi memory limit"
grep -q '^  namespace:' <<<"$vap" && fail "the VAP is cluster-scoped: no metadata.namespace (keep it out of base/)"
vapb=$(kdoc ValidatingAdmissionPolicyBinding)
grep -q -- '- Deny' <<<"$vapb" || fail "the job guard binding must Deny, not just Warn/Audit"

pc=$(kdoc PriorityClass)
grep -q 'name: gpu-batch' <<<"$pc" || fail "PriorityClass gpu-batch must be rendered (cluster/priorityclass.yaml)"
grep -q 'globalDefault: false' <<<"$pc" || fail "PriorityClass gpu-batch must not be the global default"
grep -q '^  namespace:' <<<"$pc" && fail "PriorityClass is cluster-scoped: no metadata.namespace (keep it out of base/)"

ns=$(kdoc Namespace)
grep -q 'pod-security.kubernetes.io/enforce: restricted' <<<"$ns" || fail "gpu-batch must enforce Pod Security restricted"
echo "RENDER-INVARIANTS-OK"
