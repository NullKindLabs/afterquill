# With automatic language detection, whisper_full_with_state() encodes the first 30 s window to find
# the language, then encodes the same window again to write its text. The encoder is most of a short
# dictation, so build a copy of whisper.cpp that keeps the first result. The text does not change.
#
# The pinned source stays as verified: the edited copy goes to the build directory. Each edit must
# match exactly once, so an upgrade of whisper.cpp stops here and cannot drop the change silently.
# Fixed upstream? Then delete this file and its include().

function(hewn_replace_once text_var match replacement)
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

function(hewn_reuse_detected_encoding target)
    get_target_property(directory ${target} SOURCE_DIR)
    get_target_property(sources ${target} SOURCES)
    list(FIND sources "whisper.cpp" index)
    if(index EQUAL -1)
        message(FATAL_ERROR "whisper.cpp is not a source of ${target}")
    endif()

    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${directory}/whisper.cpp")
    file(READ "${directory}/whisper.cpp" code)
    string(REPLACE "\r\n" "\n" code "${code}")

    hewn_replace_once(code
[==[    // auto-detect language if not specified
    if (params.language == nullptr ||]==]
[==[    // Afterquill: the encoder output of this mel offset is still in the state, or -1.
    int encoded_seek = -1;

    // auto-detect language if not specified
    if (params.language == nullptr ||]==])

    # Detection encodes offset 0 with the audio context that is in the state at that moment.
    hewn_replace_once(code
[==[        state->lang_id = lang_id;
        params.language = whisper_lang_str(lang_id);
]==]
[==[        state->lang_id = lang_id;
        params.language = whisper_lang_str(lang_id);
        if (state->exp_n_audio_ctx == params.audio_ctx) {
            encoded_seek = 0;
        }
]==])

    hewn_replace_once(code
[==[        if (!whisper_encode_internal(*ctx, *state, seek, params.n_threads, params.abort_callback, params.abort_callback_user_data)) {]==]
[==[        if (seek != encoded_seek &&
            !whisper_encode_internal(*ctx, *state, seek, params.n_threads, params.abort_callback, params.abort_callback_user_data)) {]==])

    set(patched "${CMAKE_CURRENT_BINARY_DIR}/whisper-reuse-encoding.cpp")
    file(CONFIGURE OUTPUT "${patched}" CONTENT "${code}" @ONLY)
    list(REMOVE_AT sources ${index})
    list(APPEND sources "${patched}")
    set_target_properties(${target} PROPERTIES SOURCES "${sources}")
endfunction()
