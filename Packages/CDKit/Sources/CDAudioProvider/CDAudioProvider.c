#include "CDAudioProvider.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* Red Book stereo: 2,352-byte sectors of 588 frames, two Int16 samples per frame. */
#define FRAMES_PER_SECTOR 588u
#define CHANNELS 2u
#define SAMPLES_PER_SECTOR (FRAMES_PER_SECTOR * CHANNELS)
#define BYTES_PER_FRAME (CHANNELS * sizeof(int16_t))

typedef struct {
    uint32_t number;
    uint64_t first_sector;
    uint64_t start_frame;
    uint64_t frame_count;
} Track;

/* The host serializes every call for a handle, so the source needs no lock. */
typedef struct {
    CDPHostServicesV1 host;
    uint8_t media_id[16];
    uint64_t generation;
    uint32_t track_count;
    uint64_t total_frames;
    Track tracks[CDP_CD_TOC_MAX_TRACKS];
    CDPTrackTimelineEntryV1 timeline[CDP_CD_TOC_MAX_TRACKS];
    uint64_t cursor;
    bool prepared;
    int16_t samples[CDP_CD_AUDIO_MAX_SECTORS_PER_READ * SAMPLES_PER_SECTOR];
} Source;

static int32_t fail(CDPErrorV1 *error, int32_t code, const char *message) {
    if (error != NULL) {
        error->struct_size = (uint32_t)sizeof(*error);
        error->code = code;
        error->system_code = 0;
        snprintf(error->message, sizeof(error->message), "%s", message);
    }
    return code;
}

static bool media_is_valid(const CDPMediaFactsV1 *media) {
    return media != NULL && media->struct_size >= sizeof(*media);
}

static bool provider_supports(const CDPMediaFactsV1 *media) {
    return media->kind == CDP_MEDIA_AUDIO_CD && media->audio_track_count > 0;
}

static bool host_is_usable(const CDPHostServicesV1 *host) {
    return host != NULL &&
        host->struct_size >= sizeof(*host) &&
        host->abi_version == (uint32_t)CDP_SOURCE_ABI_VERSION_V1 &&
        host->is_media_current != NULL &&
        host->get_cd_table_of_contents != NULL &&
        host->read_cd_audio != NULL;
}

static int32_t check_media(const Source *source, CDPErrorV1 *error) {
    if (!source->host.is_media_current(source->host.context, source->media_id, source->generation)) {
        return fail(error, CDP_ERROR_MEDIA_CHANGED, "The disc changed during playback.");
    }
    return CDP_ERROR_NONE;
}

static int32_t provider_match(
    void *context, const CDPMediaFactsV1 *media, CDPProviderMatchV1 *result, CDPErrorV1 *error
) {
    (void)context;
    if (!media_is_valid(media) || result == NULL || result->struct_size < sizeof(*result)) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The match request is malformed.");
    }
    bool supported = provider_supports(media);
    result->disposition = supported ? CDP_MATCH_POSSIBLE : CDP_MATCH_NONE;
    result->capabilities = supported ? CDP_CAPABILITY_SEEK : 0;
    return CDP_ERROR_NONE;
}

/* Lays the audio tracks back to back from frame zero, like the host's disc timeline. */
static int32_t build_timeline(Source *source, const CDPCDTableOfContentsV1 *table, CDPErrorV1 *error) {
    if (table->struct_size < sizeof(*table) || table->track_count > CDP_CD_TOC_MAX_TRACKS) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD table of contents has too many tracks.");
    }
    uint32_t previous = 0;
    uint64_t start_frame = 0;
    for (uint32_t index = 0; index < table->track_count; index++) {
        const CDPCDTrackEntryV1 *entry = &table->tracks[index];
        if (entry->track_number <= previous || entry->track_number > CDP_CD_TOC_MAX_TRACKS) {
            return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD table of contents is out of order.");
        }
        previous = entry->track_number;
        if ((entry->flags & CDP_CD_TRACK_AUDIO) == 0) continue;
        if ((entry->flags & CDP_CD_TRACK_FOUR_CHANNEL) != 0) {
            return fail(error, CDP_ERROR_UNSUPPORTED_MEDIA, "The CD provider does not support this disc.");
        }
        if (entry->sector_count == 0 || entry->sector_count > UINT64_MAX / FRAMES_PER_SECTOR ||
            entry->sector_count * FRAMES_PER_SECTOR > UINT64_MAX - start_frame) {
            return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD table of contents has an invalid track.");
        }
        uint64_t frames = entry->sector_count * FRAMES_PER_SECTOR;
        source->tracks[source->track_count] = (Track){
            .number = entry->track_number, .first_sector = entry->start_sector,
            .start_frame = start_frame, .frame_count = frames
        };
        source->timeline[source->track_count] = (CDPTrackTimelineEntryV1){
            .track_number = entry->track_number, .start_frame = start_frame, .frame_count = frames
        };
        source->track_count++;
        start_frame += frames;
    }
    if (source->track_count == 0) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "Timeline must contain at least one track.");
    }
    source->total_frames = start_frame;
    return CDP_ERROR_NONE;
}

