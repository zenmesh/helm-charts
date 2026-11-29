#!/usr/bin/env bash
#
# Helm Lint and Render — the ONE check of every chart in this repository.
#
# Purpose: lint every chart and render it the way it is meant to be rendered.
#   Run by CI (.github/workflows/ci.yml) and by the pre-push hook (.githooks/pre-push).
#
# Usage:
#   ./scripts/ci/helm-lint-and-render.sh
#
# What it does:
#   1. builds the dependencies of every chart that declares any (umbrella file://
#      charts, and charts with repository dependencies — adding each declared
#      https repository to helm first, as a fresh machine knows none);
#   2. lints every chart under charts/;
#   3. a chart whose defaults refuse to render — named in is_refusing below, with the
#      message it must print — is checked twice: its defaults MUST refuse with that
#      message (a refusal that stops happening is a check that stopped working), and
#      it MUST render once the refusing feature is switched off by the override named
#      beside it. Every other chart is rendered with its defaults.
#
# Exit codes:
#   0: every chart passes
#   1: one or more charts fail
#
# Optional (off by default):
#   RUN_HELM_EXAMPLE_MATRIX=1   render the example values files, when the repository has them
#   RUN_GUARDRAILS=1           registry and image-pull checks (warnings only)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

RUN_GUARDRAILS="${RUN_GUARDRAILS:-0}"

cd "$REPO_ROOT" || exit 1

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Helm Charts Validation"
if [ "$RUN_GUARDRAILS" = "1" ]; then
    echo "(Guardrails: STRICT MODE)"
fi
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
if ! command -v helm &> /dev/null; then
    echo "❌ Helm is not installed"
    exit 1
fi
echo "Helm version: $(helm version --short)"
echo ""

FAILED=0
fail() { echo "  ❌ $*"; FAILED=$((FAILED + 1)); }
ERR="$(mktemp)"
trap 'rm -f "$ERR"' EXIT
show() { sed 's/^/     /' "$ERR" | head -n 8; }

# the charts whose DEFAULT values refuse to render: the message each must print, and the
# override that switches the refusing feature off so the rest of the chart can be rendered
is_refusing() { [ "$1" = "zen-agent" ]; }
refusal_message() { echo "bundle is required when agent.enrollment.enabled=true"; }
override() { case "$1" in zen-agent) printf '%s\n' --set agent.enrollment.enabled=false ;; esac; }

CHARTS=()
for chart in charts/*/; do
    [ -f "$chart/Chart.yaml" ] && CHARTS+=("${chart%/}")
done

# `helm dependency build` needs every repository a chart declares to be known to helm; a fresh
# machine (a CI runner) knows none, so each declared https repository is added before the build.
ensure_repositories() {
    local urls known url name
    urls="$(grep -hE '^[[:space:]]*repository:[[:space:]]*https?://' "${CHARTS[@]/%//Chart.yaml}" 2>/dev/null | sed -E 's/^[[:space:]]*repository:[[:space:]]*//' | sort -u)"
    known="$(helm repo list 2>/dev/null || true)"
    while IFS= read -r url; do
        [ -n "$url" ] || continue
        printf '%s\n' "$known" | grep -qF "$url" && continue
        name="dep-$(printf '%s' "$url" | sed -E 's#^https?://([^/.]+).*#\1#')"
        if helm repo add "$name" "$url" >/dev/null 2>&1; then
            echo "  added the repository $url"
        else
            echo "  ⚠ could not add the repository $url"
        fi
    done <<< "$urls"
    helm repo update >/dev/null 2>&1 || true
}

echo "=== dependencies"
ensure_repositories
for chart in "${CHARTS[@]}"; do
    if grep -qs '^dependencies:' "$chart/Chart.yaml"; then
        if helm dependency build "$chart" >"$ERR" 2>&1; then
            echo "  ✅ $chart: dependencies built"
        else
            fail "$chart: dependencies could not be built"; show
        fi
    fi
done
echo ""

