#ifndef PLAYBACK_SOURCE_ABI_H
#define PLAYBACK_SOURCE_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    CDP_SOURCE_ABI_VERSION_V1 = 0x00010002u,
    CDP_SOURCE_ABI_MAJOR_V1 = 1u,
    CDP_SOURCE_ABI_MINOR_V1 = 2u
};
#define CDP_SOURCE_PROVIDER_ENTRY_SYMBOL_V1 "cdplayer_source_provider_v1"
#define CDP_SOURCE_ERROR_MESSAGE_CAPACITY 256u
#define CDP_CD_AUDIO_MAX_SECTORS_PER_READ 33u
#define CDP_CD_TOC_MAX_TRACKS 99u

typedef enum {
    CDP_MEDIA_UNKNOWN = 0,
    CDP_MEDIA_AUDIO_CD = 1,
    CDP_MEDIA_DATA_CD = 2,
    CDP_MEDIA_DVD_OR_BLU_RAY = 3,
    CDP_MEDIA_CONFIRMED_SACD = 4
} CDPMediaKindV1;

enum {
    CDP_MEDIA_FLAG_MOUNT_STATE_KNOWN = 1u << 0,
    CDP_MEDIA_FLAG_MOUNTED = 1u << 1,
    CDP_MEDIA_FLAG_EJECTABLE = 1u << 2
};

typedef struct {
    uint32_t struct_size;
    uint32_t kind;
    uint32_t flags;
    uint32_t audio_track_count;
    uint8_t media_id[16];
    uint64_t generation;
    /* Zero means unavailable; confirmed SACD requires a nonzero sector count. */
    uint64_t sector_count;
} CDPMediaFactsV1;

typedef enum {
    CDP_MATCH_NONE = 0,
    CDP_MATCH_POSSIBLE = 1,
    CDP_MATCH_SUPPORTED = 2
} CDPMatchDispositionV1;

enum {
    CDP_CAPABILITY_SEEK = UINT64_C(1) << 0,
    CDP_CAPABILITY_TOLERATES_LONG_READ_STALLS = UINT64_C(1) << 1
};

typedef struct {
    uint32_t struct_size;
    uint32_t disposition;
    uint64_t capabilities;
} CDPProviderMatchV1;

typedef enum {
    CDP_SAMPLE_SIGNED_INTEGER = 1
} CDPSampleEncodingV1;

typedef enum {
    CDP_CHANNELS_STEREO_INTERLEAVED_LR = 1
} CDPChannelOrderV1;

typedef enum {
    CDP_VALID_BITS_LEAST_SIGNIFICANT = 1,
    CDP_VALID_BITS_MOST_SIGNIFICANT = 2
} CDPValidBitsAlignmentV1;

typedef enum {
    CDP_BYTE_ORDER_LITTLE_ENDIAN = 1
} CDPByteOrderV1;

typedef struct {
    uint32_t struct_size;
    uint32_t sample_rate_hz;
    uint32_t sample_encoding;
    uint32_t channel_order;
    uint16_t container_bits;
    uint16_t valid_bits;
    uint32_t valid_bits_alignment;
    uint32_t byte_order;
} CDPPCMFormatV1;

typedef struct {
    uint32_t track_number;
    uint64_t start_frame;
    uint64_t frame_count;
} CDPTrackTimelineEntryV1;

typedef struct {
    uint32_t struct_size;
    uint32_t track_count;
    uint64_t total_frames;
    CDPPCMFormatV1 format;
    const CDPTrackTimelineEntryV1 *tracks;
} CDPSourceInfoV1;

typedef enum {
    CDP_SECTOR_CD_AUDIO_2352 = 1,
    CDP_SECTOR_COOKED_DATA_2048 = 2
} CDPSectorFormatV1;

typedef enum {
    CDP_ERROR_NONE = 0,
    CDP_ERROR_INVALID_ARGUMENT = 1,
    CDP_ERROR_UNSUPPORTED_MEDIA = 2,
    CDP_ERROR_MEDIA_CHANGED = 3,
    CDP_ERROR_READ_FAILED = 4,
    CDP_ERROR_CANCELLED = 5,
    CDP_ERROR_INVALID_FORMAT = 6,
    CDP_ERROR_INTERNAL = 7,
    /* macOS or a managed policy refused access; never retried or worked around. */
    CDP_ERROR_ACCESS_REFUSED = 8,
    CDP_ERROR_MEDIA_GONE = 9,
    /* The drive could not read the requested sectors. */
    CDP_ERROR_MEDIUM_ERROR = 10,
    CDP_ERROR_UNSUPPORTED_SERVICE = 11
} CDPErrorCodeV1;

typedef struct {
    uint32_t struct_size;
    int32_t code;
    int32_t system_code;
    char message[CDP_SOURCE_ERROR_MESSAGE_CAPACITY];
} CDPErrorV1;

enum {
    CDP_READ_FLAG_BUFFERING = 1u << 0,
    CDP_READ_FLAG_BEGINS_PLAYBACK = 1u << 1
};