static int32_t provider_open(
    void *context, const CDPMediaFactsV1 *media, const CDPHostServicesV1 *host,
    void **source_handle, CDPErrorV1 *error
) {
    (void)context;
    if (source_handle == NULL || !media_is_valid(media)) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The open request is malformed.");
    }
    *source_handle = NULL;
    if (!host_is_usable(host)) {
        return fail(error, CDP_ERROR_UNSUPPORTED_SERVICE, "The host does not provide CD audio services.");
    }
    if (!provider_supports(media)) {
        return fail(error, CDP_ERROR_UNSUPPORTED_MEDIA, "The CD provider does not support this disc.");
    }
    if (!host->is_media_current(host->context, media->media_id, media->generation)) {
        return fail(error, CDP_ERROR_MEDIA_CHANGED, "The disc changed before playback.");
    }
    Source *source = calloc(1, sizeof(*source));
    CDPCDTableOfContentsV1 *table = calloc(1, sizeof(*table));
    if (source == NULL || table == NULL) {
        free(source);
        free(table);
        return fail(error, CDP_ERROR_INTERNAL, "The CD provider is out of memory.");
    }
    source->host = *host;
    memcpy(source->media_id, media->media_id, sizeof(source->media_id));
    source->generation = media->generation;
    table->struct_size = (uint32_t)sizeof(*table);
    int32_t status = host->get_cd_table_of_contents(host->context, table, error);
    if (status == CDP_ERROR_NONE) status = build_timeline(source, table, error);
    free(table);
    if (status != CDP_ERROR_NONE) {
        free(source);
        return status;
    }
    *source_handle = source;
    return CDP_ERROR_NONE;
}

static int32_t source_info(void *handle, CDPSourceInfoV1 *result, CDPErrorV1 *error) {
    const Source *source = handle;
    if (source == NULL || result == NULL || result->struct_size < sizeof(*result)) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The source information request is malformed.");
    }
    result->track_count = source->track_count;
    result->total_frames = source->total_frames;
    result->format = (CDPPCMFormatV1){
        .struct_size = (uint32_t)sizeof(CDPPCMFormatV1),
        .sample_rate_hz = 44100,
        .sample_encoding = CDP_SAMPLE_SIGNED_INTEGER,
        .channel_order = CDP_CHANNELS_STEREO_INTERLEAVED_LR,
        .container_bits = 16,
        .valid_bits = 16,
        .valid_bits_alignment = CDP_VALID_BITS_LEAST_SIGNIFICANT,
        .byte_order = CDP_BYTE_ORDER_LITTLE_ENDIAN
    };
    result->tracks = source->timeline;
    return CDP_ERROR_NONE;
}

static int32_t move_to(Source *source, uint64_t frame, CDPErrorV1 *error) {
    if (source == NULL) return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD source handle is missing.");
    int32_t status = check_media(source, error);
    if (status != CDP_ERROR_NONE) return status;
    if (frame > source->total_frames) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The PCM frame request is outside the disc.");
    }
    source->cursor = frame;
    return CDP_ERROR_NONE;
}

static int32_t source_prepare(void *handle, uint64_t start_frame, CDPErrorV1 *error) {
    Source *source = handle;
    int32_t status = move_to(source, start_frame, error);
    if (status == CDP_ERROR_NONE) source->prepared = true;
    return status;
}

static int32_t source_seek(void *handle, uint64_t frame, CDPErrorV1 *error) {
    return move_to(handle, frame, error);
}

