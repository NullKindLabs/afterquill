# Bound the decoder cache for the pinned whisper.cpp build. Keep the upstream
# weight loader, prompt projection and logit layout, including no-speech detection.
# For Large v3 with five decoders the old allocation was 3584 slots (560 MiB).
# The bound is 1120 slots for single-pass dictation and 1344 for longer clips.
# Every edit must match exactly once, so a whisper.cpp bump stops at configure time instead of
# dropping the changes silently.

function(hewn_mem_replace_once text_var match replacement)
    set(text "${${text_var}}")
    string(REPLACE "\r\n" "\n" match "${match}")
    string(REPLACE "\r\n" "\n" replacement "${replacement}")
    string(FIND "${text}" "${match}" first)
    string(FIND "${text}" "${match}" last REVERSE)
    if(first EQUAL -1 OR NOT first EQUAL last)
        message(FATAL_ERROR "whisper.cpp changed: expected exactly one match for:\n${match}")
    endif()
    string(REPLACE "${match}" "${replacement}" text "${text}")
    set(${text_var} "${text}" PARENT_SCOPE)
endfunction()

function(hewn_reduce_inference_memory target)
    get_target_property(sources ${target} SOURCES)
    set(source_name "whisper-reuse-encoding.cpp")
    list(FIND sources "${CMAKE_CURRENT_BINARY_DIR}/${source_name}" index)
    if(index EQUAL -1)
        list(FIND sources "whisper.cpp" index)
        if(index EQUAL -1)
            message(FATAL_ERROR "whisper.cpp source not found on ${target}")
        endif()
        get_target_property(directory ${target} SOURCE_DIR)
        set(input_path "${directory}/whisper.cpp")
        set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${input_path}")
    else()
        set(input_path "${CMAKE_CURRENT_BINARY_DIR}/${source_name}")
    endif()

    file(READ "${input_path}" code)
    string(REPLACE "\r\n" "\n" code "${code}")

    # Size kv_self to the exact worst-case high-water mark for whisper_kv_cache_find_slot:
    #    max_prompt + (n_text_ctx/2 - 4) * n_decoders, padded to whisper_kv_cache_get_padding().
    hewn_mem_replace_once(code
[==[                // recreate the KV cache if the number of decoders has changed
                if (state->kv_self_n_dec < n_decoders_cur) {
                    WHISPER_LOG_DEBUG("%s: recreating KV cache: n_decoders_cur = %d\n", __func__, n_decoders_cur);

                    whisper_kv_cache_free(state->kv_self);

                    // overallocate to workaround KV cache fragmentation issues
                    const int factor = n_decoders_cur > 1 ? n_decoders_cur + 2 : 1;

                    if (!whisper_kv_cache_init(state->kv_self, state->backends[0], ctx->itype,
                                ctx->model.hparams.n_text_state,
                                ctx->model.hparams.n_text_layer,
                                GGML_PAD(ctx->model.hparams.n_text_ctx, 256)*factor)) {
                        WHISPER_LOG_ERROR("%s: whisper_kv_cache_init() failed for self-attention cache\n", __func__);
                        whisper_free_state(state);
                        return -7;
                    }

                    state->kv_self_n_dec = n_decoders_cur;
                }]==]
[==[                // Afterquill: whisper_kv_cache_clear() resets head = 0 before each temperature pass,
                // seq_cp only shares existing cells, and find_slot never advances past the sum of the
                // prompt length plus at most n_max decode steps of <= n_decoders tokens.
                const int kv_n_max = std::max(1, whisper_n_text_ctx(ctx)/2 - 4);
                const bool kv_single_pass = params.no_context &&
                    (params.no_timestamps || params.single_segment) &&
                    seek_end <= seek_start + 100*WHISPER_CHUNK_SIZE &&
                    !params.prompt_tokens && !params.initial_prompt &&
                    prompt_past0.empty() && prompt_past1.empty();
                const int kv_max_prompt = std::max<int>(
                    static_cast<int>(prompt.size()),
                    (kv_single_pass ? 0 : std::max(0, max_prompt_ctx)) + static_cast<int>(prompt_init.size()));
                const int kv_pad_align = static_cast<int>(whisper_kv_cache_get_padding(*ctx));
                const int kv_needed = std::max<int>(
                    kv_max_prompt + kv_n_max*n_decoders,
                    whisper_n_text_ctx(ctx));
                const uint32_t kv_target = static_cast<uint32_t>(GGML_PAD(kv_needed, kv_pad_align));

                // recreate the KV cache if the number of decoders or capacity bound grew
                if (state->kv_self_n_dec < n_decoders_cur || state->kv_self.size < kv_target) {
                    WHISPER_LOG_DEBUG("%s: recreating KV cache: n_decoders = %d, kv_target = %u\n", __func__, n_decoders, kv_target);

                    whisper_kv_cache_free(state->kv_self);
                    state->kv_self.buffer = nullptr;

                    if (!whisper_kv_cache_init(state->kv_self, state->backends[0], ctx->itype,
                                ctx->model.hparams.n_text_state,
                                ctx->model.hparams.n_text_layer,
                                static_cast<int>(kv_target))) {
                        WHISPER_LOG_ERROR("%s: whisper_kv_cache_init() failed for self-attention cache\n", __func__);
                        // The caller owns the state and releases it even on failure.
                        state->kv_self.size = 0;
                        state->kv_self_n_dec = 0;
                        return -7;
                    }

                    state->kv_self_n_dec = n_decoders;
                }]==])

    set(patched "${CMAKE_CURRENT_BINARY_DIR}/whisper-reduced-memory.cpp")
    file(CONFIGURE OUTPUT "${patched}" CONTENT "${code}" @ONLY)
    list(REMOVE_AT sources ${index})
    list(APPEND sources "${patched}")
    set_target_properties(${target} PROPERTIES SOURCES "${sources}")
endfunction()
