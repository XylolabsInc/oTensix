// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

#include "otensix_tt_internal.hpp"

#include <ttnn/operations/trace.hpp>

namespace {

ttnn::MeshDevice* mesh(otx_dev* device) {
    otx::require(device != nullptr, "device handle is null");
    return device->device.get();
}

namespace trace_api = ttnn::operations::trace;

}  // namespace

int32_t otx_begin_trace_capture(otx_dev* device, uint8_t cq_id, otx_trace_id* out) {
    return otx::call("otx_begin_trace_capture", [&] {
        otx::require(out != nullptr, "trace ID pointer is null");
        *out = 0;
        *out = trace_api::begin_trace_capture(mesh(device), ttnn::QueueId{cq_id}).get();
    });
}

int32_t otx_end_trace_capture(otx_dev* device, otx_trace_id trace, uint8_t cq_id) {
    return otx::call("otx_end_trace_capture", [&] {
        trace_api::end_trace_capture(mesh(device), ttnn::MeshTraceId{trace}, ttnn::QueueId{cq_id});
    });
}

int32_t otx_execute_trace(otx_dev* device, otx_trace_id trace, uint8_t cq_id, bool blocking) {
    return otx::call("otx_execute_trace", [&] {
        trace_api::execute_trace(mesh(device), ttnn::MeshTraceId{trace}, ttnn::QueueId{cq_id}, blocking);
    });
}

int32_t otx_release_trace(otx_dev* device, otx_trace_id trace) {
    return otx::call("otx_release_trace", [&] {
        trace_api::release_trace(mesh(device), ttnn::MeshTraceId{trace});
    });
}
