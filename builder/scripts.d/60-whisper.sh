#!/bin/bash

SCRIPT_REPO="https://github.com/ggml-org/whisper.cpp.git"
SCRIPT_COMMIT="2eeeba56e9edd762b4b38467bab96c2517163158"

ffbuild_enabled() {
    [[ $TARGET != *32 ]] || return -1
    return 0
}

ffbuild_dockerbuild() {
    git-mini-clone "$SCRIPT_REPO" "$SCRIPT_COMMIT" whisper
    cd whisper

    # Without a system Vulkan loader (e.g. containers without a GPU stack) the shim loader resolves
    # every entry point to NULL and ggml calls vkEnumerateInstanceVersion unchecked, which crashes
    # the whole process. Throwing lets ggml_backend_vk_reg skip the backend, so whisper runs on the
    # CPU. Vulkan 1.0 loaders lack the function as well and are rejected right after anyway.
    sed -i '/ggml_vk_default_dispatcher_instance.init(vkGetInstanceProcAddr);/a\
    if (!ggml_vk_default_dispatcher_instance.vkEnumerateInstanceVersion) {\
        throw vk::SystemError(vk::Result::eErrorInitializationFailed, "Vulkan loader not available");\
    }' ggml/src/ggml-vulkan/ggml-vulkan.cpp
    grep -q 'Vulkan loader not available' ggml/src/ggml-vulkan/ggml-vulkan.cpp

    # ggml's OpenCL backend exits the process when a kernel fails to compile (e.g. Alpine's
    # intel-compute-runtime without intel-graphics-compiler). The kernels compile while the backend
    # registry probes devices, so this hits every whisper init, even with use_gpu off. Throwing
    # instead makes ggml_cl2_init return NULL, the probe drops the device and whisper falls back
    # to another backend or the CPU.
    sed -i '/^static cl_program build_program_from_source(/,/^}/ s/exit(1);/throw std::runtime_error("ggml_opencl: failed to build program");/' \
        ggml/src/ggml-opencl/ggml-opencl.cpp
    sed -i 's/^\(\s*\)load_cl_kernels(backend_ctx.get(), opencl_c_version);/\1try {\n\1    load_cl_kernels(backend_ctx.get(), opencl_c_version);\n\1} catch (const std::exception \&) {\n\1    return nullptr;\n\1}/' \
        ggml/src/ggml-opencl/ggml-opencl.cpp
    grep -c 'ggml_opencl: failed to build program' ggml/src/ggml-opencl/ggml-opencl.cpp | grep -qx 2
    grep -q 'catch (const std::exception &) {' ggml/src/ggml-opencl/ggml-opencl.cpp

    # copy_to_quant.comp includes rte.glsl twice for the set_rows shaders. shaderc rejects the
    # repeated execution mode, and the shader generator only prints the error, so the missing
    # symbols surface when FFmpeg links whisper.
    sed -i -e '1i #ifndef RTE_COMP\n#define RTE_COMP' -e '$a #endif // RTE_COMP' \
        ggml/src/ggml-vulkan/vulkan-shaders/rte.glsl
    grep -q '^#ifndef RTE_COMP$' ggml/src/ggml-vulkan/vulkan-shaders/rte.glsl

    mkdir build && cd build

    local myconf=(
        -GNinja
        -DCMAKE_TOOLCHAIN_FILE="$FFBUILD_CMAKE_TOOLCHAIN"
        -DCMAKE_INSTALL_PREFIX="$FFBUILD_PREFIX"
        -DCMAKE_BUILD_TYPE=Release
        -DBUILD_SHARED_LIBS=OFF
        -DWHISPER_BUILD_TESTS=OFF
        -DWHISPER_BUILD_EXAMPLES=OFF
        -DWHISPER_BUILD_SERVER=OFF
        -DWHISPER_USE_SYSTEM_GGML=OFF
        -DGGML_OPENCL_USE_ADRENO_KERNELS=OFF
        -DGGML_CCACHE=OFF
        -DGGML_NATIVE=OFF
        -DGGML_SSE42=ON
        -DGGML_AVX=ON
        -DGGML_F16C=ON
        -DGGML_AVX2=ON
        -DGGML_BMI2=ON
        -DGGML_FMA=ON
    )

    if [[ $TARGET == linux* || $TARGET == win* ]]; then
        myconf+=(
            -DGGML_OPENCL=ON
            -DGGML_VULKAN=ON
        )
    elif [[ $TARGET == mac* ]]; then
        myconf+=(
            -DGGML_METAL=ON
            -DGGML_OPENCL=OFF
            -DGGML_VULKAN=OFF
        )
    fi

    # CMake finds OpenMP in the musl toolchain, but whisper.pc doesn't link libgomp. ggml then
    # uses its own thread pool, as in the glibc builds where OpenMP isn't picked up.
    if [[ $TARGET == linuxmusl* ]]; then
        myconf+=(
            -DGGML_OPENMP=OFF
        )
    fi

    cmake "${myconf[@]}" ..
    ninja -j$(nproc)
    ninja install

    # Fix library prefix on Windows if needed
    shopt -s nullglob
    for libfile in "$FFBUILD_PREFIX"/lib/ggml*.a; do
        if [[ ! -f "$(dirname "${libfile}")/lib$(basename "${libfile}")" ]]; then
            mv "${libfile}" "$(dirname "${libfile}")/lib$(basename "${libfile}")"
        fi
    done

    # Fix pkg-config file for correct linking order
    if [[ -f "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc ]]; then
        if [[ $TARGET == mac* ]]; then
            gsed -i -e 's/^\(Libs:\).*$/\1 -L${libdir} -lwhisper/' "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc
            echo "Libs.private: -lggml -lggml-base -lggml-cpu -lggml-blas -lggml-metal -lstdc++ -framework Accelerate -framework Metal -framework Foundation -framework MetalKit" >> "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc
        else
            sed -i -e 's/^\(Libs:\).*$/\1 -L${libdir} -lwhisper/' "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc
            echo "Libs.private: -lggml -lggml-base -lggml-cpu -lggml-vulkan -lggml-opencl -lstdc++" >> "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc
            echo "Requires: vulkan OpenCL" >> "$FFBUILD_PREFIX"/lib/pkgconfig/whisper.pc
        fi
    fi
}

ffbuild_configure() {
    echo --enable-whisper
}

ffbuild_unconfigure() {
    echo --disable-whisper
}
