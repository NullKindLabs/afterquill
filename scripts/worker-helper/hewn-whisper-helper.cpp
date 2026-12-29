// Optional warm local speech helper for Afterquill. Built from the same pinned whisper.cpp source,
// linked statically, and launched through the OS network-denial wrapper. One active
// line-delimited JSON request at a time over private stdin/stdout pipes; no listening port.
// Reuses only the loaded model/backend and creates a fresh whisper_state per request. Parakeet keeps
// its state, but not what it heard.
// A {"type":"cancel","id":N} line is the one exception to the order: a reader thread sees it at once
// and stops request N, if that was sent with "stoppable", which then answers with the error code
// "cancelled".
// The model is a Whisper or a Parakeet one. Parakeet gets English only: it writes other languages
// badly or not at all, cannot translate and does not say which language it heard.

#include "whisper.h"
#include "parakeet.h"
#include "ggml-backend.h"
#include "json.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#ifdef _MSC_VER
#include <codecvt>
#endif
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <iostream>
#include <iterator>
#include <limits>
#ifdef _MSC_VER
#include <locale>
#endif
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

using json = nlohmann::json;

namespace {

void quiet_log_callback(enum ggml_log_level /*level*/, const char * /*text*/, void * /*user_data*/) {}

void respond(const json & value) {
    // Whisper can stop in the middle of a character. By default dump() throws on that and would
    // end the helper.
    std::cout << value.dump(-1, ' ', false, json::error_handler_t::replace) << '\n' << std::flush;
}

json error_reply(uint64_t id, const char * code, const char * message) {
    return json{
        {"type", "error"},
        {"id", id},
        {"ok", false},
        {"code", code},
        {"message", message},
    };
}

uint64_t elapsed_ms(std::chrono::steady_clock::time_point started) {
    auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                  std::chrono::steady_clock::now() - started)
                  .count();
    return ms < 0 ? 0 : static_cast<uint64_t>(ms);
}

