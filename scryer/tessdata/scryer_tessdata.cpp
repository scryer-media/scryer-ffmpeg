/*
 * Tesseract language data compiled into the binary. deps.sh writes
 * scryer_tessdata_table.h, one LANGUAGE(code, size) line per language, and
 * the assembly file that holds the data.
 */

#include "scryer_tessdata.h"

#include <cstddef>
#include <cstring>
#include <vector>

#include <tesseract/baseapi.h>

#define LANGUAGE(code, size) extern "C" const char scryer_tessdata_##code[size];
#include "scryer_tessdata_table.h"
#undef LANGUAGE

namespace {

struct Language {
    const char *file;
    const char *data;
    std::size_t size;
};

const Language languages[] = {
#define LANGUAGE(code, size) {#code ".traineddata", scryer_tessdata_##code, size},
#include "scryer_tessdata_table.h"
#undef LANGUAGE
};

// Tesseract asks for "<folder>/<code>.traineddata".
bool read_language(const char *path, std::vector<char> *data)
{
    const char *slash = std::strrchr(path, '/');
    const char *file = slash ? slash + 1 : path;
    for (const Language &language : languages) {
        if (!std::strcmp(file, language.file)) {
            data->assign(language.data, language.data + language.size);
            return true;
        }
    }
    return false;
}

} // namespace

extern "C" int scryer_tessdata_init(TessBaseAPI *handle, const char *language)
{
    return handle->Init("/", 0, language, tesseract::OEM_DEFAULT, nullptr, 0,
                        nullptr, nullptr, false, read_language);
}
