# Mistral's NemoChonk vLLM fork for GB10 / sm_12x, built by build-image.sh (which checks every input's hash first).
#   BASE   the vllm-omni nightly image, by digest: Python 3.12, torch 2.14.0+cu132, FlashInfer 0.7.6.post1 with its
#          sm121a JIT cache, humming-kernels: the exact versions the fork asks for, built for aarch64.
#   src/   the fork at one commit, with gb10-sm12x.patch applied. Installed editable (/opt/nemochonk): vLLM's
#          setup.py places the precompiled kernels only into a source tree, not into a built wheel.
#   *.whl  vLLM's own precompiled kernels for the fork's base commit (aarch64, CUDA 13.2): nothing is compiled here.
ARG BASE
FROM ${BASE}
ARG WHEEL
COPY src/ /opt/nemochonk/
COPY ${WHEEL} /tmp/whl/${WHEEL}
COPY constraints.txt /tmp/constraints.txt
# The image's own vLLM and its plugins go; the fork replaces them. The constraints keep pip from touching the
# image's torch, FlashInfer, Triton and CUDA packages.
RUN python3 -m pip uninstall -y vllm vllm-omni lmcache >/dev/null 2>&1 || true; \
    python3 -m pip install --no-cache-dir -c /tmp/constraints.txt setuptools-rust \
 && cd /opt/nemochonk \
 && SETUPTOOLS_SCM_PRETEND_VERSION=0.35.0rc1.dev1031+nemochonk.16916ca8 \
    VLLM_USE_PRECOMPILED=1 VLLM_PRECOMPILED_WHEEL_LOCATION=/tmp/whl/${WHEEL} \
    python3 -m pip install --no-cache-dir --no-build-isolation -c /tmp/constraints.txt -e . \
 && cd / && rm -rf /tmp/whl /tmp/constraints.txt /root/.cache \
 && test -f /opt/nemochonk/vllm/_C_stable_libtorch.abi3.so \
 && python3 -c "import vllm; print('vllm', vllm.__version__, vllm.__file__)"
# No plugins: nothing outside the fork loads into the server.
ENV VLLM_PLUGINS=""
ENTRYPOINT ["vllm", "serve"]
