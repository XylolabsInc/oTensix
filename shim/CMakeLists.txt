# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Xylolabs

cmake_minimum_required(VERSION 3.24)
project(otensix_tt LANGUAGES C CXX)

find_package(TT-NN REQUIRED)

add_library(otensix_tt SHARED otensix_tt.cpp tensor.cpp math.cpp)
target_compile_features(otensix_tt PRIVATE cxx_std_20)
set_target_properties(otensix_tt PROPERTIES CXX_EXTENSIONS OFF)
target_include_directories(otensix_tt PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/../Sources/CTTNN/include")
target_link_libraries(otensix_tt PRIVATE TTNN::TTNN)

add_executable(otensix_tt_check check.c)
target_compile_features(otensix_tt_check PRIVATE c_std_11)
set_target_properties(otensix_tt_check PROPERTIES C_EXTENSIONS OFF)
target_link_libraries(otensix_tt_check PRIVATE otensix_tt m)
