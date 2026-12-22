/*
 * Tesseract language data compiled into the binary (languages.txt), for the
 * ocr filter. Built by deps.sh as a static library.
 */

#ifndef SCRYER_TESSDATA_H
#define SCRYER_TESSDATA_H

#include <tesseract/capi.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * As TessBaseAPIInit3, reading every language from the compiled-in data and
 * none from disk. A language of the "+"-separated list that is not compiled
 * in is left out with a message. Returns 0, or -1 when none could be loaded.
 */
int scryer_tessdata_init(TessBaseAPI *handle, const char *language);

#ifdef __cplusplus
}
#endif

#endif /* SCRYER_TESSDATA_H */
