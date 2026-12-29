# Whisper asks its abort callback only after the whole encoder, which is most of the time of a short
# dictation. Ask it after every fourth layer as well. Without an abort callback, as in whisper-cli,
# nothing changes.
# This comes first, because later steps may compile a copy of whisper.cpp.
set(WHISPER_CPP "${CMAKE_CURRENT_SOURCE_DIR}/../../src/whisper.cpp")
set(ENCODER_GRAPH "        ggml_cgraph * gf = whisper_build_graph_encoder(wctx, wstate);\n")
set(ENCODER_STOP [==[

        // Afterquill: stop between the layers.
        struct encoder_stop { ggml_abort_callback requested; void * data; int layers; };
        encoder_stop stop = { abort_callback, abort_callback_data, 0 };
        ggml_backend_sched_eval_callback stop_between_layers = [](struct ggml_tensor * t, bool ask, void * data) {
            auto * stop = static_cast<encoder_stop *>(data);
            if (ask) {
                return t->op == GGML_OP_FLASH_ATTN_EXT && ++stop->layers % 4 == 0;
            }
            return !stop->requested(stop->data);
        };
        ggml_backend_sched_set_eval_callback(sched, abort_callback ? stop_between_layers : nullptr, &stop);
]==])
file(READ "${WHISPER_CPP}" WHISPER_SOURCE)
string(FIND "${WHISPER_SOURCE}" "Afterquill: stop between the layers." PATCHED)
if (PATCHED EQUAL -1)
    string(REPLACE "${ENCODER_GRAPH}" "${ENCODER_GRAPH}${ENCODER_STOP}" PATCHED_SOURCE "${WHISPER_SOURCE}")
    if (PATCHED_SOURCE STREQUAL WHISPER_SOURCE)
        message(FATAL_ERROR "The encoder of whisper.cpp has changed. Update the stop between its layers.")
    endif()
    file(WRITE "${WHISPER_CPP}" "${PATCHED_SOURCE}")
endif()

# Optional warm local speech helper target added to the pinned whisper.cpp build tree.
# It links the same static whisper/parakeet/ggml libraries and decode defaults as whisper-cli.
set(TARGET hewn-whisper-helper)

include(${CMAKE_CURRENT_SOURCE_DIR}/reuse-detected-encoding.cmake)
hewn_reuse_detected_encoding(whisper)

if(APPLE AND CMAKE_SYSTEM_PROCESSOR MATCHES "^(arm64|aarch64)$")
    include(${CMAKE_CURRENT_SOURCE_DIR}/reduce-inference-memory.cmake)
    hewn_reduce_inference_memory(whisper)
endif()

add_executable(${TARGET} hewn-whisper-helper.cpp)

include(DefaultTargetOptions)

target_include_directories(${TARGET} PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/..
    ${CMAKE_CURRENT_SOURCE_DIR}/../../include
)

target_link_libraries(${TARGET} PRIVATE whisper parakeet Threads::Threads)

set_target_properties(${TARGET} PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/bin"
)

if(APPLE AND TINYASR_DIR)
    target_compile_definitions(${TARGET} PRIVATE HEWN_TINYASR)
    target_include_directories(${TARGET} PRIVATE "${TINYASR_DIR}/include")
    target_link_libraries(${TARGET} PRIVATE "${TINYASR_DIR}/target/release/libtinyasr.a" z)
endif()
