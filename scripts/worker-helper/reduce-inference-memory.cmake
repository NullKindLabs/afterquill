# Reduce peak active Whisper inference memory without changing decoding semantics.
#
# Three surgical edits to the pinned whisper.cpp v1.9.6 source copy in the build directory:
# 1. whisper_model_load(): read tensors directly into Metal shared buffers (MTL<n>) instead of
#    allocating a growing CPU staging read_buf (~43.5 MiB, ~64.5 MiB left dirty in MALLOC_LARGE
#    empty cache) and copying 1.08 GB across unified memory.
# 2. whisper_init_state() / whisper_build_graph_decoder() / whisper_decode_internal():
#    reserve state->logits for WHISPER_MAX_DECODERS instead of n_text_ctx (88.6 MiB -> 1.6 MiB
#    virtual), and for the prompt pass where only the last token's logits are requested, slice to
#    the final row before the vocab projection matmul (avoids dirtying ~44.3 MiB on >30 s clips
#    and skips wasted d_te projections).
# 3. whisper_full_with_state(): replace the fixed kv_self overallocation factor (n_decoders + 2)
#    with the exact worst-case slot bound for find_slot: max_prompt + n_max * n_decoders, padded
#    to whisper_kv_cache_get_padding(). For Large v3 with beam_size=5 this cuts kv_self from
#    3584 slots (560 MiB) to 1120 slots (175 MiB) on single-pass <=30 s audio and 1344 slots
#    (210 MiB) on multi-chunk >30 s audio.
#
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

    # 1. Read directly into Metal shared weight buffers (MTL<digits>), skipping read_buf.
    hewn_mem_replace_once(code
[==[            if (ggml_backend_buffer_is_host(tensor->buffer)) {
                // for the CPU and Metal backend, we can read directly into the tensor
                loader->read(loader->context, tensor->data, ggml_nbytes(tensor));
                BYTESWAP_TENSOR(tensor);
            } else {
                // read into a temporary buffer first, then copy to device memory
                read_buf.resize(ggml_nbytes(tensor));

                loader->read(loader->context, read_buf.data(), read_buf.size());

                ggml_backend_tensor_set(tensor, read_buf.data(), 0, ggml_nbytes(tensor));
            }

            total_size += ggml_nbytes(tensor);
            model.n_loaded++;
        }

        WHISPER_LOG_INFO("%s: model size    = %7.2f MB\n", __func__, total_size/1e6);

        if (model.n_loaded == 0) {
            WHISPER_LOG_WARN("%s: WARN no tensors loaded from model file - assuming empty model for testing\n", __func__);
        } else if (model.n_loaded != (int) model.tensors.size()) {
            WHISPER_LOG_ERROR("%s: ERROR not all tensors loaded from model file - expected %zu, got %d\n", __func__, model.tensors.size(), model.n_loaded);
            return false;
        }]==]
