#!/usr/bin/env bash
# Refresh Chart.lock and charts/<name>-<version>.tgz from Chart.yaml.
# Charts with Chart.sources.yaml are packaged from their pinned Git commits.
#
#   make helm-deps
#   make helm-deps CHART=argocd/config/shared/argocd
#
# Needs network. Git-sourced dependencies are fetched at their pinned commit
# and packaged deterministically without a Helm binary. Other dependencies use
# Helm's normal repository resolver; LICENSE and available NOTICE files are
# written as sidecars next to vendored chart archives.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

has_deps() {
	local yq_bin="${YQ:-yq}"
	local deps
	if ! command -v "$yq_bin" >/dev/null 2>&1 && [[ -x "$root/bin/yq" ]]; then
		yq_bin="$root/bin/yq"
	fi
	deps="$("$yq_bin" -r '.dependencies[]? | .name' "$1")" || return 2
	[[ -n "$deps" ]]
}

has_git_deps() {
	local yq_bin="${YQ:-yq}"
	local deps
	if ! command -v "$yq_bin" >/dev/null 2>&1 && [[ -x "$root/bin/yq" ]]; then
		yq_bin="$root/bin/yq"
	fi
	deps="$("$yq_bin" -r '.dependencies[]? | select((.repository // "") | test("^git[+]")) | .name' "$1")" || return 2
	[[ -n "$deps" ]]
}

ensure_yq() {
	local yq_bin="${YQ:-yq}"
	if command -v "$yq_bin" >/dev/null 2>&1 || [[ -x "$root/bin/yq" ]]; then
		return 0
	fi
	echo "installing yq for repository-based chart dependencies"
	make "$root/bin/yq"
}

stage_chart_sidecars() {
	local charts_dir="$1"
	local backup_dir="$2"
	local sidecar
	local -a sidecars=()
	shopt -s nullglob
	sidecars=("$charts_dir"/*.LICENSE "$charts_dir"/*.NOTICE)
	shopt -u nullglob
	for sidecar in "${sidecars[@]}"; do
		mv -- "$sidecar" "$backup_dir/" || return 1
	done
}

restore_chart_sidecars() {
	local charts_dir="$1"
	local backup_dir="$2"
	local sidecar
	local -a sidecars=()
	shopt -s nullglob
	sidecars=("$backup_dir"/*)
	shopt -u nullglob
	for sidecar in "${sidecars[@]}"; do
		mv -f -- "$sidecar" "$charts_dir/" || return 1
	done
	rmdir "$backup_dir"
}

discard_chart_sidecars() {
	local backup_dir="$1"
	local sidecar
	local -a sidecars=()
	shopt -s nullglob
	sidecars=("$backup_dir"/*)
	shopt -u nullglob
	for sidecar in "${sidecars[@]}"; do
		rm -f -- "$sidecar"
	done
	rmdir "$backup_dir"
}

update_one() {
	local dir="$1"
	local chart="$dir/Chart.yaml"
	if [[ ! -f "$chart" ]]; then
		echo "missing $chart" >&2
		return 1
	fi
	if [[ -f "$dir/Chart.sources.yaml" ]]; then
		uv run "$root/ci/vendor-git-helm-chart.py" "$dir"
		return
	fi
	ensure_yq
	if has_deps "$chart"; then
		if has_git_deps "$chart"; then
			echo "$dir declares a git+ dependency but has no Chart.sources.yaml" >&2
			return 1
		else
			local git_deps_status=$?
			if [[ "$git_deps_status" != "1" ]]; then
				return "$git_deps_status"
			fi
		fi
	else
		local has_deps_status=$?
		if [[ "$has_deps_status" != "1" ]]; then
			return "$has_deps_status"
		fi
		echo "skip $dir (no dependencies)"
		rm -f "$dir/Chart.lock" "$dir/Chart.sources.sha256" "$dir"/charts/*.tgz "$dir"/charts/*.LICENSE "$dir"/charts/*.NOTICE
		return 0
	fi
	if ! command -v helm >/dev/null 2>&1; then
		echo "helm is required for non-Git chart dependencies" >&2
		return 1
	fi
	echo "helm dependency update $dir"
	rm -f "$dir"/charts/*.tgz
	local sidecar_backup_dir
	sidecar_backup_dir="$(mktemp -d)"
	if ! stage_chart_sidecars "$dir/charts" "$sidecar_backup_dir"; then
		restore_chart_sidecars "$dir/charts" "$sidecar_backup_dir"
		return 1
	fi
	if ! helm dependency update "$dir"; then
		restore_chart_sidecars "$dir/charts" "$sidecar_backup_dir"
		return 1
	fi
	local archive
	shopt -s nullglob
	for archive in "$dir"/charts/*.tgz; do
		if ! uv run "$root/ci/helm_chart_licenses.py" "$archive"; then
			rm -f "$dir"/charts/*.LICENSE "$dir"/charts/*.NOTICE
			restore_chart_sidecars "$dir/charts" "$sidecar_backup_dir"
			shopt -u nullglob
			return 1
		fi
	done
	shopt -u nullglob
	discard_chart_sidecars "$sidecar_backup_dir"
}

if [[ -n "${CHART:-}" ]]; then
	dir="${CHART%/}"
	[[ "$dir" == /* ]] || dir="$root/$dir"
	update_one "$dir"
	exit 0
fi

config_dir="$root/argocd/config"
if [[ ! -d "$config_dir" ]]; then
	echo "missing $config_dir" >&2
	exit 1
fi

chart_files="$(find "$config_dir" -name Chart.yaml)"
if [[ -z "$chart_files" ]]; then
	echo "find returned no Chart.yaml under $config_dir" >&2
	exit 1
fi

while IFS= read -r chart; do
	[[ -n "$chart" ]] || continue
	update_one "$(dirname "$chart")"
done <<<"$chart_files"