uint16_t read_u16_le(const unsigned char * p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

uint32_t read_u32_le(const unsigned char * p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

// Paths arrive as UTF-8. MSVC would read a narrow path in the ANSI code page, so a user name such as
// "José" would fail. whisper.cpp and parakeet.cpp open their model files in the same way.
std::ifstream open_binary(const std::string & path) {
#ifdef _MSC_VER
    std::wstring_convert<std::codecvt_utf8_utf16<wchar_t>> converter;
    return std::ifstream(converter.from_bytes(path), std::ios::binary);
#else
    return std::ifstream(path, std::ios::binary);
#endif
}

// Afterquill always writes private 16 kHz mono 16-bit PCM WAV files. Read only that exact format so
// the helper uses identical audio samples to whisper-cli's 16 kHz mono input path.
bool read_hewn_wav(const std::string & path, std::vector<float> & samples, const char *& code) {
    std::ifstream file = open_binary(path);
    if (!file) {
        code = "audio_unreadable";
        return false;
    }
    char header[12];
    if (!file.read(header, sizeof(header)) || std::memcmp(header, "RIFF", 4) != 0 ||
        std::memcmp(header + 8, "WAVE", 4) != 0) {
        code = "audio_invalid_wav";
        return false;
    }

    bool have_format = false;
    uint16_t format_tag = 0;
    uint16_t channels = 0;
    uint32_t sample_rate = 0;
    uint16_t bits_per_sample = 0;
    bool have_data = false;

    while (file) {
        char chunk_id[4];
        unsigned char size_bytes[4];
        if (!file.read(chunk_id, 4)) {
            break;
        }
        if (!file.read(reinterpret_cast<char *>(size_bytes), 4)) {
            code = "audio_invalid_wav";
            return false;
        }
        uint32_t chunk_size = read_u32_le(size_bytes);
        if (std::memcmp(chunk_id, "fmt ", 4) == 0) {
            if (chunk_size < 16) {
                code = "audio_invalid_wav";
                return false;
            }
            unsigned char fmt[16];
            if (!file.read(reinterpret_cast<char *>(fmt), 16)) {
                code = "audio_invalid_wav";
                return false;
            }
            format_tag = read_u16_le(fmt + 0);
            channels = read_u16_le(fmt + 2);
            sample_rate = read_u32_le(fmt + 4);
            bits_per_sample = read_u16_le(fmt + 14);
            have_format = true;
            uint32_t extra = chunk_size - 16;
            if (extra > 0) {
                file.seekg(static_cast<std::streamoff>(extra + (chunk_size & 1u)), std::ios::cur);
            } else if (chunk_size & 1u) {
                file.seekg(1, std::ios::cur);
            }
        } else if (std::memcmp(chunk_id, "data", 4) == 0) {
            if (!have_format || format_tag != 1 || channels != 1 || sample_rate != 16000 ||
                bits_per_sample != 16) {
                code = "audio_format_unsupported";
                return false;
            }
            if (chunk_size < 2 || chunk_size > 64u * 1024u * 1024u) {
                code = "audio_format_unsupported";
                return false;
            }
            size_t frames = chunk_size / 2u;
            std::vector<unsigned char> raw(chunk_size);
            if (!file.read(reinterpret_cast<char *>(raw.data()), static_cast<std::streamsize>(chunk_size))) {
                code = "audio_unreadable";
                return false;
            }
            samples.resize(frames);
            for (size_t i = 0; i < frames; ++i) {
                int16_t s = static_cast<int16_t>(read_u16_le(raw.data() + i * 2));
                samples[i] = static_cast<float>(s) / 32768.0f;
            }
            have_data = true;
            break;
        } else {
            file.seekg(static_cast<std::streamoff>(chunk_size + (chunk_size & 1u)), std::ios::cur);
        }
    }

    if (!have_format) {
        code = "audio_invalid_wav";
        return false;
    }
    if (!have_data || samples.empty()) {
        code = "audio_empty";
        return false;
    }
    return true;
}

bool valid_language_code(const std::string & language) {
    if (language.empty() || language.size() > 16) {
        return false;
    }
    return std::all_of(language.begin(), language.end(), [](unsigned char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
               c == '-' || c == '_';
    });
}

// Keep in step with SpokenLanguage::fills_speech_windows in crates/hewn-core/src/lang.rs.
bool writes_many_tokens(const std::string & language) {
    static const char * const languages[] = {"hi", "kn", "bn", "ta", "te", "ml", "mr", "gu", "pa", "ne"};
    return std::any_of(std::begin(languages), std::end(languages), [&](const char * l) { return language == l; });
}

// The tokens of the last segment.
std::vector<whisper_token> last_tokens(whisper_state * state) {
    std::vector<whisper_token> tokens;
    const int segment = whisper_full_n_segments_from_state(state) - 1;
    for (int i = 0; segment >= 0 && i < whisper_full_n_tokens_from_state(state, segment); ++i) {
        tokens.push_back(whisper_full_get_token_id_from_state(state, segment, i));
    }
    return tokens;
}

// Whether Whisper stopped because its text was full, and not because the speech ended.
bool is_cut_off(whisper_context * ctx, const std::vector<whisper_token> & tokens) {
    return static_cast<int>(tokens.size()) >= whisper_n_text_ctx(ctx) / 2 - 8 && tokens.back() != whisper_token_eot(ctx);
}

// Whether the text ends with the same words three times. Short repeats, such as "no, no, no", are
// real speech.
bool ends_in_loop(whisper_context * ctx, std::vector<whisper_token> tokens) {
    if (!tokens.empty() && tokens.back() == whisper_token_eot(ctx)) {
        tokens.pop_back();
    }
    for (size_t length = 8; length * 3 <= tokens.size(); ++length) {
        if (std::equal(tokens.end() - 2 * length, tokens.end(), tokens.end() - 3 * length)) {
            return true;
        }
    }
    return false;
}

// Reads stdin on its own thread, so that a cancel line arrives while a request is running.
class RequestReader {
public:
    RequestReader() : thread_([this] { read(); }) {}
    // The thread ends at the end of stdin or after a shutdown request, and main ends only then.
    ~RequestReader() { thread_.join(); }

    bool next(json & request) {
        std::unique_lock<std::mutex> lock(mutex_);
        ready_.wait(lock, [this] { return !requests_.empty() || ended_; });
        if (requests_.empty()) {
            return false;
        }
        request = std::move(requests_.front());
        requests_.pop_front();
        return true;
    }

    bool is_cancelled(uint64_t id) const { return id != 0 && cancelled_id_.load() == id; }

private:
    void read() {
        std::string line;
        while (std::getline(std::cin, line)) {
            if (line.empty()) {
                continue;
            }
            // Without exceptions, a line that is not JSON becomes a value that is not an object.
            json request = json::parse(line, nullptr, false);
            std::string type;
            if (request.is_object() && request.contains("type") && request["type"].is_string()) {
                type = request["type"];
            }
            if (type == "cancel") {
                if (request.contains("id") && request["id"].is_number_unsigned()) {
                    cancelled_id_ = request["id"].get<uint64_t>();
                }
                continue;
            }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                requests_.push_back(std::move(request));
            }
            ready_.notify_one();
            if (type == "shutdown") {
                break;
            }
        }
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ended_ = true;
        }
        ready_.notify_one();
    }

    std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<json> requests_;
    bool ended_ = false;
    std::atomic<uint64_t> cancelled_id_{0};
    std::thread thread_;
};