[==[            bool is_metal_shared = false;
#ifdef GGML_USE_METAL
            if (tensor->buffer != nullptr && ggml_backend_buffer_get_base(tensor->buffer) != nullptr) {
                const char * buf_name = ggml_backend_buffer_name(tensor->buffer);
                if (buf_name != nullptr && strncmp(buf_name, "MTL", 3) == 0 && buf_name[3] >= '0' && buf_name[3] <= '9') {
                    is_metal_shared = true;
                    for (const char * p = buf_name + 4; *p != '\0'; ++p) {
                        if (*p < '0' || *p > '9') {
                            is_metal_shared = false;
                            break;
                        }
                    }
                }
            }
#endif
            if (ggml_backend_buffer_is_host(tensor->buffer) || is_metal_shared) {
                // for the CPU and Metal shared backends, we can read directly into the tensor
                loader->read(loader->context, tensor->data, ggml_nbytes(tensor));
                BYTESWAP_TENSOR(tensor);
            } else {
                // read into a temporary buffer first, then copy to device memory
                read_buf.resize(ggml_nbytes(tensor));

                loader->read(loader->context, read_buf.data(), read_buf.size());

                ggml_backend_tensor_set(tensor, read_buf.data(), 0, ggml_nbytes(tensor));
            }

            total_size += ggml_nbytes(tensor);
            model.n_loaded++;
        }

        WHISPER_LOG_INFO("%s: model size    = %7.2f MB\n", __func__, total_size/1e6);

        if (model.n_loaded == 0) {
            WHISPER_LOG_WARN("%s: WARN no tensors loaded from model file - assuming empty model for testing\n", __func__);
        } else if (model.n_loaded != (int) model.tensors.size()) {
            WHISPER_LOG_ERROR("%s: ERROR not all tensors loaded from model file - expected %zu, got %d\n", __func__, model.tensors.size(), model.n_loaded);
            return false;
        }]==])

    # 2a. Reserve logits for at most WHISPER_MAX_DECODERS tokens instead of full n_text_ctx.
    hewn_mem_replace_once(code
[==[    state->logits.reserve(ctx->vocab.n_vocab * ctx->model.hparams.n_text_ctx);]==]
[==[    // Afterquill: prompt passes only fetch the final token's logits; decode steps have <= WHISPER_MAX_DECODERS tokens.
    state->logits.reserve(ctx->vocab.n_vocab * WHISPER_MAX_DECODERS);]==])

    # 2b. Optional last-token-only logits projection in whisper_build_graph_decoder.
    hewn_mem_replace_once(code
[==[static struct ggml_cgraph * whisper_build_graph_decoder(
         whisper_context & wctx,
         whisper_state   & wstate,
     const whisper_batch & batch,
                    bool   save_alignment_heads_QKs,
                    bool   worst_case) {]==]
[==[static struct ggml_cgraph * whisper_build_graph_decoder(
         whisper_context & wctx,
         whisper_state   & wstate,
     const whisper_batch & batch,
                    bool   save_alignment_heads_QKs,
                    bool   worst_case,
                    bool   last_logit_only = false) {]==])

    hewn_mem_replace_once(code
[==[    struct ggml_tensor * logits = ggml_mul_mat(ctx0, model.d_te, cur);]==]
[==[    if (last_logit_only && cur->ne[1] > 1) {
        cur = ggml_view_2d(ctx0, cur, cur->ne[0], 1, cur->nb[1], (cur->ne[1] - 1)*cur->nb[1]);
    }

    struct ggml_tensor * logits = ggml_mul_mat(ctx0, model.d_te, cur);]==])

    # 2c. Compact logits_out copy in whisper_decode_internal when last_logit_only is set.
    hewn_mem_replace_once(code
[==[static bool whisper_decode_internal(
        whisper_context & wctx,
          whisper_state & wstate,
    const whisper_batch & batch,
              const int   n_threads,
                   bool   save_alignment_heads_QKs,
    ggml_abort_callback   abort_callback,
                   void * abort_callback_data) {]==]
[==[static bool whisper_decode_internal(
        whisper_context & wctx,
          whisper_state & wstate,
    const whisper_batch & batch,
              const int   n_threads,
                   bool   save_alignment_heads_QKs,
    ggml_abort_callback   abort_callback,
                   void * abort_callback_data,
                   bool   last_logit_only = false) {]==])

    hewn_mem_replace_once(code
[==[        ggml_cgraph * gf = whisper_build_graph_decoder(wctx, wstate, batch, save_alignment_heads_QKs, false);]==]
[==[        ggml_cgraph * gf = whisper_build_graph_decoder(wctx, wstate, batch, save_alignment_heads_QKs, false, last_logit_only);]==])

    hewn_mem_replace_once(code
[==[    logits_out.resize(n_tokens*n_vocab);
    for (int i = 0; i < n_tokens; i++) {
        if (batch.logits[i] == 0) {
            continue;
        }
        ggml_backend_tensor_get(logits, logits_out.data() + (n_vocab*i), sizeof(float)*(n_vocab*i), sizeof(float)*n_vocab);
    }]==]
[==[    if (last_logit_only) {
        logits_out.resize(n_vocab);
        ggml_backend_tensor_get(logits, logits_out.data(), 0, sizeof(float)*n_vocab);
    } else {
        logits_out.resize(n_tokens*n_vocab);
        for (int i = 0; i < n_tokens; i++) {
            if (batch.logits[i] == 0) {
                continue;
            }
            ggml_backend_tensor_get(logits, logits_out.data() + (n_vocab*i), sizeof(float)*(n_vocab*i), sizeof(float)*n_vocab);
        }
    }]==])

    # 2d. Pass last_logit_only = true on the whisper_full_with_state prompt step.
    hewn_mem_replace_once(code
[==[                whisper_batch_prep_legacy(state->batch, prompt.data(), prompt.size(), 0, 0);

                if (!whisper_decode_internal(*ctx, *state, state->batch, params.n_threads, false, params.abort_callback, params.abort_callback_user_data)) {
                    WHISPER_LOG_ERROR("%s: failed to decode\n", __func__);
                    return -8;
                }]==]
[==[                whisper_batch_prep_legacy(state->batch, prompt.data(), prompt.size(), 0, 0);

                if (!whisper_decode_internal(*ctx, *state, state->batch, params.n_threads, false, params.abort_callback, params.abort_callback_user_data, true)) {
                    WHISPER_LOG_ERROR("%s: failed to decode\n", __func__);
                    return -8;
                }]==])

    hewn_mem_replace_once(code
[==[                    state->decoders[0].i_batch = prompt.size() - 1;]==]
[==[                    state->decoders[0].i_batch = 0;]==])

    # 3. Size kv_self to the exact worst-case high-water mark for whisper_kv_cache_find_slot:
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

                    if (!whisper_kv_cache_init(state->kv_self, state->backends[0], ctx->itype,
                                ctx->model.hparams.n_text_state,
                                ctx->model.hparams.n_text_layer,
                                static_cast<int>(kv_target))) {
                        WHISPER_LOG_ERROR("%s: whisper_kv_cache_init() failed for self-attention cache\n", __func__);
                        whisper_free_state(state);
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