static const Track *track_at(const Source *source, uint64_t frame) {
    for (uint32_t index = 0; index < source->track_count; index++) {
        const Track *track = &source->tracks[index];
        if (frame >= track->start_frame && frame - track->start_frame < track->frame_count) return track;
    }
    return NULL;
}

static int32_t source_read(
    void *handle, const CDPReadRequestV1 *request, uint32_t max_frames,
    void *destination, size_t destination_capacity, CDPReadResultV1 *result, CDPErrorV1 *error
) {
    Source *source = handle;
    if (source == NULL || request == NULL || request->struct_size < sizeof(*request) ||
        result == NULL || result->struct_size < sizeof(*result)) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The read request is malformed.");
    }
    if (!source->prepared) return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD source is not prepared.");
    int32_t status = check_media(source, error);
    if (status != CDP_ERROR_NONE) return status;
    if (max_frames == 0) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The requested frame count must be positive.");
    }
    uint64_t frame = source->cursor;
    if (frame == source->total_frames) {
        result->frames_read = 0;
        result->disposition = CDP_READ_END_OF_STREAM;
        result->track_number = 0;
        result->flags = 0;
        result->concealed_units = 0;
        return CDP_ERROR_NONE;
    }
    const Track *track = track_at(source, frame);
    if (track == NULL) return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The PCM frame has no audio sector.");

    uint64_t track_offset = frame - track->start_frame;
    uint64_t first_sector = track->first_sector + track_offset / FRAMES_PER_SECTOR;
    uint64_t offset = track_offset % FRAMES_PER_SECTOR;
    uint64_t frames = CDP_CD_AUDIO_MAX_SECTORS_PER_READ * FRAMES_PER_SECTOR - offset;
    if (frames > max_frames) frames = max_frames;
    if (frames > track->frame_count - track_offset) frames = track->frame_count - track_offset;
    uint32_t sectors = (uint32_t)((offset + frames + FRAMES_PER_SECTOR - 1) / FRAMES_PER_SECTOR);
    if (destination == NULL || destination_capacity < frames * BYTES_PER_FRAME) {
        return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The PCM destination is too small.");
    }

    CDPCDAudioReadResultV1 audio = { .struct_size = (uint32_t)sizeof(audio) };
    status = source->host.read_cd_audio(
        source->host.context, request, track->number, first_sector, sectors,
        source->samples, (size_t)sectors * SAMPLES_PER_SECTOR, &audio, error
    );
    if (status != CDP_ERROR_NONE) return status;

    /* The app is arm64-only, so native Int16 storage is the contract's little-endian layout. */
    memcpy(destination, source->samples + offset * CHANNELS, (size_t)frames * BYTES_PER_FRAME);
    source->cursor = frame + frames;
    result->frames_read = (uint32_t)frames;
    result->disposition = source->cursor == source->total_frames ? CDP_READ_END_OF_STREAM : CDP_READ_PROGRESS;
    result->track_number = track->number;
    result->flags = (audio.flags & CDP_CD_AUDIO_UNVERIFIED) != 0 ? CDP_READ_RESULT_UNVERIFIED : 0;
    result->concealed_units = audio.concealed_sectors;
    return CDP_ERROR_NONE;
}

static int32_t source_stop(void *handle, CDPErrorV1 *error) {
    Source *source = handle;
    if (source == NULL) return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD source handle is missing.");
    source->prepared = false;
    return CDP_ERROR_NONE;
}

static int32_t source_close(void *handle, CDPErrorV1 *error) {
    if (handle == NULL) return fail(error, CDP_ERROR_INVALID_ARGUMENT, "The CD source handle is missing.");
    free(handle);
    return CDP_ERROR_NONE;
}

static const CDPSourceProviderV1 provider = {
    .struct_size = (uint32_t)sizeof(CDPSourceProviderV1),
    .abi_version = (uint32_t)CDP_SOURCE_ABI_VERSION_V1,
    .identifier = "io.github.ylau674.CDPlayer.cd-audio",
    .context = NULL,
    .match = provider_match,
    .open = provider_open,
    .get_source_info = source_info,
    .prepare = source_prepare,
    .read = source_read,
    .seek = source_seek,
    .stop = source_stop,
    .close = source_close
};

const CDPSourceProviderV1 *cdplayer_source_provider_v1(void) {
    return &provider;
}
