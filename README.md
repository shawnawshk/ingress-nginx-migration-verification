# PoC: Envoy Gateway — ingress-nginx Migration Alternative

This PoC demonstrates Envoy Gateway v1.7.1 as an alternative to ingress-nginx on EKS,
covering the same two use cases explored with AWS Load Balancer Controller but with **full feature parity** —
including the gaps AWS LBC cannot fill.

## Architecture

```
Client → AWS NLB → Envoy Proxy pods (Deployment) → HTTPRoute rules → echoserver
              ↑
     EnvoyProxy CRD (NLB annotations via AWS LBC)
```

Envoy Gateway manages a fleet of Envoy proxy pods and creates a `LoadBalancer` Service.
On EKS, AWS LBC picks up the NLB annotations from `EnvoyProxy.spec.provider.kubernetes.envoyService.annotations`
and provisions an **internal** NLB with IP target type (VPC-only, not exposed to the internet).

## Files

| File | Purpose |
|------|---------|
| `00-namespace.yaml` | Namespace `poc-envoy-gw` |
| `01-envoyproxy-config.yaml` | `EnvoyProxy` CRD — NLB annotations (lives in `envoy-gateway-system`) |
| `02-gatewayclass.yaml` | `GatewayClass` with Envoy Gateway controller + EnvoyProxy ref |
| `03-gateway.yaml` | Provisions NLB via Envoy proxy, HTTP:80 listener |
| `04-echo-deployment.yaml` | Echo server (reflects request path + headers as JSON) |
| `05-uc1-regex-rewrite.yaml` | Use Case 1: Regex URL rewrite via `HTTPRouteFilter` CRD |
| `06-uc2-headers.yaml` | Use Case 2: Full request + response header manipulation |

## Install

### 1. Install Envoy Gateway controller (one-time)

**Fresh cluster** (no Gateway API CRDs installed yet):
```bash
helm install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.7.1 \
  --namespace envoy-gateway-system \
  --create-namespace
```

**Existing cluster with Gateway API CRDs already installed** (e.g. alongside AWS LBC):

Helm bundles Gateway API CRDs v1.3.0. If your cluster already has a newer version, skip
the bundled CRDs to avoid conflicts and apply the Envoy-specific CRDs separately:
```bash
# Skip bundled CRDs to avoid conflicts with existing Gateway API CRDs
helm install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.7.1 \
  --namespace envoy-gateway-system \
  --create-namespace \
  --skip-crds

# Apply Envoy-specific CRDs (EnvoyProxy, HTTPRouteFilter, etc.) via server-side apply
curl -sL https://github.com/envoyproxy/gateway/releases/download/v1.7.1/install.yaml \
  | grep -A999 'kind: CustomResourceDefinition' \
  | grep -B999 'gateway.envoyproxy.io' \
  | kubectl apply --server-side --force-conflicts -f -
```

### 2. Apply manifests
```bash
kubectl apply -f 00-namespace.yaml
kubectl apply -f 01-envoyproxy-config.yaml
kubectl apply -f 02-gatewayclass.yaml
kubectl apply -f 03-gateway.yaml
kubectl apply -f 04-echo-deployment.yaml
kubectl apply -f 05-uc1-regex-rewrite.yaml
kubectl apply -f 06-uc2-headers.yaml
```

### 3. Verify
```bash
# Check gateway is programmed and has an address
kubectl get gateway poc-eg-gateway -n poc-envoy-gw

# Run the full test suite
bash test.sh
```

---

## Use Case 1: Regex URL Rewrite

### ingress-nginx (before)
```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  annotations:
    nginx.ingress.kubernetes.io/rewrite-target: /$2
    nginx.ingress.kubernetes.io/use-regex: "true"
spec:
  rules:
    - http:
        paths:
          - path: /api/activity(/|$)(.*)
            pathType: ImplementationSpecific
            backend:
              service:
                name: backend
                port:
                  number: 80
```

The `rewrite-target: /$2` captures group 2 from the path regex and forwards only that suffix.

### nginx.conf equivalent
```nginx
location ~ ^/api/activity(/|$)(.*) {
    rewrite ^/api/activity(/|$)(.*) /$2 break;
    proxy_pass http://backend;
}
```

### Envoy Gateway (after)
One `HTTPRouteFilter` CRD with RE2 regex — **one rule vs two workaround rules** in AWS LBC PoC.

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: HTTPRouteFilter
spec:
  urlRewrite:
    path:
      type: ReplaceRegexMatch
      replaceRegexMatch:
        pattern: '^/api/activity/?(.*)$'
        substitution: '/\1'
```

Referenced from HTTPRoute via `type: ExtensionRef`.

### Verify
```bash
NLB=$(kubectl get gateway poc-eg-gateway -n poc-envoy-gw -o jsonpath='{.status.addresses[0].value}')

