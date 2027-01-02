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
