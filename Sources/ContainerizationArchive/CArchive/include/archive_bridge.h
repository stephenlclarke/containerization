//

#pragma once

#include "archive.h"
#include <stdint.h>

void archive_set_error_wrapper(struct archive *a, int error_number, const char *error_string);

// Calls consume synchronously for each decompressed chunk. Returns zero on success.
int containerization_read_gzip(const char *path, void *context,
                               void (*consume)(void *, const uint8_t *, size_t));