struct RunningRequest {
    const RequestReader & reader;
    uint64_t id;

    static bool is_cancelled(void * data) {
        const auto * running = static_cast<const RunningRequest *>(data);
        return running->reader.is_cancelled(running->id);
    }
};

// Both kinds of model file start with the same magic number, then with the size of the vocabulary.
// Whisper has 51864 tokens or more, Parakeet has 8192 or fewer.
// Keep in step with is_parakeet_bin in crates/hewn-runtime/src/gguf.rs.
bool is_parakeet_file(const std::string & path) {
    std::ifstream file = open_binary(path);
    unsigned char header[8];
    if (!file.read(reinterpret_cast<char *>(header), sizeof(header))) {
        return false;
    }
    const uint32_t vocabulary = read_u32_le(header + 4);
    return std::memcmp(header, "lmgg", 4) == 0 && vocabulary > 0 && vocabulary < 51864;
}

// Returns the code of the error, or null when `text` is the transcript.
const char * run_parakeet(
    parakeet_context * ctx,
    std::vector<float> pcm,
    int threads,
    bool stoppable,
    RunningRequest & running,
    std::string & text) {
    // In a second or less of silence or noise, Parakeet hears "Yeah." or "Mm-hmm.". With silence
    // after it, it hears nothing, and short words stay right.
    pcm.resize(std::max(pcm.size(), size_t{2 * PARAKEET_SAMPLE_RATE}));
    // A new state would take as long as the transcription itself. Without context, the model clears
    // what the last request left.
    parakeet_full_params params = parakeet_full_default_params(PARAKEET_SAMPLING_GREEDY);
    params.no_context = true;
    params.n_threads = threads;
    if (stoppable) {
        params.abort_callback = RunningRequest::is_cancelled;
        params.abort_callback_user_data = &running;
    }
    if (parakeet_full(ctx, params, pcm.data(), static_cast<int>(pcm.size())) != 0) {
        return RunningRequest::is_cancelled(&running) ? "cancelled" : "inference_failed";
    }
    for (int i = 0; i < parakeet_full_n_segments(ctx); ++i) {
        const char * segment = parakeet_full_get_segment_text(ctx, i);
        if (segment != nullptr) {
            text += segment;
        }
    }
    return nullptr;
}

struct StateGuard {
    whisper_state * state = nullptr;
    ~StateGuard() {
        if (state != nullptr) {
            whisper_free_state(state);
        }
    }
};

} // namespace

#ifdef HEWN_TINYASR
#include "tinyasr/recognizer.hpp"
#endif

