#!/bin/bash
set -euxo pipefail

export ROCM_PATH="${PREFIX}"

# Avoid creating bytecode caches inside the host prefix while Tensile imports
# its build-time Python dependencies. Rattler otherwise sees them as unowned
# staging files.
export PYTHONDONTWRITEBYTECODE=1

# Ensure rocblas's bundled Tensile pip install stays offline using conda-forge deps.
export PIP_NO_INDEX=1
export PIP_NO_BUILD_ISOLATION=1

# Expand xnack variants for gfx908 if present in CONDA_FORGE_DEFAULT_ROCM_GPU_TARGETS.
# See https://github.com/ROCm/ROCm/issues/2358
GPU_TARGETS_EXPANDED=""
if [[ -n "${CONDA_FORGE_DEFAULT_ROCM_GPU_TARGETS:-}" ]]; then
    IFS=';' read -r -a _rocm_targets <<< "${CONDA_FORGE_DEFAULT_ROCM_GPU_TARGETS}"
    _expanded_targets=()
    for _t in "${_rocm_targets[@]}"; do
        case "${_t}" in
            gfx908)
                _expanded_targets+=("gfx908:xnack+" "gfx908:xnack-")
                ;;
            "")
                ;;
            *)
                _expanded_targets+=("${_t}")
                ;;
        esac
    done
    GPU_TARGETS_EXPANDED=$(IFS=';'; echo "${_expanded_targets[*]}")
fi

echo "Original CONDA_FORGE_DEFAULT_ROCM_GPU_TARGETS: ${CONDA_FORGE_DEFAULT_ROCM_GPU_TARGETS:-}"
echo "GPU_TARGETS option passed after rocblas adjustments: ${GPU_TARGETS_EXPANDED}"

# Cap Tensile worker count by available RAM (~10 GiB per forked worker) to
# avoid OOM when building all GPU architectures.
AVAIL_MEM_KB=$(awk '/MemTotal:/ {print $2}' /proc/meminfo)
if [[ -r /sys/fs/cgroup/memory.max ]]; then
    CGROUP_MEM=$(cat /sys/fs/cgroup/memory.max)
    if [[ "${CGROUP_MEM}" != "max" && "${CGROUP_MEM}" =~ ^[0-9]+$ ]]; then
        CGROUP_MEM_KB=$(( CGROUP_MEM / 1024 ))
        if (( CGROUP_MEM_KB < AVAIL_MEM_KB )); then
            AVAIL_MEM_KB=${CGROUP_MEM_KB}
        fi
    fi
fi
AVAIL_MEM_GB=$(( AVAIL_MEM_KB / 1024 / 1024 ))
TENSILE_JOBS=$(( AVAIL_MEM_GB / 10 ))
if (( TENSILE_JOBS < 1 )); then
    TENSILE_JOBS=1
fi
if (( TENSILE_JOBS > CPU_COUNT )); then
    TENSILE_JOBS=${CPU_COUNT}
fi
echo "Tensile parallel jobs: ${TENSILE_JOBS} (${AVAIL_MEM_GB} GiB RAM, ${CPU_COUNT} CPUs)"

# Parts of Tensile hardcode amdclang/amdclang++ by filename; see ROCm/rocm-libraries#944.
ln -sf -- "${HIPCXX}" "${BUILD_PREFIX}/bin/amdclang++"
ln -sf -- "${HIPCXX}" "${BUILD_PREFIX}/bin/amdclang"

# Disable ROCTX explicitly (roctracer is not yet packaged in conda-forge) so CMake
# cannot silently pick up a system installation under /opt/rocm.
# CMAKE_ARGS contains separate command-line options.
# shellcheck disable=SC2086
cmake -GNinja ${CMAKE_ARGS} \
    -DCMAKE_C_COMPILER="${BUILD_PREFIX}/bin/amdclang" \
    -DCMAKE_CXX_COMPILER="${BUILD_PREFIX}/bin/amdclang++" \
    -DGPU_TARGETS="${GPU_TARGETS_EXPANDED}" \
    -DAMDGPU_TARGETS="${GPU_TARGETS_EXPANDED}" \
    -DTensile_CPU_THREADS="${TENSILE_JOBS}" \
    -Dhipblaslt_path="${PREFIX}" \
    -DROCTRACER_INCLUDE_DIR=OFF \
    -DROCTX_LIBRARY=OFF \
    -Bbuild -S projects/rocblas
cmake --build ./build --parallel "${CPU_COUNT}"
cmake --install ./build

# Drop build artifacts before rattler-build snapshots the staging work directory.
rm -rf ./build

rm -f -- "${BUILD_PREFIX}/bin/amdclang++"
rm -f -- "${BUILD_PREFIX}/bin/amdclang"
