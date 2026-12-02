#ifndef PHIRA_DOWNLOADER_H
#define PHIRA_DOWNLOADER_H

#include <stdint.h>

int32_t phira_start_server(
    const char *data_dir,
    const char *ca_bundle,
    uint16_t preferred_port,
    uint32_t workers,
    uint32_t chunks
);

int32_t phira_get_port(void);

#endif