int main() {
#ifdef HEWN_TINYASR
    TinyModels tiny(nullptr, tinyasr_free);
#endif
    bool tiny_loaded = false;
    std::ios::sync_with_stdio(false);
    std::cin.tie(nullptr);
    whisper_log_set(quiet_log_callback, nullptr);
    parakeet_log_set(quiet_log_callback, nullptr);
    ggml_backend_load_all();

    // At most one of them is loaded.
    whisper_context * ctx = nullptr;
    parakeet_context * parakeet = nullptr;
    uint64_t next_id = 1;
    RequestReader reader;
    json request;
    while (reader.next(request)) {
        if (!request.is_object()) {
            respond(error_reply(0, "invalid_json", "invalid request"));
            continue;
        }
        uint64_t id = 0;
        try {
            // A wrongly typed field throws, so read these inside the handler too.
            id = request.value("id", next_id);
            std::string type = request.value("type", "");
            if (type == "shutdown") {
                respond(json{
                    {"type", "shutdown"},
                    {"id", id},
                    {"ok", true},
                });
                break;
            }
            if (type == "load") {
                std::string model_path = request.value("model", "");
                if (model_path.empty()) {
                    respond(error_reply(id, "model_path_missing", "model path is required"));
                    continue;
                }
                if (ctx != nullptr) {
                    whisper_free(ctx);
                    ctx = nullptr;
                }
                if (parakeet != nullptr) {
                    parakeet_free(parakeet);
                    parakeet = nullptr;
                }
#ifdef HEWN_TINYASR
                tiny.reset();
                tiny_loaded = false;
                if (request.contains("tinyVad")) {
                    auto started = std::chrono::steady_clock::now();
                    tiny.reset(load_tiny(model_path, request.at("tinyVad").get<std::string>()));
                    tiny_loaded = tiny != nullptr;
                    respond(!tiny_loaded
                        ? error_reply(id, "model_load_failed", "failed to load TinyASR")
                        : json{{"type", "ready"}, {"id", id}, {"ok", true}, {"modelLoadMs", elapsed_ms(started)}});
                    continue;
                }
#endif
                if (is_parakeet_file(model_path)) {
                    auto started = std::chrono::steady_clock::now();
                    parakeet = parakeet_init_from_file_with_params(
                        model_path.c_str(), parakeet_context_default_params());
                    respond(parakeet == nullptr
                        ? error_reply(id, "model_load_failed", "failed to initialize local speech model")
                        : json{{"type", "ready"}, {"id", id}, {"ok", true}, {"modelLoadMs", elapsed_ms(started)}});
                    continue;
                }

                whisper_context_params cparams = whisper_context_default_params();
                cparams.use_gpu = true;
                cparams.flash_attn = true;
                auto started = std::chrono::steady_clock::now();
                // Each transcribe request allocates a fresh whisper_state, so skip the unused
                // default state allocated by whisper_init_from_file_with_params().
                ctx = whisper_init_from_file_with_params_no_state(model_path.c_str(), cparams);
                uint64_t load_ms = elapsed_ms(started);
                if (ctx == nullptr) {
                    respond(error_reply(id, "model_load_failed", "failed to initialize local speech model"));
                    continue;
                }
                respond(json{
                    {"type", "ready"},
                    {"id", id},
                    {"ok", true},
                    {"modelLoadMs", load_ms},
                });
                continue;
            }

            if (type == "transcribe") {
                if (!tiny_loaded && ctx == nullptr && parakeet == nullptr) {
                    respond(error_reply(id, "model_not_loaded", "speech model is not loaded"));
                    continue;
                }
                std::string wav_path = request.value("wav", "");
                std::string language = request.value("language", "auto");
                std::string task = request.value("task", "transcribe");
                int threads = request.value("threads", 4);
                if (wav_path.empty()) {
                    respond(error_reply(id, "audio_path_missing", "audio path is required"));
                    continue;
                }
                if (!valid_language_code(language) ||
                    (language != "auto" && whisper_lang_id(language.c_str()) < 0)) {
                    respond(error_reply(id, "language_invalid", "invalid language code"));
                    continue;
                }
                if (task != "transcribe" && task != "translateToEnglish") {
                    respond(error_reply(id, "task_invalid", "invalid speech task"));
                    continue;
                }
                if (parakeet != nullptr && (language != "en" || task != "transcribe")) {
                    respond(error_reply(id, "english_only", "this speech model only transcribes English"));
                    continue;
                }
                threads = std::max(1, std::min(threads, 64));

                std::vector<float> pcm;
                const char * wav_code = "audio_invalid_wav";
                if (!read_hewn_wav(wav_path, pcm, wav_code)) {
                    respond(error_reply(id, wav_code, "audio could not be read"));
                    continue;
                }

                RunningRequest running{reader, id};
                const bool stoppable = request.value("stoppable", false);
                if (tiny_loaded || parakeet != nullptr) {
                    std::string text;
                    auto started = std::chrono::steady_clock::now();
                    const char * failure;
#ifdef HEWN_TINYASR
                    if (tiny_loaded) {
                        failure = task == "transcribe"
                            ? run_tiny(tiny.get(), pcm, language, threads, stoppable, running, text)
                            : "task_invalid";
                    } else
#endif
                    failure = run_parakeet(parakeet, pcm, threads, stoppable, running, text);
                    if (failure != nullptr) {
                        respond(error_reply(id, failure, "speech request did not finish"));
                        continue;
                    }
                    respond(json{
                        {"type", "result"},
                        {"id", id},
                        {"ok", true},
                        {"text", text},
                        {"detectedLanguage", nullptr},
                        {"timings", {{"inferenceMs", elapsed_ms(started)}}},
                    });
                    continue;
                }

                StateGuard state_guard;
                state_guard.state = whisper_init_state(ctx);
                if (state_guard.state == nullptr) {
                    respond(error_reply(id, "state_init_failed", "could not create fresh decoding state"));
                    continue;
                }

                // Same search as whisper-cli's default. Greedy decoding is faster, but turned
                // "I did not sleep well" into its opposite in Kannada.
                whisper_full_params wparams =
                    whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH);
                wparams.n_threads = threads;
                wparams.translate = task == "translateToEnglish";
                wparams.language = language.c_str();
                wparams.detect_language = false;
                wparams.no_context = true;
                wparams.no_timestamps = true;
                wparams.single_segment = false;
                wparams.print_special = false;
                wparams.print_progress = false;
                wparams.print_realtime = false;
                wparams.print_timestamps = false;
                wparams.token_timestamps = false;
                wparams.temperature = 0.0f;
                wparams.temperature_inc = 0.2f;
                wparams.entropy_thold = 2.4f;
                wparams.logprob_thold = -1.0f;
                wparams.no_speech_thold = 0.6f;
                wparams.thold_pt = 0.01f;
                wparams.max_len = 0;
                wparams.audio_ctx = 0;
                wparams.suppress_blank = true;
                wparams.suppress_nst = false;
                if (writes_many_tokens(language)) {
                    // Whisper takes a low variety of tokens for a repetition loop and starts again
                    // at a higher temperature, which is slow and drops or invents words. In these
                    // scripts every second token is the same one, so normal text is below the
                    // default. ends_in_loop finds the longer loops that this lets through.
                    wparams.entropy_thold = 1.8f;
                    // A text that does not fit is no loop either. Stop just before the limit where
                    // Whisper would try it five more times; Afterquill splits the audio instead.
                    wparams.max_tokens = whisper_n_text_ctx(ctx) / 2 - 6;
                }

                // Whisper asks before each decoder step, and between encoder layers (see CMakeLists.txt).
                // The latter costs 2 %, so only requests that may well be cancelled have it.
                if (stoppable) {
                    wparams.abort_callback = RunningRequest::is_cancelled;
                    wparams.abort_callback_user_data = &running;
                }

                auto started = std::chrono::steady_clock::now();
                int rc = whisper_full_with_state(
                    ctx,
                    state_guard.state,
                    wparams,
                    pcm.data(),
                    static_cast<int>(pcm.size()));
                uint64_t inference_ms = elapsed_ms(started);
                if (rc != 0 && reader.is_cancelled(id)) {
                    respond(error_reply(id, "cancelled", "request was cancelled"));
                    continue;
                }
                if (rc != 0) {
                    respond(error_reply(id, "inference_failed", "local inference failed"));
                    continue;
                }

                std::string text;
                int n_segments = whisper_full_n_segments_from_state(state_guard.state);
                for (int i = 0; i < n_segments; ++i) {
                    const char * segment = whisper_full_get_segment_text_from_state(state_guard.state, i);
                    if (segment != nullptr) {
                        text += segment;
                    }
                }
                const std::vector<whisper_token> tokens = last_tokens(state_guard.state);
                if (is_cut_off(ctx, tokens) || (writes_many_tokens(language) && ends_in_loop(ctx, tokens))) {
                    text += "\xEF\xBF\xBD"; // U+FFFD. dictation.rs then tries shorter windows.
                }
                std::string detected_language;
                if (language == "auto") {
                    int lang_id = whisper_full_lang_id_from_state(state_guard.state);
                    if (lang_id >= 0) {
                        const char * lang = whisper_lang_str(lang_id);
                        if (lang != nullptr) {
                            detected_language = lang;
                        }
                    }
                }
                respond(json{
                    {"type", "result"},
                    {"id", id},
                    {"ok", true},
                    {"text", text},
                    {"detectedLanguage", detected_language.empty() ? json(nullptr) : json(detected_language)},
                    {"timings", {{"inferenceMs", inference_ms}}},
                });
                continue;
            }

            respond(error_reply(id, "unknown_request", "unknown request type"));
        } catch (const std::exception &) {
            respond(error_reply(id, "internal_error", "speech helper request failed"));
        }
    }

    if (ctx != nullptr) {
        whisper_free(ctx);
        ctx = nullptr;
    }
    if (parakeet != nullptr) {
        parakeet_free(parakeet);
        parakeet = nullptr;
    }
    return 0;
}
