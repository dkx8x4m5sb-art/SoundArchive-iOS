#pragma once
#include <stdint.h>

typedef struct SAFLACReader SAFLACReader;
SAFLACReader *sa_flac_open(const char *path, uint32_t *rate, uint32_t *channels, uint64_t *frames);
uint32_t sa_flac_read(SAFLACReader *reader, float *samples, uint32_t frames);
void sa_flac_close(SAFLACReader *reader);
int sa_flac_has_dop(const char *path);
