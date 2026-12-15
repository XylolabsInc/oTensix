// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#pragma once

#include "otensix_tt.h"

#include <exception>
#include <memory>
#include <stdexcept>
#include <utility>

#include <ttnn/tensor/tensor.hpp>

struct otx_dev {
    std::shared_ptr<tt::tt_metal::distributed::MeshDevice> device;
    size_t live_tensors = 0;
};

struct otx_tensor {
    otx_dev& owner;
    ttnn::Tensor value;
};

namespace otx {

void clear_error() noexcept;
void set_error(const char* operation, const char* message) noexcept;

template <typename F>
int32_t call(const char* operation, F&& function) noexcept {
    clear_error();
    try {
        function();
        return 0;
    } catch (const std::exception& error) {
        set_error(operation, error.what());
    } catch (...) {
        set_error(operation, "unknown C++ exception");
    }
    return 1;
}

inline void require(bool condition, const char* message) {
    if (!condition) {
        throw std::invalid_argument(message);
    }
}

template <typename T>
T*& output_handle(T** out) {
    require(out != nullptr, "output handle pointer is null");
    *out = nullptr;
    return *out;
}

inline otx_tensor* own_tensor(otx_dev& owner, ttnn::Tensor value) {
    auto* tensor = new otx_tensor{owner, std::move(value)};
    ++owner.live_tensors;
    return tensor;
}

tt::tt_metal::Layout layout(otx_layout value);

}  // namespace otx
