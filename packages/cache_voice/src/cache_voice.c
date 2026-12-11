// Cache voice: espeak-ng phoneme bridge. See cache_voice.h.
//
// Copyright (C) 2026 Happy Little LLC. Licensed under the GNU Affero General Public License, version 3 or (at your
// option) any later version.
//
// Ported from piper1-gpl v1.9.0 (https://github.com/OHF-Voice/piper1-gpl), src/piper_tts/espeakbridge.c, which is licensed
// under GPL-3.0 (that file: "Partially written by ChatGPT 2025-Jul-09"). The Python module glue is replaced by a plain C
// API: initialize -> cv_init (the same "initialise once per data directory" rule), set_voice -> the second half of cv_init,
// get_phonemes -> cv_phonemize plus accessors and an explicit free. The clause terminator constants and the
// espeak_TextToPhonemesWithTerminator loop are the original's.
#include "cache_voice.h"

#include <espeak-ng/speak_lib.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#if defined(__ANDROID__)
#include <malloc.h>
#ifndef M_PURGE
#define M_PURGE (-101)
#endif
#ifndef M_PURGE_ALL
#define M_PURGE_ALL (-104)
#endif
#elif defined(__APPLE__)
#include <malloc/malloc.h>
#elif defined(__GLIBC__)
#include <malloc.h>
#endif

#define CLAUSE_INTONATION_FULL_STOP 0x00000000
#define CLAUSE_INTONATION_COMMA 0x00001000
#define CLAUSE_INTONATION_QUESTION 0x00002000
#define CLAUSE_INTONATION_EXCLAMATION 0x00003000

#define CLAUSE_TYPE_CLAUSE 0x00040000
#define CLAUSE_TYPE_SENTENCE 0x00080000

#define CLAUSE_PERIOD (40 | CLAUSE_INTONATION_FULL_STOP | CLAUSE_TYPE_SENTENCE)
#define CLAUSE_COMMA (20 | CLAUSE_INTONATION_COMMA | CLAUSE_TYPE_CLAUSE)
#define CLAUSE_QUESTION (40 | CLAUSE_INTONATION_QUESTION | CLAUSE_TYPE_SENTENCE)
#define CLAUSE_EXCLAMATION (45 | CLAUSE_INTONATION_EXCLAMATION | CLAUSE_TYPE_SENTENCE)
#define CLAUSE_COLON (30 | CLAUSE_INTONATION_FULL_STOP | CLAUSE_TYPE_CLAUSE)
#define CLAUSE_SEMICOLON (30 | CLAUSE_INTONATION_COMMA | CLAUSE_TYPE_CLAUSE)

typedef struct {
  char *phonemes;
  const char *terminator;  // a string literal
  int end_of_sentence;
} cv_clause;

struct cv_clauses {
  cv_clause *items;
  int count;
  int cap;
};

// Held around every call into espeak-ng (it keeps process-global state, the current voice included).
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
// Data directory espeak-ng was initialised with, or NULL before the first successful cv_init.
static char *g_data_dir = NULL;

int cv_init(const char *data_dir, const char *voice) {
  if (data_dir == NULL || voice == NULL) return -1;
  pthread_mutex_lock(&g_lock);
  int rc = 0;
  // espeak_Initialize must not run twice for the same data: a second call frees and reloads the phoneme tables while
  // the current voice still points into the old ones (the original's comment). So: once per data directory, and the old
  // state is torn down before switching to another.
  if (g_data_dir != NULL && strcmp(g_data_dir, data_dir) != 0) {
    espeak_Terminate();
    free(g_data_dir);
    g_data_dir = NULL;
  }
  if (g_data_dir == NULL) {
    char *copy = strdup(data_dir);
    if (copy == NULL) {
      rc = -3;
    } else if (espeak_Initialize(AUDIO_OUTPUT_SYNCHRONOUS, 0, data_dir, 0) < 0) {
      free(copy);
      rc = -1;
    } else {
      g_data_dir = copy;
    }
  }
  if (rc == 0 && espeak_SetVoiceByName(voice) != EE_OK) rc = -2;
  pthread_mutex_unlock(&g_lock);
  return rc;
}

static int push(cv_clauses *c, const char *phonemes, const char *terminator, int eos) {
  if (c->count == c->cap) {
    int ncap = c->cap ? c->cap * 2 : 8;
    cv_clause *n = realloc(c->items, (size_t)ncap * sizeof(cv_clause));
    if (n == NULL) return -1;
    c->items = n;
    c->cap = ncap;
  }
  char *ph = strdup(phonemes);
  if (ph == NULL) return -1;
  c->items[c->count].phonemes = ph;
  c->items[c->count].terminator = terminator;
  c->items[c->count].end_of_sentence = eos;
  c->count++;
  return 0;
}