curl http://$NLB/api/activity           | jq .path   # → "/"
curl http://$NLB/api/activity/          | jq .path   # → "/"
curl http://$NLB/api/activity/users     | jq .path   # → "/users"
curl http://$NLB/api/activity/users/123 | jq .path   # → "/users/123"
curl http://$NLB/other                  | jq .path   # → "/other"  (no rewrite)
```

---

## Use Case 2: Header Manipulation

### ingress-nginx (before)

**Request headers** — via a ConfigMap referenced by `proxy-set-headers` annotation:
```yaml
# ConfigMap defining headers to inject into upstream requests
apiVersion: v1
kind: ConfigMap
metadata:
  name: custom-request-headers
  namespace: ingress-nginx
data:
  X-Real-IP: "$remote_addr"
  X-Custom-Tenant: "poc-tenant"
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  annotations:
    nginx.ingress.kubernetes.io/proxy-set-headers: "ingress-nginx/custom-request-headers"
spec:
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: backend
                port:
                  number: 80
```

**Response headers** — via a ConfigMap referenced by `configuration-snippet` or `response-set-headers` annotation (requires `allow-snippet-annotations: true`):
```yaml
# ConfigMap defining headers to append to responses
apiVersion: v1
kind: ConfigMap
metadata:
  name: custom-response-headers
  namespace: ingress-nginx
data:
  X-Frame-Options: "SAMEORIGIN"
  X-Content-Type-Options: "nosniff"
  X-Custom-Response: "envoy-gw-poc"
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  annotations:
    nginx.ingress.kubernetes.io/response-set-headers: "ingress-nginx/custom-response-headers"
    # Or via snippet for more control (e.g. removing headers):
    nginx.ingress.kubernetes.io/configuration-snippet: |
      more_clear_headers "Server";
      add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
spec:
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: backend
                port:
                  number: 80
```

### nginx.conf equivalent
```nginx
proxy_set_header  X-Real-IP         $remote_addr;
proxy_set_header  X-Custom-Tenant   "poc-tenant";
add_header        X-Frame-Options   SAMEORIGIN always;
add_header        X-Content-Type-Options nosniff always;
add_header        X-Custom-Response "envoy-gw-poc" always;
more_clear_headers Server;
```

### Envoy Gateway (after)
Standard `RequestHeaderModifier` and `ResponseHeaderModifier` filters, with full support for
**arbitrary headers** and **Envoy format strings** for dynamic values from request metadata.

```yaml
filters:
- type: RequestHeaderModifier
  requestHeaderModifier:
    set:
    - name: X-Real-IP
      value: "%REQ(X-Forwarded-For)%"  # dynamic — NOT possible with AWS LBC
    add:
    - name: X-Custom-Tenant
      value: "poc-tenant"
- type: ResponseHeaderModifier
  responseHeaderModifier:
    set:
    - name: X-Frame-Options
      value: "SAMEORIGIN"
    - name: X-Custom-Response          # arbitrary — NOT possible with AWS LBC
      value: "envoy-gw-poc"
    remove:
    - Server
```

### Verify
```bash
NLB=$(kubectl get gateway poc-eg-gateway -n poc-envoy-gw -o jsonpath='{.status.addresses[0].value}')

# Request headers injected to backend (visible in echo response)
curl http://$NLB/api | jq '.headers["X-Custom-Tenant"]'   # → "poc-tenant"
curl http://$NLB/api | jq '.headers["X-Real-Ip"]'         # → client IP (from X-Forwarded-For)

# Response headers returned to client
curl -I http://$NLB/api | grep -E "x-frame-options|x-content-type|x-custom-response|server"
# x-frame-options: SAMEORIGIN
# x-content-type-options: nosniff
# x-custom-response: envoy-gw-poc
# (server header absent)

# Header-based routing
curl http://$NLB/api/v2 -H "X-API-Version: v2" | jq .path   # → "/api/v2" (matched v2 rule)
curl http://$NLB/api/v2                         | jq .path   # → "/api/v2" (falls to catch-all)
```

---

## Comparison: AWS LBC PoC vs Envoy Gateway PoC

| Feature | AWS Load Balancer Controller | Envoy Gateway (this repo) |
|---------|-----------------|----------------------------|
| Prefix rewrite | ✅ 2-rule workaround | ✅ 1 rule |
| **Regex rewrite** | ❌ Not supported | ✅ Full RE2 via `HTTPRouteFilter` |
| **Arbitrary request headers** | ❌ Not supported | ✅ Any header + dynamic format strings |
| **Arbitrary response headers** | ❌ Fixed set of ~11 | ✅ Any header |
| Security/CORS response headers | ✅ Via `LoadBalancerConfiguration` | ✅ Via `ResponseHeaderModifier` |
| Header-based routing | ✅ | ✅ |
| Edge LB provisioned | ALB | NLB |
| Controller namespace | `kube-system` (shared with LBC) | `envoy-gateway-system` (dedicated) |
