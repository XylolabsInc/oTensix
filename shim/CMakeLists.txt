# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Jiyong Youn (hletrd), Xylolabs Inc.

cmake_minimum_required(VERSION 3.24)
project(otensix_tt LANGUAGES C CXX)

find_package(TT-NN REQUIRED)

add_library(otensix_tt SHARED otensix_tt.cpp tensor.cpp math.cpp layout.cpp attention.cpp trace.cpp graph.cpp)
target_compile_features(otensix_tt PRIVATE cxx_std_20)
set_target_properties(otensix_tt PROPERTIES CXX_EXTENSIONS OFF)
target_include_directories(otensix_tt PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/CTTNN/include")
target_link_libraries(otensix_tt PRIVATE TTNN::TTNN)

# The v0.81.1 install omits some of the experimental op and sharding headers.
set(OTX_TT_METAL_SOURCE "" CACHE PATH "Matching tt-metal source checkout")
if(OTX_TT_METAL_SOURCE)
    target_include_directories(otensix_tt SYSTEM PRIVATE "${OTX_TT_METAL_SOURCE}/ttnn/cpp")
endif()

add_executable(otensix_tt_check check.c)
target_compile_features(otensix_tt_check PRIVATE c_std_11)
set_target_properties(otensix_tt_check PROPERTIES C_EXTENSIONS OFF)
target_link_libraries(otensix_tt_check PRIVATE otensix_tt m)