cv_clauses *cv_phonemize(const char *text_in) {
  if (text_in == NULL) return NULL;
  cv_clauses *out = calloc(1, sizeof(cv_clauses));
  if (out == NULL) return NULL;
  pthread_mutex_lock(&g_lock);
  if (g_data_dir == NULL) {
    pthread_mutex_unlock(&g_lock);
    free(out);
    return NULL;
  }
  // espeak-ng advances the pointer it is given, so it gets its own copy of the text.
  char *copy = strdup(text_in);
  if (copy == NULL) {
    pthread_mutex_unlock(&g_lock);
    free(out);
    return NULL;
  }
  const char *text = copy;
  int failed = 0;

  while (text != NULL) {
    int terminator = 0;
    const char *terminator_str = "";

    const char *phonemes = espeak_TextToPhonemesWithTerminator((const void **)&text, espeakCHARS_AUTO,
                                                                espeakPHONEMES_IPA, &terminator);

    // Categorize terminator
    terminator &= 0x000FFFFF;

    if (terminator == CLAUSE_PERIOD) {
      terminator_str = ".";
    } else if (terminator == CLAUSE_QUESTION) {
      terminator_str = "?";
    } else if (terminator == CLAUSE_EXCLAMATION) {
      terminator_str = "!";
    } else if (terminator == CLAUSE_COMMA) {
      terminator_str = ",";
    } else if (terminator == CLAUSE_COLON) {
      terminator_str = ":";
    } else if (terminator == CLAUSE_SEMICOLON) {
      terminator_str = ";";
    }

    if (push(out, phonemes ? phonemes : "", terminator_str,
             (terminator & CLAUSE_TYPE_SENTENCE) == CLAUSE_TYPE_SENTENCE ? 1 : 0) != 0) {
      failed = 1;
      break;
    }
  }
  pthread_mutex_unlock(&g_lock);
  free(copy);
  if (failed) {
    cv_clauses_free(out);
    return NULL;
  }
  return out;
}

int cv_clauses_count(const cv_clauses *c) { return c ? c->count : 0; }

const char *cv_clauses_phonemes(const cv_clauses *c, int i) {
  return (c && i >= 0 && i < c->count) ? c->items[i].phonemes : "";
}

const char *cv_clauses_terminator(const cv_clauses *c, int i) {
  return (c && i >= 0 && i < c->count) ? c->items[i].terminator : "";
}

int cv_clauses_end_of_sentence(const cv_clauses *c, int i) {
  return (c && i >= 0 && i < c->count) ? c->items[i].end_of_sentence : 0;
}

void cv_clauses_free(cv_clauses *c) {
  if (c == NULL) return;
  for (int i = 0; i < c->count; i++) free(c->items[i].phonemes);
  free(c->items);
  free(c);
}

int cv_release_memory(int *purge_all, int *purge) {
  int a = -1, b = -1;  // -1: not attempted here
#if defined(__ANDROID__)
  // Scudo keeps freed memory cached. M_PURGE_ALL (API 34+) returns all of it to the kernel; where mallopt does not know it
  // (it returns 0), M_PURGE (API 28+) returns what it can. Both are tried and both results are reported (1 done, 0 refused).
  a = mallopt(M_PURGE_ALL, 0);
  b = mallopt(M_PURGE, 0);
#elif defined(__APPLE__)
  // Darwin: give freed pages of every malloc zone back to the kernel (goal 0 = as much as possible). Reported as the M_PURGE result.
  malloc_zone_pressure_relief(NULL, 0);
  a = 0;
  b = 1;
#elif defined(__GLIBC__)
  a = malloc_trim(0);
#endif
  if (purge_all != NULL) *purge_all = a;
  if (purge != NULL) *purge = b;
  return (a == 1 || b == 1) ? 1 : 0;
}

long long cv_heap_allocated(void) {
#if defined(__ANDROID__)
  // Bionic: mallinfo() has no API-level guard in the NDK header (malloc.h); its uordblks is the bytes in use.
  struct mallinfo mi = mallinfo();
  return (long long)mi.uordblks;
#elif defined(__APPLE__)
  return (long long)mstats().bytes_used;
#elif defined(__GLIBC__)
#if __GLIBC_PREREQ(2, 33)
  struct mallinfo2 mi = mallinfo2();
#else
  struct mallinfo mi = mallinfo();
#endif
  return (long long)(unsigned long long)mi.uordblks;
#else
  return -1;
#endif
}
