#ifndef CD_AUDIO_PROVIDER_H
#define CD_AUDIO_PROVIDER_H

#include "PlaybackSourceABI.h"

#ifdef __cplusplus
extern "C" {
#endif

/* The CD Audio provider's entry point. The app loads it from Contents/PlugIns; tests and the
   check tools link it directly so they exercise the same C boundary. */
__attribute__((visibility("default")))
const CDPSourceProviderV1 *cdplayer_source_provider_v1(void);

#ifdef __cplusplus
}
#endif

#endif
