#include "FLACReader.h"
#define DR_FLAC_IMPLEMENTATION
#include "../../ThirdParty/dr_flac.h"

SAFLACReader *sa_flac_open(const char *path, uint32_t *rate, uint32_t *channels, uint64_t *frames) {
    drflac *f = drflac_open_file(path, NULL);
    if (!f) return NULL;
    *rate = f->sampleRate;
    *channels = f->channels;
    *frames = f->totalPCMFrameCount;
    return (SAFLACReader *)f;
}

uint32_t sa_flac_read(SAFLACReader *reader, float *samples, uint32_t frames) {
    return (uint32_t)drflac_read_pcm_frames_f32((drflac *)reader, frames, samples);
}

void sa_flac_close(SAFLACReader *reader) {
    drflac_close((drflac *)reader);
}

// Check before sample-rate conversion. Filename tags like "_DSD" are not evidence.
// Standard DoP alternates 05/FA in the high byte, synchronously on every channel.
int sa_flac_has_dop(const char *path) {
    drflac *f = drflac_open_file(path, NULL);
    if (!f) return 0;
    int detected = 0;
    if (f->bitsPerSample == 24 && f->sampleRate >= 176400 && f->channels >= 1 && f->channels <= 2) {
        drflac_int32 samples[512 * 2];
        unsigned run = 0, last = 0;
        for (unsigned block = 0; block < 8 && !detected; ++block) {
            unsigned count = (unsigned)drflac_read_pcm_frames_s32(f, 512, samples);
            for (unsigned i = 0; i < count; ++i) {
                unsigned marker = (uint32_t)samples[i*f->channels] >> 24;
                if ((marker != 0x05 && marker != 0xFA) ||
                    (f->channels == 2 && marker != ((uint32_t)samples[2*i+1] >> 24))) {
                    run = 0;
                    continue;
                }
                run = marker == last ? 1 : run + 1;
                last = marker;
                if (run >= 32) { detected = 1; break; }
            }
            if (count < 512) break;
        }
    }
    drflac_close(f);
    return detected;
}