for chart in "${CHARTS[@]}"; do
    name="$(basename "$chart")"
    echo "--- $name"
    if helm lint "$chart" >"$ERR" 2>&1; then
        echo "     lint: ok"
    else
        fail "$name: lint"; show
    fi
    if is_refusing "$name"; then
        mapfile -t extra < <(override "$name")
        if helm lint "$chart" "${extra[@]}" >"$ERR" 2>&1; then
            echo "     lint with the refusing feature off: ok"
        else
            fail "$name: lint with ${extra[*]}"; show
        fi
        if helm template guard "$chart" >"$ERR" 2>&1; then
            fail "$name rendered with its DEFAULTS — it must refuse ($(refusal_message))"
        elif ! grep -qF "$(refusal_message)" "$ERR"; then
            fail "$name refused with its defaults, but not with the expected message"; show
        else
            echo "     refuses with its defaults, as it must"
        fi
        if helm template guard "$chart" "${extra[@]}" >"$ERR" 2>&1; then
            echo "     render with ${extra[*]}: ok"
        else
            fail "$name: render with ${extra[*]}"; show
        fi
    else
        if helm template guard "$chart" >"$ERR" 2>&1; then
            echo "     render: ok"
        else
            fail "$name: render"; show
        fi
    fi
done
rm -f "$ERR"
echo ""

if [ "${RUN_HELM_EXAMPLE_MATRIX:-0}" = "1" ]; then
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Example Values Matrix Validation"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    
    EXAMPLE_VALUES_DIR="$SCRIPT_DIR/../../docs/examples"
    
    if [ -d "$EXAMPLE_VALUES_DIR" ]; then
        for example_file in "$EXAMPLE_VALUES_DIR"/values-*.yaml; do
            if [ -f "$example_file" ]; then
                example_name=$(basename "$example_file")
                echo "Testing example: $example_name"
                
                # Test charts with example values (skip zen-suite for examples)
                for chart in "${CHARTS[@]}"; do
                    if [[ "$chart" != *"zen-suite"* ]]; then
                        chart_name=$(basename "$chart")
                        if [[ "$example_file" == *"$chart_name"* ]] || [[ "$example_file" == *"values"* ]]; then
                            if helm template test-release "$SCRIPT_DIR/../../$chart" -f "$example_file" > /dev/null 2>&1; then
                                echo "  ✓ $example_name renders successfully for $chart_name"
                            else
                                echo "  ❌ $example_name failed to render for $chart_name"
                                FAILED=$((FAILED + 1))
                            fi
                        fi
                    fi
                done
            fi
        done
        echo ""
    else
        echo "⚠️  Example values directory not found: $EXAMPLE_VALUES_DIR"
        echo ""
    fi
fi

# Guardrail checks (if enabled)
if [ "$RUN_GUARDRAILS" = "1" ]; then
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Guardrail Checks"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
    
    GUARDRAIL_WARNINGS=0
    
    # Check for disallowed registries in values.yaml
    echo "[1/2] Checking registry policies..."
    for chart in "${CHARTS[@]}"; do
        if [ -f "$chart/values.yaml" ]; then
            # Check for docker.io (should use zenmesh/*)
            if grep -E "repository:.*docker\.io" "$chart/values.yaml" 2>/dev/null | grep -v "zenmesh" > /dev/null; then
                echo "  ⚠️  $chart uses docker.io registry (should use zenmesh/*)"
                GUARDRAIL_WARNINGS=$((GUARDRAIL_WARNINGS + 1))
            fi
        fi
    done
    
    if [ $GUARDRAIL_WARNINGS -eq 0 ]; then
        echo "  ✅ All charts use approved registries"
    fi
    echo ""
    
    # Check for insecure pull policies
    echo "[2/2] Checking image pull policies..."
    for chart in "${CHARTS[@]}"; do
        if [ -f "$chart/values.yaml" ]; then
            if grep -q "pullPolicy:.*Always" "$chart/values.yaml" 2>/dev/null; then
                echo "  ℹ️  $chart uses pullPolicy: Always (acceptable for dev)"
            fi
        fi
    done
    echo "  ✅ Pull policies checked"
    echo ""
    
    if [ $GUARDRAIL_WARNINGS -gt 0 ]; then
        echo "⚠️  $GUARDRAIL_WARNINGS guardrail warnings detected"
        echo ""
    fi
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ $FAILED -eq 0 ]; then
    echo "✅ Helm Charts Validation → GREEN"
    if [ "$RUN_GUARDRAILS" = "1" ] && [ ${GUARDRAIL_WARNINGS:-0} -gt 0 ]; then
        echo "   (with $GUARDRAIL_WARNINGS guardrail warnings)"
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    exit 0
else
    echo "❌ Helm Charts Validation → RED ($FAILED failures)"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    exit 1
fi

