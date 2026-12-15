// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <cstdio>
#include <cstdlib>

#include <tt-metalium/hal.hpp>
#include <tt-metalium/mesh_device.hpp>
#include <ttnn/device.hpp>

namespace {
thread_local char last_error[2048] = {};
}

void otx::clear_error() noexcept { last_error[0] = '\0'; }

void otx::set_error(const char* operation, const char* message) noexcept {
    std::snprintf(last_error, sizeof(last_error), "%s: %s", operation, message);
}

const char* otx_last_error(void) { return last_error; }

int32_t otx_open(int32_t device_id, size_t l1_small_size, size_t trace_region_size, otx_dev** out) {
    return otx::call("otx_open", [&] {
        auto& result = otx::output_handle(out);
        otx::require(device_id >= 0, "device ID must be nonnegative");
        auto handle = std::make_unique<otx_dev>();
        handle->device = ttnn::open_mesh_device(device_id, l1_small_size, trace_region_size);
        result = handle.release();
    });
}

int32_t otx_close(otx_dev* device) {
    return otx::call("otx_close", [&] {
        otx::require(device != nullptr, "device handle is null");
        otx::require(device->live_tensors == 0, "device still owns tensors");
        ttnn::close_device(*device->device);
        delete device;
    });
}

int32_t otx_device_info(const otx_dev* device, otx_device_properties* out) {
    return otx::call("otx_device_info", [&] {
        otx::require(device != nullptr, "device handle is null");
        otx::require(out != nullptr, "device properties pointer is null");
        const auto& mesh = *device->device;
        const auto grid = mesh.compute_with_storage_grid_size();
        const auto* simulator = std::getenv("TT_METAL_SIMULATOR");
        otx_device_properties info{
            .arch = {},
            .grid_x = static_cast<uint32_t>(grid.x),
            .grid_y = static_cast<uint32_t>(grid.y),
            .dram_banks = static_cast<uint32_t>(mesh.dram_grid_size().x),
            .l1_bytes = tt::tt_metal::hal::get_max_worker_l1_unreserved_size(),
            .simulator = simulator && *simulator,
        };
        std::snprintf(info.arch, sizeof(info.arch), "%s", tt::arch_to_str(mesh.arch()).c_str());
        *out = info;
    });
}
