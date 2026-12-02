#include "PlaybackSourceABI.h"

#include <stddef.h>

bool cdp_source_provider_has_compatible_abi_v1(const CDPSourceProviderV1 *provider) {
    const size_t required_size = offsetof(CDPSourceProviderV1, close) + sizeof(provider->close);
    return provider != NULL &&
        provider->struct_size >= required_size &&
        provider->abi_version == (uint32_t)CDP_SOURCE_ABI_VERSION_V1;
}
