// Cache voice: a small C API over espeak-ng that turns text into IPA phonemes, clause by clause.
// It is the part of Piper's phonemizer that needs C: what piper1-gpl v1.9.0 src/piper_tts/espeakbridge.c
// get_phonemes() does. The rest (clause joining, vowel clusters, ids) is in Dart, in lib/.
//
// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your
// option) any later version. Ported from piper1-gpl (https://github.com/OHF-Voice/piper1-gpl), src/piper_tts/espeakbridge.c,
// which is licensed under GPL-3.0; espeak-ng (third_party/espeak-ng) is GPL-3.0-or-later.
//
// Typical use: cv_init(data_dir, "en-us") once (it may be repeated: it only re-initialises espeak-ng when the data
// directory changes), then for each text cv_phonemize -> read the clauses -> cv_clauses_free.
// All functions are thread-safe (one lock; espeak-ng keeps process-global state).
#ifndef CACHE_VOICE_H
#define CACHE_VOICE_H

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define CV_API __declspec(dllexport)
#else
#define CV_API __attribute__((visibility("default")))
#endif

typedef struct cv_clauses cv_clauses;

// Initialises espeak-ng with the directory that holds espeak-ng-data's files (en_dict, phontab, ... a real folder),
// then selects the voice by name (for example "en-us"). Returns 0, or a negative error:
// -1 data directory missing or espeak-ng failed to initialise, -2 voice not found, -3 out of memory.
CV_API int cv_init(const char *data_dir, const char *voice);

// Phonemes of a UTF-8 text with the voice set by cv_init. Returns NULL when cv_init has not succeeded or on out of memory.
// Free the result with cv_clauses_free.
CV_API cv_clauses *cv_phonemize(const char *text);

// Number of clauses (an empty text gives 0).
CV_API int cv_clauses_count(const cv_clauses *c);
// IPA phonemes of clause i (UTF-8, owned by c; includes espeak-ng's "(lang)" switch marks).
CV_API const char *cv_clauses_phonemes(const cv_clauses *c, int i);
// The clause terminator as text: "." "?" "!" "," ":" ";" or "" (none of those).
CV_API const char *cv_clauses_terminator(const cv_clauses *c, int i);
// 1 when clause i ends a sentence, else 0.
CV_API int cv_clauses_end_of_sentence(const cv_clauses *c, int i);

// Frees a result from cv_phonemize (NULL is allowed).
CV_API void cv_clauses_free(cv_clauses *c);

// Asks the C allocator to give freed memory back to the operating system (Android: mallopt M_PURGE_ALL and M_PURGE; glibc:
// malloc_trim(0); Apple: malloc_zone_pressure_relief, reported as M_PURGE; elsewhere nothing). For after a large model has been freed. *purge_all and *purge (each may be NULL) get the
// return code of M_PURGE_ALL (glibc: of malloc_trim) and of M_PURGE: 1 done, 0 refused, -1 not attempted on this platform.
// Returns 1 when either did something, else 0.
CV_API int cv_release_memory(int *purge_all, int *purge);

// Bytes the C allocator has allocated and not freed (Android: mallinfo().uordblks; glibc: mallinfo2().uordblks; Apple: mstats().bytes_used), or -1 where
// that is not known. For logging.
CV_API long long cv_heap_allocated(void);

#ifdef __cplusplus
}
#endif
#endif
