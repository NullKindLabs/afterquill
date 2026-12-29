// Loaded only by the sandboxed macOS helper. Model blobs remain compressed on disk.
#include "tinyasr.h"
#include <memory>
#include <zlib.h>

using TinyModels = std::unique_ptr<tinyasr_models, decltype(&tinyasr_free)>;

static std::vector<uint8_t> read_weights(const std::string &path, size_t limit) {
    std::unique_ptr<gzFile_s, decltype(&gzclose)> file(gzopen(path.c_str(), "rb"), gzclose);
    if (!file) throw std::runtime_error("missing weights");
    std::vector<uint8_t> bytes;
    uint8_t buffer[65536];
    for (;;) {
        int n = gzread(file.get(), buffer, sizeof(buffer));
        if (n < 0 || bytes.size() + n > limit) throw std::runtime_error("invalid weights");
        if (!n) return bytes;
        bytes.insert(bytes.end(), buffer, buffer + n);
    }
}

static tinyasr_models *load_tiny(const std::string &path, const std::string &vad_path) {
    auto asr = read_weights(path, 128 << 20);
    auto vad = read_weights(vad_path, 8 << 20);
    return tinyasr_load(asr.data(), asr.size(), vad.data(), vad.size(), nullptr, 0);
}

static const char *run_tiny(tinyasr_models *models, const std::vector<float> &pcm,
                            const std::string &language, int threads, bool stoppable,
                            RunningRequest &running, std::string &text) {
    tinyasr_set_threads(models, std::min(threads, 4));
    std::unique_ptr<tinyasr_file, decltype(&tinyasr_file_free)> file(
        tinyasr_file_new(models, language.c_str(), 4, nullptr, 0), tinyasr_file_free);
    if (!file) return "language_invalid";
    auto drain = [&]() {
        while (const char *chunk = tinyasr_file_next(file.get())) {
            const auto words = json::parse(chunk);
            for (const auto &word : words) {
                if (!text.empty()) text += ' ';
                text += word.at("text").get<std::string>();
            }
        }
    };
    for (size_t offset = 0; offset < pcm.size(); offset += 16000) {
        if (stoppable && RunningRequest::is_cancelled(&running)) return "cancelled";
        tinyasr_file_push(file.get(), pcm.data() + offset, std::min<size_t>(16000, pcm.size() - offset));
        drain();
    }
    tinyasr_file_finish(file.get());
    drain();
    return stoppable && RunningRequest::is_cancelled(&running) ? "cancelled" : nullptr;
}