/* Host-owned producer state for one source read. It is valid only during that read; host
   services called for the read must receive this same pointer. */
typedef struct {
    uint32_t struct_size;
    uint32_t flags;
    uint64_t buffered_frames;
} CDPReadRequestV1;

enum {
    CDP_CD_TRACK_AUDIO = 1u << 0,
    CDP_CD_TRACK_PRE_EMPHASIS = 1u << 1,
    CDP_CD_TRACK_FOUR_CHANNEL = 1u << 2
};

typedef struct {
    uint32_t track_number;
    uint32_t session;
    uint32_t flags;
    uint32_t reserved;
    uint64_t start_sector;
    uint64_t sector_count;
} CDPCDTrackEntryV1;

/* The table the host verified against the disc itself, in increasing track order. */
typedef struct {
    uint32_t struct_size;
    uint32_t track_count;
    uint64_t lead_out_sector;
    CDPCDTrackEntryV1 tracks[CDP_CD_TOC_MAX_TRACKS];
} CDPCDTableOfContentsV1;

enum {
    CDP_CD_AUDIO_UNVERIFIED = 1u << 0
};

typedef struct {
    uint32_t struct_size;
    uint32_t flags;
    uint64_t concealed_sectors;
} CDPCDAudioReadResultV1;

typedef struct {
    uint32_t struct_size;
    uint32_t abi_version;
    /* Host-selected PCM rate for this open; zero when no rate has been selected. */
    uint32_t selected_output_rate_hz;
    void *context;
    int32_t (*read_sectors)(
        void *context, uint32_t sector_format, uint64_t first_sector, uint32_t sector_count,
        void *destination, size_t destination_capacity, size_t *bytes_read, CDPErrorV1 *error
    );
    bool (*is_cancelled)(void *context);
    bool (*is_media_current)(void *context, const uint8_t media_id[16], uint64_t generation);
    /* CD Audio services. The host keeps read recovery, retry policy, drive speed and sector
       bounds; it may refuse either service with CDP_ERROR_UNSUPPORTED_SERVICE. */
    int32_t (*get_cd_table_of_contents)(
        void *context, CDPCDTableOfContentsV1 *result, CDPErrorV1 *error
    );
    /* Reads 1...CDP_CD_AUDIO_MAX_SECTORS_PER_READ whole sectors inside one audio track as
       recovered, interleaved little-endian stereo Int16 samples (1,176 per sector). */
    int32_t (*read_cd_audio)(
        void *context, const CDPReadRequestV1 *request, uint32_t track_number,
        uint64_t first_sector, uint32_t sector_count, int16_t *destination,
        size_t destination_samples, CDPCDAudioReadResultV1 *result, CDPErrorV1 *error
    );
} CDPHostServicesV1;

typedef enum {
    CDP_READ_PROGRESS = 0,
    CDP_READ_END_OF_STREAM = 1
} CDPReadDispositionV1;

enum {
    CDP_READ_RESULT_UNVERIFIED = 1u << 0
};

typedef struct {
    uint32_t struct_size;
    uint32_t frames_read;
    uint32_t disposition;
    /* The timeline track of the returned frames, or 0 when unknown. */
    uint32_t track_number;
    uint32_t flags;
    /* Source units newly concealed by this read, for example CD sectors. */
    uint64_t concealed_units;
} CDPReadResultV1;

typedef struct {
    uint32_t struct_size;
    uint32_t abi_version;
    const char *identifier;
    void *context;
    int32_t (*match)(
        void *context, const CDPMediaFactsV1 *media, CDPProviderMatchV1 *result, CDPErrorV1 *error
    );
    int32_t (*open)(
        void *context, const CDPMediaFactsV1 *media, const CDPHostServicesV1 *host,
        void **source_handle, CDPErrorV1 *error
    );
    int32_t (*get_source_info)(
        void *source_handle, CDPSourceInfoV1 *result, CDPErrorV1 *error
    );
    int32_t (*prepare)(void *source_handle, uint64_t start_frame, CDPErrorV1 *error);
    int32_t (*read)(
        void *source_handle, const CDPReadRequestV1 *request, uint32_t max_frames,
        void *destination, size_t destination_capacity, CDPReadResultV1 *result, CDPErrorV1 *error
    );
    int32_t (*seek)(void *source_handle, uint64_t frame, CDPErrorV1 *error);
    int32_t (*stop)(void *source_handle, CDPErrorV1 *error);
    int32_t (*close)(void *source_handle, CDPErrorV1 *error);
} CDPSourceProviderV1;

typedef const CDPSourceProviderV1 *(*CDPSourceProviderEntryV1)(void);

/* This checks only the descriptor size and ABI version; the host must also validate callbacks. */
bool cdp_source_provider_has_compatible_abi_v1(const CDPSourceProviderV1 *provider);

#ifdef __cplusplus
}
#endif

#endif
